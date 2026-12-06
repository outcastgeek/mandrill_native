//! Startup-backed synchronized references and admitted native update futures.
use crate::memory::{Bytes, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool};
use crate::{
    CleanupFailures, Exit, PreparedCleanupAccumulator, PreparedCleanupConfig, PreparedPanicPool,
    PreparedPanicReservation, PreparedPayloadPool, PreparedPayloadView, PreparedSemaphore,
    PreparedSemaphoreError, PreparedSemaphorePermit,
};
use futures_util::FutureExt;
use std::future::{Future, poll_fn};
use std::num::NonZeroUsize;
use std::sync::Mutex;
use std::task::Poll;

type Context<E> = crate::internal::runtime::prepared_graph::FutureContext<E>;
struct State<T: Send + Sync + 'static> {
    current: Mutex<Option<PreparedPayloadView<T>>>,
    versions: PreparedPayloadPool<T>,
    gate: PreparedSemaphore,
    panics: PreparedPanicPool,
}
type StateSlot<T> = SharedSlot<'static, State<T>>;
type RetiringStateSlot<T> = std::mem::DropGuard<StateSlot<T>, fn(StateSlot<T>)>;

fn retire_synchronized_state<T: Send + Sync + 'static>(slot: StateSlot<T>) {
    if let Some(lease) = slot.into_last() {
        let value = lease
            .current
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        drop(value);
        drop(lease);
    }
}

