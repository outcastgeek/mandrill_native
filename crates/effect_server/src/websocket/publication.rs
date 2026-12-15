//! Preadmitted native upgrade ownership across response publication.
use super::{
    AxumSocketAdmission, AxumSocketSlot, Cancellation, Defect, Effect, NativeSocket,
    PolicyCallbacks, ServerError, WebSocketUpgrade, WebSocketUpgradeMemory, dispose_socket,
};
use crate::prepared_request_storage::Loan;
use effect::{Exit, Scope};
use std::sync::{Mutex, MutexGuard};

// Only short publication bookkeeping is held here; no callback, wake, native
// disposal or await runs under this gate.
fn metadata<T>(value: &Mutex<T>) -> MutexGuard<'_, T> {
    value
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

type Signal = effect::PreparedSender<()>;
pub(super) struct UpgradeState {
    state: Mutex<State>,
    release_acknowledgement: tokio::sync::Mutex<Option<effect::PreparedReceiver<()>>>,
    delivery: Mutex<Option<effect::PreparedReceiver<()>>>,
    socket: effect::memory::SharedFrameValue<AxumSocketSlot>,
    #[cfg(test)]
    pub(super) disposals: std::sync::atomic::AtomicUsize,
    #[cfg(test)]
    pub(super) cleanup_failure: Mutex<Option<Defect>>,
}
struct State {
    upgrade: Option<WebSocketUpgrade>,
    halves: Option<AxumSocketAdmission>,
    active: bool,
    closed: bool,
    released: bool,
    delivered: Option<Signal>,
    acknowledged: Option<Signal>,
    failure: Option<axum::Error>,
    ownership_failure: Option<Defect>,
}
/// Retained pending upgrade state shared between reply publication and native handoff.
pub struct PendingUpgrade(pub(super) Loan<UpgradeState>);
impl PendingUpgrade {
    ///
    /// # Errors
    ///
    /// Returns the exact publication ownership refusal. The original upgrade
    /// owner and its activation/cancellation state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        self.0.try_clone().map(Self)
    }
    pub(super) fn prepare(
        memory: &WebSocketUpgradeMemory,
        upgrade: WebSocketUpgrade,
        halves: AxumSocketAdmission,
        socket: &effect::memory::SharedFrameValue<AxumSocketSlot>,
    ) -> Result<Self, effect::memory::MemoryError> {
        let vacancy = memory.publications.reserve(None)?;
        let (delivered, delivery) = memory.channels.try_channel()?;
        let (acknowledged, acknowledgement) = memory.channels.try_channel()?;
        let value = UpgradeState {
            state: Mutex::new(State {
                upgrade: Some(upgrade),
                halves: Some(halves),
                active: false,
                closed: false,
                released: false,
                delivered: Some(delivered),
                acknowledged: Some(acknowledged),
                failure: None,
                ownership_failure: None,
            }),
            release_acknowledgement: tokio::sync::Mutex::new(Some(acknowledgement)),
            delivery: Mutex::new(Some(delivery)),
            socket: socket.try_clone()?,
            #[cfg(test)]
            disposals: std::sync::atomic::AtomicUsize::new(0),
            #[cfg(test)]
            cleanup_failure: Mutex::new(None),
        };
        vacancy
            .publish(value)
            .map(Self)
            .map_err(|_| effect::memory::MemoryError::NoSlot)
    }
    pub(crate) fn same(&self, other: &Self) -> bool {
        std::ptr::eq(&raw const *self.0, &raw const *other.0)
    }
    /// Refusal before handover cannot leave work waiting on an unopened upgrade.
    pub(crate) fn cancel_unstarted(&self) {
        let retired = {
            let mut state = metadata(&self.0.state);
            if state.active {
                return;
            }
            state.closed = true;
            (
                state.upgrade.take(),
                state.halves.take(),
                state.delivered.take(),
                state.acknowledged.take(),
            )
        };
        let (upgrade, halves, delivered, acknowledged) = retired;
        let mut failures = effect::__private::CleanupUnwinds::new();
        failures.capture(|| drop(upgrade));
        failures.capture(|| drop(halves));
        failures.capture(|| drop(delivered));
        failures.capture(|| drop(acknowledged));
        failures.finish();
    }
    /// Called only at the adapter's final, await-free handover to Hyper.
    pub(crate) fn activate(self) -> Result<(), effect::memory::MemoryError> {
        // Retain the error callback before transferring either native owner or
        // publishing active. Refusal leaves the source available for cancellation.
        let failed = self.try_clone()?;
        let upgrade = {
            let mut state = metadata(&self.0.state);
            if state.closed {
                return Ok(());
            }
            let Some(upgrade) = state.upgrade.take() else {
                return Ok(());
            };
            let Some(halves) = state.halves.take() else {
                return Ok(());
            };
            state.active = true;
            drop(state);
            (upgrade, halves)
        };
        let (upgrade, halves) = upgrade;
        // Axum owns its task; both terminal callbacks acknowledge before cleanup
        // can retire the canonical owner. No cleanup task is detached here.
        let _response = upgrade
            .on_failed_upgrade(move |error| failed.failed(error))
            .on_upgrade(move |socket| async move {
                self.arrived(socket, halves).await;
            });
        Ok(())
    }
    async fn arrived(&self, socket: NativeSocket, halves: AxumSocketAdmission) {
        // The affine success callback owns its reservation directly. The failure
        // branch drops that unused callback; no raw socket is sent through work.
        let duplicate = self.0.socket.value().0.set(halves.bind(socket)).err();
        let ownership_failure = if let Some(duplicate) = duplicate {
            dispose_socket(&duplicate).await;
            Some(Defect::static_message(
                "native WebSocket owner initialized twice",
            ))
        } else {
            None
        };
        self.signal_terminal(ownership_failure, None);
    }
    fn failed(&self, error: axum::Error) {
        self.signal_terminal(None, Some(error));
    }
    fn signal_terminal(&self, ownership_failure: Option<Defect>, failure: Option<axum::Error>) {
        let (delivered, acknowledged) = {
            let mut state = metadata(&self.0.state);
            state.ownership_failure = ownership_failure;
            state.failure = failure;
            (state.delivered.take(), state.acknowledged.take())
        };
        if let Some(delivered) = delivered {
            let _ = delivered.send(());
        }
        if let Some(acknowledged) = acknowledged {
            let _ = acknowledged.send(());
        }
    }
    pub(super) async fn acquire(&self, cancellation: Cancellation) -> Result<(), ServerError> {
        let cancelled = cancellation
            .reserve_prepared_wait_owned()
            .map_err(ServerError::Memory)?;
        let receive = metadata(&self.0.delivery)
            .take()
            .ok_or(ServerError::Disconnected)?;
        tokio::select! {
            biased;
            () = cancelled.wait() => return Err(ServerError::Disconnected),
            result = receive => result.map_err(|_| ServerError::Disconnected)?,
        }
        let mut state = metadata(&self.0.state);
        if let Some(error) = state.ownership_failure.take() {
            drop(state);
            return Err(ServerError::Transport(error));
        }
        if let Some(error) = state.failure.take() {
            drop(state);
            return Err(ServerError::WebSocketUpgrade(error));
        }
        drop(state);
        if self.0.socket.value().0.get().is_none() {
            return Err(ServerError::Disconnected);
        }
        Ok(())
    }
    pub(super) async fn release(&self) -> Result<(), ServerError> {
        let mut acknowledgement = self.0.release_acknowledgement.lock().await;
        let active = {
            let mut state = metadata(&self.0.state);
            if state.released {
                return Ok(());
            }
            state.closed = true;
            state.active
        };
        if !active {
            self.cancel_unstarted();
        }
        // Keep the receiver in the owner while the finalizer waits. If this
        // future is dropped, another release can resume the terminal wait.
        if active && let Some(receiver) = acknowledgement.as_mut() {
            let _ = receiver.await;
        }
        acknowledgement.take();
        if self.0.socket.value().0.get().is_some() {
            dispose_socket(self.0.socket.value().get().map_err(ServerError::Memory)?).await;
            #[cfg(test)]
            self.0
                .disposals
                .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }
        let (ownership_failure, error) = {
            let mut state = metadata(&self.0.state);
            state.released = true;
            let ownership_failure = state.ownership_failure.take();
            let error = if ownership_failure.is_some() {
                None
            } else {
                state.failure.take()
            };
            drop(state);
            (ownership_failure, error)
        };
        #[cfg(test)]
        {
            let failure = self
                .0
                .cleanup_failure
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            if let Some(failure) = failure {
                drop(ownership_failure);
                drop(error);
                drop(acknowledgement);
                return Err(ServerError::Transport(failure));
            }
        }
        drop(acknowledgement);
        if let Some(error) = ownership_failure {
            return Err(ServerError::Transport(error));
        }
        error.map_or(Ok(()), |error| Err(ServerError::WebSocketUpgrade(error)))
    }
}
pub(super) async fn session_release((): ()) -> Result<(), Defect> {
    Ok(())
}

