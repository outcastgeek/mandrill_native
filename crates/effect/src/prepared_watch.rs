//! Bounded prepared watch with independently retained immutable versions.
use crate::internal::destruction::MetadataLock;
use crate::memory::{
    Bytes, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotId, SlotLease, SlotPool,
    prepared_notification,
};
use std::sync::{Mutex, MutexGuard};
use std::task::Poll;

struct Version<T: Send + 'static> {
    slot: Option<SharedSlot<'static, Mutex<Option<T>>>>,
}
impl<T: Send + 'static> Version<T> {
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match &self.slot {
            Some(slot) => Ok(Self {
                slot: Some(slot.try_clone()?),
            }),
            None => Err(MemoryError::Closed),
        }
    }
    fn id(&self) -> Option<SlotId> {
        self.slot.as_ref().map(SharedSlot::id)
    }
}
impl<T: Send + 'static> Drop for Version<T> {
    fn drop(&mut self) {
        if let Some(mut lease) = self.slot.take().and_then(SharedSlot::into_last) {
            let value = lease
                .get_mut()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let mut failures = crate::defect::CleanupUnwinds::new();
            failures.capture(move || drop(value));
            failures.capture(move || drop(lease));
            failures.finish();
        }
    }
}
struct Value<T: Send + 'static> {
    current: Option<Version<T>>,
    senders: usize,
}
struct State<T: Send + 'static> {
    value: MetadataLock<Value<T>>,
    versions: SlotPool<'static, Mutex<Option<T>>>,
    changed: prepared_notification::Event,
}
type StateSlot<T> = SharedSlot<'static, State<T>>;
struct StateOwner<T: Send + 'static>(std::mem::DropGuard<StateSlot<T>, fn(StateSlot<T>)>);
fn retire_state<T: Send + 'static>(state: StateSlot<T>) {
    if let Some(mut lease) = state.into_last() {
        let current = lease.value.get_mut().current.take();
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(move || drop(current));
        failures.capture(move || drop(lease));
        failures.finish();
    }
}
impl<T: Send + 'static> StateOwner<T> {
    fn new(state: StateSlot<T>) -> Self {
        Self(std::mem::DropGuard::new(
            state,
            retire_state::<T> as fn(StateSlot<T>),
        ))
    }
    fn try_clone(&self) -> Result<Self, MemoryError> {
        self.0.try_clone().map(Self::new)
    }
}
impl<T: Send + 'static> std::ops::Deref for StateOwner<T> {
    type Target = State<T>;
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}
/// Unique receiver registrations and fallibly shareable senders own this control.
pub struct PreparedWatchSender<T: Send + 'static> {
    state: StateOwner<T>,
}
/// A physical version and sender authority reserved before publication work.
pub struct PreparedWatchPublication<T: Send + 'static> {
    version: SlotLease<'static, Mutex<Option<T>>>,
    sender: PreparedWatchSender<T>,
}
impl<T: Send + 'static> PreparedWatchPublication<T> {
    /// Publish into the already reserved version without a capacity lookup.
    pub fn publish(self, next: T) {
        let Self {
            mut version,
            sender,
        } = self;
        let stale = version
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(next);
        let version = Version {
            slot: Some(version.share()),
        };
        drop(stale);
        let old = sender
            .state
            .value
            .with(|value| value.current.replace(version));
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(move || drop(old));
        failures.capture(|| sender.state.changed.notify_all());
        failures.finish();
    }
}
/// A receiver holds a physical listener until it is dropped.
pub struct PreparedWatchReceiver<T: Send + 'static> {
    listener: prepared_notification::Registration,
    state: StateOwner<T>,
    seen: SlotId,
}
/// An owned view retains the exact physical version until dropped.
pub struct PreparedWatchView<T: Send + 'static> {
    version: Version<T>,
}
/// Startup-provisioned reusable watch states and their physical backing.
///
/// A state returns after both endpoints retire. A retained view independently
/// owns its version; such views can exhaust the version pool during reuse.
pub struct PreparedWatchPool<T: Send + 'static> {
    states: SlotPool<'static, State<T>>,
}
impl<T: Send + 'static> PreparedWatchPool<T> {
    /// Pool payload and metadata bytes, excluding allocator headers and padding.
    /// # Errors
    /// Returns layout or arithmetic overflow errors for unrepresentable state, listener or version capacities.
    pub fn storage_bytes(
        watches: usize,
        receivers: usize,
        versions: usize,
    ) -> Result<Bytes, MemoryError> {
        SlotPool::<State<T>>::storage_bytes(watches)?
            .checked_add(
                prepared_notification::Event::storage_bytes(receivers)?.checked_mul(watches)?,
            )?
            .checked_add(
                SlotPool::<Mutex<Option<T>>>::storage_bytes(versions)?.checked_mul(watches)?,
            )
    }
    /// Prepare every watch state, listener pool, and version pool at startup.
    /// # Errors
    /// Returns invalid demand or actual regional state, listener and version pool preparation errors.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        watches: usize,
        receivers: usize,
        versions: usize,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(watches, receivers, versions)?;
        let states = memory.slots(region, watches, |_| {
            Ok(State {
                value: MetadataLock::new(Value {
                    current: None,
                    senders: 0,
                }),
                versions: memory.slots(region, versions, |_| Ok(Mutex::new(None)))?,
                changed: prepared_notification::Event::prepare(memory, region, receivers)?,
            })
        })?;
        Ok(Self { states })
    }
    /// Retain the existing pool without a new allocation.
    /// # Errors
    /// Returns actual state, pool, listener or sender-count admission refusal; the original owner remains unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            states: self.states.try_clone()?,
        })
    }
    /// Admit one watch, returning the original initial value on refusal.
    /// # Errors
    /// Returns actual state, listener, version or ownership admission refusal together with the original initial value.
    pub fn try_watch(
        &self,
        initial: T,
    ) -> Result<(PreparedWatchSender<T>, PreparedWatchReceiver<T>), (MemoryError, T)> {
        let mut lease = match self.states.checkout() {
            Ok(lease) => lease,
            Err(error) => return Err((error, initial)),
        };
        let prior = lease.value.get_mut().current.take();
        drop(prior);
        let listener = match lease.changed.listen() {
            Ok(listener) => listener,
            Err(error) => return Err((error, initial)),
        };
        let mut version = match lease.versions.checkout() {
            Ok(version) => version,
            Err(error) => return Err((error, initial)),
        };
        let id = version.id();
        let state = StateOwner::new(lease.share());
        let receiver = match state.try_clone() {
            Ok(receiver) => receiver,
            Err(error) => return Err((error, initial)),
        };
        let previous = version
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(initial);
        drop(previous);
        let version = Version {
            slot: Some(version.share()),
        };
        let old = state.value.with(|value| {
            value.senders = 1;
            value.current.replace(version)
        });
        drop(old);
        Ok((
            PreparedWatchSender { state },
            PreparedWatchReceiver {
                listener,
                state: receiver,
                seen: id,
            },
        ))
    }
}
/// Borrow of the value in a retained version.
pub struct PreparedWatchBorrow<'a, T> {
    guard: MutexGuard<'a, Option<T>>,
}
impl<T> PreparedWatchBorrow<'_, T> {
    /// The value remains present while its owning view is retained.
    #[must_use]
    pub fn get(&self) -> Option<&T> {
        self.guard.as_ref()
    }
}
impl<T: Send + 'static> PreparedWatchView<T> {
    /// Borrow this version without cloning T.
    #[must_use]
    pub fn borrow(&self) -> Option<PreparedWatchBorrow<'_, T>> {
        self.version.slot.as_ref().map(|slot| PreparedWatchBorrow {
            guard: slot
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
        })
    }
}
/// No senders remain and this receiver has observed the latest version.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PreparedWatchClosed;
/// Layout bytes for the control, listener and version pools, excluding allocator overhead.
/// # Errors
/// Returns layout or arithmetic overflow errors for unrepresentable control, listener or version capacities.
pub fn prepared_watch_storage_bytes<T: Send + 'static>(
    receivers: usize,
    versions: usize,
) -> Result<Bytes, MemoryError> {
    SlotPool::<State<T>>::storage_bytes(1)?
        .checked_add(prepared_notification::Event::storage_bytes(receivers)?)?
        .checked_add(SlotPool::<Mutex<Option<T>>>::storage_bytes(versions)?)
}
/// Prepare a watch and initial receiver; on any refusal the original value is returned.
/// # Errors
/// Returns actual storage, listener, version or ownership admission refusal together with the original initial value.
pub fn prepared_watch<T: Send + 'static>(
    memory: &PreparedMemory<'static>,
    region: RegionId,
    receivers: usize,
    versions: usize,
    initial: T,
) -> Result<(PreparedWatchSender<T>, PreparedWatchReceiver<T>), (MemoryError, T)> {
    #[allow(clippy::type_complexity)]
    fn setup<T: Send + 'static>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        receivers: usize,
        versions: usize,
    ) -> Result<
        (
            StateOwner<T>,
            StateOwner<T>,
            prepared_notification::Registration,
            SlotLease<'static, Mutex<Option<T>>>,
            SlotId,
        ),
        MemoryError,
    > {
        let _ = prepared_watch_storage_bytes::<T>(receivers, versions)?;
        let changed = prepared_notification::Event::prepare(memory, region, receivers)?;
        let listener = changed.listen()?;
        let versions = memory.slots(region, versions, |_| Ok(Mutex::new(None)))?;
        let version = versions.checkout()?;
        let seen = version.id();
        let mut changed = Some(changed);
        let mut versions = Some(versions);
        let states = memory.slots(region, 1, |_| {
            Ok(State {
                value: MetadataLock::new(Value {
                    current: None,
                    senders: 1,
                }),
                versions: versions.take().ok_or(MemoryError::NoSlot)?,
                changed: changed.take().ok_or(MemoryError::NoSlot)?,
            })
        })?;
        let state = StateOwner::new(states.checkout()?.share());
        let receiver = state.try_clone()?;
        Ok((state, receiver, listener, version, seen))
    }
    let (state, receiver, listener, mut version, seen) =
        match setup(memory, region, receivers, versions) {
            Ok(value) => value,
            Err(error) => return Err((error, initial)),
        };
    *version
        .get_mut()
        .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(initial);
    let version = Version {
        slot: Some(version.share()),
    };
    let old = state.value.with(|value| value.current.replace(version));
    drop(old);
    Ok((
        PreparedWatchSender { state },
        PreparedWatchReceiver {
            listener,
            state: receiver,
            seen,
        },
    ))
}
impl<T: Send + 'static> PreparedWatchSender<T> {
    /// Reserve the actual publication version and sender before user work.
    /// # Errors
    /// Returns version-slot or sender ownership/count admission refusal before publication work.
    pub fn reserve_publication(&self) -> Result<PreparedWatchPublication<T>, MemoryError> {
        let sender = self.try_clone()?;
        let version = sender.state.versions.checkout()?;
        Ok(PreparedWatchPublication { version, sender })
    }
    /// Retain another sender, with checked physical owner and sender count.
    /// # Errors
    /// Returns actual state, pool, listener or sender-count admission refusal; the original owner remains unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        let state = self.state.try_clone()?;
        state.value.with(|value| {
            value.senders = value
                .senders
                .checked_add(1)
                .ok_or(MemoryError::OwnerLimit)?;
            Ok::<(), MemoryError>(())
        })?;
        Ok(Self { state })
    }
    /// Publish even when no receivers remain. A refusal returns the original T.
    /// # Errors
    /// Returns actual version-slot admission refusal together with the original value.
    pub fn publish_retained(&self, next: T) -> Result<(), (MemoryError, T)> {
        let mut lease = match self.state.versions.checkout() {
            Ok(lease) => lease,
            Err(error) => return Err((error, next)),
        };
        let stale = lease
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(next);
        let version = Version {
            slot: Some(lease.share()),
        };
        drop(stale);
        let old = self
            .state
            .value
            .with(|value| value.current.replace(version));
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(move || drop(old));
        failures.capture(|| self.state.changed.notify_all());
        failures.finish();
        Ok(())
    }
}
impl<T: Send + 'static> Drop for PreparedWatchSender<T> {
    fn drop(&mut self) {
        let last = self.state.value.with(|value| {
            value.senders -= 1;
            value.senders == 0
        });
        if last {
            self.state.changed.notify_all();
        }
    }
}
impl<T: Send + 'static> PreparedWatchReceiver<T> {
    /// Reserve another listener and retain the same last-seen version identity.
    /// # Errors
    /// Returns actual state, pool, listener or sender-count admission refusal; the original owner remains unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        let state = self.state.try_clone()?;
        let listener = state.changed.listen()?;
        Ok(Self {
            listener,
            state,
            seen: self.seen,
        })
    }
    /// Retain the latest actual version and mark that version observed.
    /// # Errors
    /// Returns actual current-version ownership admission refusal before updating the observed version.
    pub fn borrow_and_update(&mut self) -> Result<Option<PreparedWatchView<T>>, MemoryError> {
        let version = self
            .state
            .value
            .with(|value| value.current.as_ref().map(Version::try_clone).transpose())?;
        let Some(version) = version else {
            return Ok(None);
        };
        if let Some(id) = version.id() {
            self.seen = id;
        }
        Ok(Some(PreparedWatchView { version }))
    }
    /// Wait for an unseen version; a final unseen update precedes sender closure.
    /// # Errors
    /// Returns `PreparedWatchClosed` once no senders remain and the latest version has been observed.
    pub async fn changed(&mut self) -> Result<(), PreparedWatchClosed> {
        std::future::poll_fn(|cx| {
            self.listener.reset();
            let _ = self.listener.poll(cx);
            self.state.value.with(|value| {
                if let Some(id) = value.current.as_ref().and_then(Version::id)
                    && id != self.seen
                {
                    self.seen = id;
                    Poll::Ready(Ok(()))
                } else if value.senders == 0 {
                    Poll::Ready(Err(PreparedWatchClosed))
                } else {
                    Poll::Pending
                }
            })
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::{MemoryPlan, Partition};

    struct ValueDrop {
        number: u8,
        panics: bool,
    }
    impl Drop for ValueDrop {
        fn drop(&mut self) {
            if self.panics {
                std::panic::resume_unwind(Box::new("old watch value panic"));
            }
        }
    }
    struct PanicWake(std::sync::Arc<std::sync::atomic::AtomicUsize>);
    impl std::task::Wake for PanicWake {
        fn wake(self: std::sync::Arc<Self>) {
            self.0.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            std::panic::resume_unwind(Box::new("watch observer panic"));
        }
    }

    #[test]
    fn committed_watch_retires_old_value_and_notifies_despite_both_panicking()
    -> Result<(), MemoryError> {
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };
        use std::task::{Context, Waker};

        let region = RegionId::named("watch-commit-unwind");
        let capacity = Bytes::new(64 * 1024);
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .prepare()?;
        let pool = PreparedWatchPool::prepare(&memory, region, 1, 1, 2)?;
        for preclaimed in [false, true] {
            let (sender, mut receiver) = pool
                .try_watch(ValueDrop {
                    number: 1,
                    panics: true,
                })
                .map_err(|(error, _)| error)?;
            let calls = Arc::new(AtomicUsize::new(0));
            let waker = Waker::from(Arc::new(PanicWake(Arc::clone(&calls))));
            {
                let mut changed = std::pin::pin!(receiver.changed());
                assert!(
                    std::future::Future::poll(changed.as_mut(), &mut Context::from_waker(&waker))
                        .is_pending()
                );
            }
            let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let next = ValueDrop {
                    number: 2,
                    panics: false,
                };
                if preclaimed {
                    sender.reserve_publication()?.publish(next);
                } else {
                    sender.publish_retained(next).map_err(|(error, _)| error)?;
                }
                Ok::<_, MemoryError>(())
            }));
            assert_eq!(
                outcome
                    .err()
                    .and_then(|payload| payload.downcast::<&str>().ok())
                    .as_deref(),
                Some(&"old watch value panic")
            );
            assert_eq!(calls.load(Ordering::Relaxed), 1);
            let view = receiver
                .borrow_and_update()?
                .ok_or(MemoryError::ConstructionUnbound)?;
            assert_eq!(
                view.borrow()
                    .and_then(|borrow| borrow.get().map(|value| value.number)),
                Some(2)
            );
            drop(view);
            drop((receiver, sender));
        }
        Ok(())
    }

    #[test]
    fn cold_watch_metadata_publishes_and_reuses_versions_without_allocating()
    -> Result<(), MemoryError> {
        let region = RegionId(0);
        let capacity = Bytes::new(64 * 1024);
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .prepare()?;
        let pool = PreparedWatchPool::prepare(&memory, region, 1, 2, 2)?;
        let _memory = memory.seal();

        let (result, count) = crate::telemetry::counted_test_allocations(|| {
            let (sender, mut receiver) = pool.try_watch(1).map_err(|(error, _)| error)?;
            let mut other = receiver.try_clone()?;
            let first = receiver.borrow_and_update()?;
            sender.reserve_publication()?.publish(2);
            let second = other.borrow_and_update()?;
            assert!(matches!(
                sender.publish_retained(3),
                Err((MemoryError::NoSlot, 3))
            ));
            drop(first);
            sender.publish_retained(3).map_err(|(error, _)| error)?;
            drop(second);
            drop((receiver, other, sender));
            let (sender, _) = pool.try_watch(4).map_err(|(error, _)| error)?;
            drop(sender);
            Ok::<_, MemoryError>(())
        });
        result?;
        assert_eq!(count, 0);
        Ok(())
    }
}