/// A checked shared owner of one prepared current value and admission gate.
pub struct PreparedSynchronizedRef<T: Send + Sync + 'static> {
    state: RetiringStateSlot<T>,
}
/// Physical state demand; cleanup and panic authorities are separately supplied.
#[derive(Clone, Copy, Debug)]
pub struct PreparedSynchronizedRefDemand {
    /// Region state, version cells and semaphore metadata, excluding allocator overhead and T pointees.
    pub region_bytes: Bytes,
    /// Simultaneous diagnostic reservations per admitted update.
    pub diagnostics_per_update: usize,
    /// Independently owned cleanup carrier per admitted update.
    pub cleanup_buffers_per_update: usize,
}
struct UpdateAdmission<T: Send + Sync + 'static, E: Send + 'static> {
    candidate: crate::prepared_payload::PreparedPayloadReservation<T>,
    owner: PreparedSynchronizedRef<T>,
    cleanup: CleanupFailures<E>,
    first: PreparedPanicReservation,
    second: PreparedPanicReservation,
    acquisition: crate::PreparedSemaphoreAcquire,
}
impl<T: Send + Sync + 'static> PreparedSynchronizedRef<T> {
    /// Report actual fixed region demand for caller-selected versions and waiters.
    ///
    /// # Errors
    ///
    /// Returns layout or arithmetic failure if selected state, version-cell or
    /// semaphore demand cannot be represented.
    pub fn demand(
        versions: usize,
        waiters: usize,
    ) -> Result<PreparedSynchronizedRefDemand, MemoryError> {
        Ok(PreparedSynchronizedRefDemand {
            region_bytes: SlotPool::<State<T>>::storage_bytes(1)?
                .checked_add(PreparedPayloadPool::<T>::storage_bytes(versions)?)?
                .checked_add(PreparedSemaphore::storage_bytes(waiters)?)?,
            diagnostics_per_update: 2,
            cleanup_buffers_per_update: 1,
        })
    }
    /// Prepare all state before consuming the original initial value.
    ///
    /// # Errors
    ///
    /// Returns semaphore or selected memory/panic-storage admission failure
    /// together with the original input value.
    #[allow(clippy::result_large_err)]
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        versions: usize,
        waiters: usize,
        panics: &PreparedPanicPool,
        initial: T,
    ) -> Result<Self, (PreparedSemaphoreError, T)> {
        let provision = (|| {
            let _ = Self::demand(versions, waiters).map_err(PreparedSemaphoreError::Memory)?;
            let versions = PreparedPayloadPool::prepare(memory, region, versions)
                .map_err(PreparedSemaphoreError::Memory)?;
            let gate = PreparedSemaphore::prepare(memory, region, NonZeroUsize::MIN, 1, waiters)?;
            let panics = panics.try_clone().map_err(PreparedSemaphoreError::Memory)?;
            let mut record = Some(State {
                current: Mutex::new(None),
                versions,
                gate,
                panics,
            });
            let root = memory
                .slots(region, 1, |_| record.take().ok_or(MemoryError::NoSlot))
                .map_err(PreparedSemaphoreError::Memory)?;
            let lease = root.checkout().map_err(PreparedSemaphoreError::Memory)?;
            let writer = lease
                .versions
                .reserve()
                .map_err(PreparedSemaphoreError::Memory)?;
            Ok::<_, PreparedSemaphoreError>((lease, writer))
        })();
        let (lease, writer) = match provision {
            Ok(value) => value,
            Err(error) => return Err((error, initial)),
        };
        let view = match writer.publish(initial) {
            Ok(view) => view,
            Err((_writer, value)) => {
                return Err((
                    PreparedSemaphoreError::Memory(MemoryError::ConstructionAlreadyBound),
                    value,
                ));
            }
        };
        *lease
            .current
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(view);
        Ok(Self {
            state: std::mem::DropGuard::new(lease.share(), retire_synchronized_state::<T>),
        })
    }
    /// Retain the prepared current state without allocating.
    ///
    /// # Errors
    ///
    /// Returns checked regional ownership refusal. The original reference and
    /// its current value remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            state: std::mem::DropGuard::new(
                self.state.try_clone()?,
                retire_synchronized_state::<T>,
            ),
        })
    }
    fn state(&self) -> &State<T> {
        &self.state
    }
    /// Retain the current immutable value and its actual version cell.
    ///
    /// # Errors
    ///
    /// Returns `MemoryError::ConstructionUnbound` if the current value is missing,
    /// or the checked ownership refusal if its immutable version cannot be
    /// retained. No value is cloned or fabricated.
    pub fn read_now(&self) -> Result<PreparedPayloadView<T>, MemoryError> {
        let current = self
            .state()
            .current
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        current
            .as_ref()
            .ok_or(MemoryError::ConstructionUnbound)?
            .try_clone()
    }
}
// Context Closed denotes observation termination, not cancellation. Register
// the existing listener on each poll, then use its authoritative requested flag.
async fn wait_context<E: Send + 'static, F: Future>(
    context: &mut Context<E>,
    future: F,
) -> Option<F::Output> {
    let mut future = std::pin::pin!(future);
    poll_fn(|cx| {
        if context.is_requested() {
            return Poll::Ready(None);
        }
        {
            let mut cancelled = std::pin::pin!(context.cancelled());
            let _ = cancelled.as_mut().poll(cx);
        }
        if context.is_requested() {
            return Poll::Ready(None);
        }
        future.as_mut().poll(cx).map(Some)
    })
    .await
}
impl<T: Send + Sync + 'static> PreparedSynchronizedRef<T> {
    fn reserve_update<E: Send + 'static>(
        &self,
        cleanup: &PreparedCleanupConfig<E>,
    ) -> Result<UpdateAdmission<T, E>, PreparedSemaphoreError> {
        let candidate = self
            .state()
            .versions
            .reserve()
            .map_err(PreparedSemaphoreError::Memory)?;
        let owner = self.try_clone().map_err(PreparedSemaphoreError::Memory)?;
        let cleanup = cleanup
            .reserve_failures()
            .map_err(PreparedSemaphoreError::Memory)?;
        let first = self
            .state()
            .panics
            .try_reserve()
            .map_err(PreparedSemaphoreError::Memory)?;
        let second = self
            .state()
            .panics
            .try_reserve()
            .map_err(PreparedSemaphoreError::Memory)?;
        let acquisition = self.state().gate.acquire(NonZeroUsize::MIN)?;
        Ok(UpdateAdmission {
            candidate,
            owner,
            cleanup,
            first,
            second,
            acquisition,
        })
    }
    /// Admit all update owners before the callback. A refusal returns its
    /// original context, callback and mapper without invoking user code.
    ///
    /// # Errors
    ///
    /// Returns candidate-version, reference, cleanup, panic-token or semaphore
    /// admission failure with the original context, callback and error mapper.
    /// The update callback is not invoked on admission refusal.
    #[allow(clippy::result_large_err, clippy::type_complexity)]
    pub fn admit_update<B, E, F, Fut, M>(
        &self,
        context: Context<E>,
        cleanup: &PreparedCleanupConfig<E>,
        update: F,
        map_error: M,
    ) -> Result<
        impl Future<Output = Exit<B, E>> + Send + 'static,
        (PreparedSemaphoreError, Context<E>, F, M),
    >
    where
        B: Send + 'static,
        E: Send + 'static,
        F: FnOnce(PreparedPayloadView<T>) -> Fut + Send + 'static,
        Fut: Future<Output = Exit<(B, T), E>> + Send + 'static,
        M: Fn(PreparedSemaphoreError) -> E + Send + 'static,
    {
        let UpdateAdmission {
            candidate,
            owner,
            cleanup,
            first,
            second,
            acquisition,
        } = match self.reserve_update(cleanup) {
            Ok(value) => value,
            Err(error) => return Err((error, context, update, map_error)),
        };
        Ok(async move {
            let mut context = context;
            let mut map_error = map_error;
            let mut permit: Option<PreparedSemaphorePermit> = None;
            let body = std::panic::AssertUnwindSafe(async {
                let map_error = &mut map_error;
                let acquired = wait_context(&mut context, acquisition).await;
                match acquired {
                    None => return Exit::Interrupted,
                    Some(Err(error)) => {
                        return Exit::Fail(map_error(PreparedSemaphoreError::Semaphore(error)));
                    }
                    Some(Ok(value)) => permit = Some(value),
                }
                if context.is_requested() {
                    return Exit::Interrupted;
                }
                let current = match owner.read_now() {
                    Ok(current) => current,
                    Err(error) => {
                        return Exit::Fail(map_error(PreparedSemaphoreError::Memory(error)));
                    }
                };
                if context.is_requested() {
                    drop(current);
                    return Exit::Interrupted;
                }
                // The pinned update is destroyed within this catch before commit or cancellation completes.
                let outcome = wait_context(&mut context, update(current)).await;
                match outcome {
                    Some(Exit::Success((result, next))) => {
                        if context.is_requested() {
                            let mut failures = crate::defect::CleanupUnwinds::new();
                            failures.capture(|| drop(result));
                            failures.capture(|| drop(next));
                            failures.finish();
                            return Exit::Interrupted;
                        }
                        let next = match candidate.publish(next) {
                            Ok(next) => next,
                            Err((_candidate, next)) => {
                                let mut failures = crate::defect::CleanupUnwinds::new();
                                failures.capture(|| drop(result));
                                failures.capture(|| drop(next));
                                failures.finish();
                                return Exit::Fail(map_error(PreparedSemaphoreError::Memory(
                                    MemoryError::ConstructionAlreadyBound,
                                )));
                            }
                        };
                        let old = {
                            let mut current = owner
                                .state()
                                .current
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner);
                            current.replace(next)
                        };
                        drop(old);
                        Exit::Success(result)
                    }
                    Some(Exit::Fail(error)) => Exit::Fail(error),
                    Some(Exit::Die(defect)) => Exit::Die(defect),
                    None | Some(Exit::Interrupted) => Exit::Interrupted,
                    Some(Exit::FinalizationFailed(details)) => Exit::FinalizationFailed(details),
                }
            })
            .catch_unwind()
            .await;
            let Some(permit) = permit else {
                return match body {
                    Ok(outcome) => outcome,
                    Err(payload) => Exit::Die(first.capture(payload)),
                };
            };
            release_update(permit, body, cleanup, first, second, &map_error)
        })
    }
}
fn release_update<B, E, M>(
    mut permit: PreparedSemaphorePermit,
    body: std::thread::Result<Exit<B, E>>,
    cleanup: CleanupFailures<E>,
    first: PreparedPanicReservation,
    second: PreparedPanicReservation,
    map_error: &M,
) -> Exit<B, E>
where
    B: Send + 'static,
    E: Send + 'static,
    M: Fn(PreparedSemaphoreError) -> E,
{
    // A success has not consumed either diagnostic. Its value carries
    // the second token until release chooses the exact retirement token.
    let (primary, release_token) = match body {
        Ok(Exit::Success(value)) => (
            ReleasePrimary::Success {
                value,
                drop_token: second,
            },
            first,
        ),
        Ok(outcome) => (
            ReleasePrimary::Other {
                outcome,
                spare: Some(second),
            },
            first,
        ),
        Err(payload) => (
            ReleasePrimary::Other {
                outcome: Exit::Die(first.capture(payload)),
                spare: None,
            },
            second,
        ),
    };
    let release = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        permit
            .release_now()
            .map(|_| ())
            .map_err(|error| map_error(PreparedSemaphoreError::Semaphore(error)))
    }));
    finish_with_release(primary, release, cleanup, release_token)
}