/// One-shot upgrade reply retaining callback scope and deferred native handoff ownership.
pub struct UpgradeReply<E: Send + 'static, R: Send + Sync + 'static> {
    pub(crate) pending: PendingUpgrade,
    cleanup_pending: PendingUpgrade,
    storage: effect::EffectConstruction<R, E>,
    cleanup: effect::PreparedCleanupConfig<E>,
    callbacks: PolicyCallbacks<E, R>,
    mapping: effect::EffectConstruction<R, E>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> UpgradeReply<E, R> {
    pub(super) fn new(
        pending: PendingUpgrade,
        storage: &effect::EffectConstruction<R, E>,
        cleanup: &effect::PreparedCleanupConfig<E>,
        callbacks: &PolicyCallbacks<E, R>,
    ) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            cleanup_pending: pending.try_clone()?,
            pending,
            storage: storage.try_clone()?,
            cleanup: cleanup.try_clone()?,
            callbacks: callbacks.try_clone()?,
            mapping: storage.try_clone()?,
        })
    }
    pub(crate) fn register(self, scope: &Scope<E>) -> (PendingUpgrade, Effect<(), E, R>) {
        // The cleanup alias was admitted before the upgrade can be published.
        let mapping = Mutex::new(Some((self.cleanup_pending, self.mapping, self.callbacks)));
        let registration = effect::effect_finalizer! { future; storage: &self.storage, cleanup: &self.cleanup, scope: scope,
            release: move |_, _| {
                let mapping = metadata(&mapping).take();
                async move {
                    let Some((pending, storage, callbacks)) = mapping else {
                        return Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into());
                    };
                    match pending.release().await {
                        Ok(()) => Exit::Success(()),
                        Err(error) => Exit::Fail(callbacks.native(&storage,error)),
                    }
                }
            },
        };
        (self.pending, registration)
    }
}

#[cfg(test)]
mod tests;