enum ReleasePrimary<B, E> {
    Success {
        value: B,
        drop_token: PreparedPanicReservation,
    },
    Other {
        outcome: Exit<B, E>,
        spare: Option<PreparedPanicReservation>,
    },
}

fn finish_with_release<B, E: Send + 'static>(
    primary: ReleasePrimary<B, E>,
    release: std::thread::Result<Result<(), E>>,
    cleanup: CleanupFailures<E>,
    release_token: PreparedPanicReservation,
) -> Exit<B, E> {
    match primary {
        ReleasePrimary::Success { value, drop_token } => {
            let (release, drop_token) = match release {
                Ok(Ok(())) => {
                    drop(release_token);
                    return Exit::Success(value);
                }
                Ok(Err(error)) => {
                    drop(drop_token);
                    (Exit::Fail(error), release_token)
                }
                Err(payload) => (Exit::Die(release_token.capture(payload)), drop_token),
            };
            finish_success_with_release(value, release, cleanup, drop_token)
        }
        ReleasePrimary::Other { outcome, mut spare } => {
            let release = match release {
                Ok(Ok(())) => {
                    drop(release_token);
                    return outcome;
                }
                Ok(Err(error)) => {
                    drop(spare);
                    spare = Some(release_token);
                    Exit::Fail(error)
                }
                Err(payload) => Exit::Die(release_token.capture(payload)),
            };
            // Keep the same unused reservation alive until aggregation finishes.
            let _spare = spare;
            let mut accumulator = PreparedCleanupAccumulator::from_reserved(outcome, cleanup);
            accumulator.append_cleanup(release);
            accumulator.finish()
        }
    }
}

fn finish_success_with_release<B, E: Send + 'static>(
    value: B,
    release: Exit<(), E>,
    cleanup: CleanupFailures<E>,
    token: PreparedPanicReservation,
) -> Exit<B, E> {
    let mut accumulator = PreparedCleanupAccumulator::from_reserved(Exit::Success(()), cleanup);
    accumulator.append_cleanup(release);
    if std::mem::needs_drop::<B>() {
        if let Err(payload) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(value)))
        {
            accumulator.append_cleanup(Exit::Die(token.capture(payload)));
        }
    } else {
        drop(value);
    }
    match accumulator.finish() {
        Exit::FinalizationFailed(details) => Exit::FinalizationFailed(details),
        Exit::Fail(error) => Exit::Fail(error),
        Exit::Die(defect) => Exit::Die(defect),
        Exit::Interrupted => Exit::Interrupted,
        Exit::Success(()) => Exit::Die(MemoryError::UnsupportedRunContract.into()),
    }
}

/// Private-grammar write authority retained by the canonical prepared Resource.
/// It never owns a ResourceValue; the permit protects the entire lexical body.
#[doc(hidden)]
pub struct PreparedSynchronizedWrite<T: Send + Sync + 'static, M, E: Send + 'static> {
    reference: PreparedSynchronizedRef<T>,
    permit: Mutex<Option<PreparedSemaphorePermit>>,
    candidate: Mutex<Option<crate::PreparedPayloadReservation<T>>>,
    map_error: M,
    marker: std::marker::PhantomData<fn() -> E>,
}
impl<T: Send + Sync + 'static> PreparedSynchronizedRef<T> {
    /// Reserve a candidate, root and semaphore operation before a graph Resource body.
    #[doc(hidden)]
    #[allow(clippy::result_large_err, clippy::type_complexity)]
    pub fn admit_write<E, M>(
        &self,
        context: Context<E>,
        map_error: M,
    ) -> Result<
        impl Future<Output = Exit<PreparedSynchronizedWrite<T, M, E>, E>>
        + Send
        + 'static
        + use<T, E, M>,
        (PreparedSemaphoreError, Context<E>, M),
    >
    where
        E: Send + 'static,
        M: Fn(PreparedSemaphoreError) -> E + Send + Sync + 'static,
    {
        let admitted = (|| {
            let candidate = self
                .state()
                .versions
                .reserve()
                .map_err(PreparedSemaphoreError::Memory)?;
            let reference = self.try_clone().map_err(PreparedSemaphoreError::Memory)?;
            let acquisition = self.state().gate.acquire(NonZeroUsize::MIN)?;
            Ok::<_, PreparedSemaphoreError>((candidate, reference, acquisition))
        })();
        let (candidate, reference, acquisition) = match admitted {
            Ok(value) => value,
            Err(error) => return Err((error, context, map_error)),
        };
        Ok(async move {
            let mut context = context;
            match wait_context(&mut context, acquisition).await {
                None => Exit::Interrupted,
                Some(Err(error)) => {
                    if context.is_requested() {
                        Exit::Interrupted
                    } else {
                        Exit::Fail(map_error(PreparedSemaphoreError::Semaphore(error)))
                    }
                }
                Some(Ok(permit)) => {
                    if context.is_requested() {
                        drop(permit);
                        Exit::Interrupted
                    } else {
                        Exit::Success(PreparedSynchronizedWrite {
                            reference,
                            permit: Mutex::new(Some(permit)),
                            candidate: Mutex::new(Some(candidate)),
                            map_error,
                            marker: std::marker::PhantomData,
                        })
                    }
                }
            }
        })
    }
}
impl<T, M, E> PreparedSynchronizedWrite<T, M, E>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    M: Fn(PreparedSemaphoreError) -> E + Send + Sync + 'static,
{
    /// Retain the latest value after acquiring the write permit.
    #[doc(hidden)]
    pub fn snapshot(&self) -> Result<PreparedPayloadView<T>, E> {
        self.reference
            .read_now()
            .map_err(|error| (self.map_error)(PreparedSemaphoreError::Memory(error)))
    }
    /// Commit exactly one reserved replacement; retire its predecessor outside the value gate.
    #[doc(hidden)]
    pub fn commit(&self, next: T) -> Result<(), E> {
        let candidate = self
            .candidate
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let Some(candidate) = candidate else {
            drop(next);
            return Err((self.map_error)(PreparedSemaphoreError::Memory(
                MemoryError::ConstructionUnbound,
            )));
        };
        let next = match candidate.publish(next) {
            Ok(next) => next,
            Err((_candidate, next)) => {
                drop(next);
                return Err((self.map_error)(PreparedSemaphoreError::Memory(
                    MemoryError::ConstructionAlreadyBound,
                )));
            }
        };
        let old = self
            .reference
            .state()
            .current
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(next);
        drop(old);
        Ok(())
    }
    /// Return the permit through the Resource's protected release descriptor.
    #[doc(hidden)]
    pub fn release(self) -> Result<(), E> {
        let mut permit = self
            .permit
            .into_inner()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        permit.as_mut().map_or_else(
            || Ok(()),
            |permit| {
                permit
                    .release_now()
                    .map(|_| ())
                    .map_err(|error| (self.map_error)(PreparedSemaphoreError::Semaphore(error)))
            },
        )
    }
}
