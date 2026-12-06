//! Regional facade over the existing prepared FIFO semaphore engine.
use super::{Backend, Semaphore, SemaphoreError, SemaphorePermit};
use crate::memory::{
    Bytes, FramePool, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool,
};
use crate::{
    Effect, EffectConstruction, Exit, PreparedSemaphore, PreparedSemaphoreError,
    PreparedSemaphorePermit,
};
use futures_util::future::{Either, select};
use std::num::NonZeroUsize;
use std::pin::pin;

/// Startup descriptor for fresh runtime semaphore instances and physical waiters.
/// Every handle, pending acquisition and permit retains its instance lease.
pub struct SemaphoreMemory {
    /// Pool of semaphore instances, each with its own prepared waiter storage.
    instances: SlotPool<'static, PreparedSemaphore>,
    /// Regional recipe backing shared by handles and deferred operations.
    recipes: FramePool<'static>,
    /// Maximum permit count initialized for every instance in this pool.
    capacity: NonZeroUsize,
}
impl SemaphoreMemory {
    /// Payload/pool estimate, excluding region allocation headers and padding.
    ///
    /// # Errors
    /// Returns a memory error if the instance/waiter layouts or combined storage demand overflow.
    pub fn storage_bytes(instances: usize, waiters: usize) -> Result<Bytes, MemoryError> {
        SlotPool::<PreparedSemaphore>::storage_bytes(instances)?
            .checked_add(PreparedSemaphore::storage_bytes(waiters)?.checked_mul(instances)?)
    }
    ///
    /// # Errors
    /// Returns a semaphore error if preparing an instance fails, or a memory error wrapped in `SemaphoreError` if retaining recipe storage or provisioning the selected region fails.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: NonZeroUsize,
        waiters: usize,
        instances: usize,
        recipes: &FramePool<'static>,
    ) -> Result<Self, SemaphoreError> {
        let recipes = recipes.try_clone().map_err(SemaphoreError::Memory)?;
        let mut semantic = None;
        let slots = memory.slots(region, instances, |_| {
            match PreparedSemaphore::prepare(memory, region, capacity, capacity.get(), waiters) {
                Ok(value) => Ok(value),
                Err(PreparedSemaphoreError::Memory(error)) => Err(error),
                Err(PreparedSemaphoreError::Semaphore(error)) => {
                    semantic = Some(error);
                    Err(MemoryError::InvalidLayout)
                }
            }
        });
        let instances = match slots {
            Ok(instances) => instances,
            Err(error) => return Err(semantic.unwrap_or(SemaphoreError::Memory(error))),
        };
        Ok(Self {
            instances,
            recipes,
            capacity,
        })
    }
    ///
    /// # Errors
    /// Returns a memory error if retaining the instance pool or recipe frames fails.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            instances: self.instances.try_clone()?,
            recipes: self.recipes.try_clone()?,
            capacity: self.capacity,
        })
    }
    /// Check out and reset a fresh instance after validating the initial permit count.
    pub(super) fn create(&self, initially_available: usize) -> Result<Semaphore, SemaphoreError> {
        if initially_available > self.capacity.get() {
            return Err(SemaphoreError::InvalidInitialPermits);
        }
        let recipes = self.recipes.try_clone().map_err(SemaphoreError::Memory)?;
        let owner = self
            .instances
            .try_checkout()
            .map_err(SemaphoreError::Memory)?;
        owner
            .reset_instance(initially_available)
            .map_err(SemaphoreError::Memory)?;
        Ok(Semaphore {
            backend: Backend::Regional(RegionalHandle {
                owner: owner.share(),
                recipes,
            }),
        })
    }
}
/// Retained regional semaphore instance paired with its effect-construction frames.
pub(super) struct RegionalHandle {
    /// Shared owner that keeps the semaphore instance checked out.
    owner: SharedSlot<'static, PreparedSemaphore>,
    /// Frame pool used to build operations against the instance.
    recipes: FramePool<'static>,
}
impl RegionalHandle {
    /// Retain the same instance and recipe backing without issuing a new semaphore.
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            recipes: self.recipes.try_clone()?,
        })
    }
    /// Return the immutable capacity configured for this instance.
    pub(super) fn capacity(&self) -> NonZeroUsize {
        self.owner.capacity()
    }
    /// Check that no alias or outstanding indexed permit or waiter prevents reuse.
    pub(super) fn is_idle_indexed(&self) -> bool {
        self.owner.is_unique() && self.owner.is_idle_indexed()
    }
    /// Close the indexed semaphore synchronously and report whether it transitioned.
    pub(super) fn close_now(&self) -> bool {
        self.owner.close_now()
    }
}
/// Permit with an independent retain on its enclosing regional semaphore.
pub(super) struct RegionalPermit {
    /// Prepared engine permit responsible for refunding the acquired count.
    permit: PreparedSemaphorePermit,
    // Declared after permit so the engine guard releases before recycling the
    // enclosing descriptor instance, including unwind and cancellation paths.
    /// Keeps the instance reserved until after the permit has released.
    _owner: SharedSlot<'static, PreparedSemaphore>,
}
impl RegionalPermit {
    /// Return the acquired count through the prepared engine.
    pub(super) fn release_now(&mut self) -> Result<bool, SemaphoreError> {
        self.permit.release_now()
    }
}
/// Preserve the distinction between semantic semaphore errors and physical storage refusal.
const fn error(error: &PreparedSemaphoreError) -> SemaphoreError {
    match error {
        PreparedSemaphoreError::Memory(error) => SemaphoreError::Memory(*error),
        PreparedSemaphoreError::Semaphore(error) => *error,
    }
}
/// Select the instance's regional recipe pool and capacity-error mapping.
fn construction<R>(
    handle: &RegionalHandle,
) -> Result<EffectConstruction<R, SemaphoreError>, MemoryError> {
    crate::effect! { construction; pool: &handle.recipes, on_capacity: SemaphoreError::Memory, }
}
/// Retain the instance and admit its recipe before building an operation.
fn prepared<A, R>(
    handle: &RegionalHandle,
    make: impl FnOnce(
        RegionalHandle,
        &EffectConstruction<R, SemaphoreError>,
    ) -> Effect<A, SemaphoreError, R>,
) -> Effect<A, SemaphoreError, R>
where
    A: Send + 'static,
    R: Send + Sync + 'static,
{
    let storage = match construction(handle) {
        Ok(storage) => storage,
        Err(error) => return Effect::capacity_refused(error, SemaphoreError::Memory),
    };
    match handle.try_clone() {
        Ok(handle) => make(handle, &storage),
        Err(error) => Effect::construction_refused(&storage, error),
    }
}
/// Build a synchronous observation of the instance's current permit count.
pub(super) fn available<R: Send + Sync + 'static>(
    handle: &RegionalHandle,
) -> Effect<usize, SemaphoreError, R> {
    prepared(handle, |handle, storage| {
        crate::effect_sync! { storage: storage, body: move || handle.owner.available_now(), }
    })
}
/// Add permits through the regional recipe, respecting interruption before updating the count.
pub(super) fn add_permits<R: Send + Sync + 'static>(
    handle: &RegionalHandle,
    count: NonZeroUsize,
) -> Effect<(), SemaphoreError, R> {
    prepared(handle, |handle, storage| {
        Effect::new_in(storage, move |_, context, finish| {
            let outcome = if context.cancelled() {
                Exit::Interrupted
            } else {
                match handle.owner.add_permits_now(count) {
                    Ok(()) => Exit::Success(()),
                    Err(error) => Exit::Fail(error),
                }
            };
            finish
                .call(outcome)
                .unwrap_or(crate::internal::runtime::Step::Done)
        })
    })
}
/// Try immediate acquisition after validating capacity and retaining a permit owner.
pub(super) fn try_acquire<R: Send + Sync + 'static>(
    handle: &RegionalHandle,
    count: NonZeroUsize,
) -> Effect<Option<SemaphorePermit>, SemaphoreError, R> {
    prepared(handle, |handle, storage| {
        Effect::new_in(storage, move |_, context, finish| {
            let outcome = if count > handle.owner.capacity() {
                Exit::Fail(SemaphoreError::RequestExceedsCapacity)
            } else if context.cancelled() {
                Exit::Interrupted
            } else {
                let result = handle
                    .owner
                    .try_clone()
                    .map_err(SemaphoreError::Memory)
                    .and_then(|owner| {
                        handle
                            .owner
                            .try_acquire_now(count)
                            .map_err(|failure| error(&failure))
                            .map(|permit| {
                                permit.map(|permit| SemaphorePermit {
                                    inner: None,
                                    regional: Some(RegionalPermit {
                                        permit,
                                        _owner: owner,
                                    }),
                                    count,
                                })
                            })
                    });
                match result {
                    Ok(value) => Exit::Success(value),
                    Err(error) => Exit::Fail(error),
                }
            };
            finish
                .call(outcome)
                .unwrap_or(crate::internal::runtime::Step::Done)
        })
    })
}
/// Wait for a FIFO grant using an admitted cancellation observer and refund a grant lost to interruption.
pub(super) fn acquire<R: Send + Sync + 'static>(
    handle: &RegionalHandle,
    count: NonZeroUsize,
) -> Effect<SemaphorePermit, SemaphoreError, R> {
    prepared(handle, |handle, storage| {
        // This leaf only waits on the engine/cancellation observer and returns
        // Success, Fail or Interrupted (the future wrapper can catch a panic as
        // Die). It runs no nested Effect and cannot carry cleanup failures.
        crate::effect_future! { exit_with_context; storage: storage, body: move |_, native: crate::NativeContext| {
            let handle = handle.try_clone();
            async move {
                let context = match native.admitted() {
                    Ok(context) => context,
                    Err(error) => return Exit::Fail(SemaphoreError::Memory(error)),
                };
                let cancellation = &context.cancellation;
                let handle = match handle {
                    Ok(handle) => handle,
                    Err(error) => return Exit::Fail(SemaphoreError::Memory(error)),
                };
                if count > handle.owner.capacity() {
                    return Exit::Fail(SemaphoreError::RequestExceedsCapacity);
                }
                let cancellation_masked = context.cancellation_is_masked();
                if !cancellation_masked && cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                // Admit the explicit cancellation observer before engine admission.
                // Ordinary cancellation sources refuse rather than allocating Event
                // listeners behind this regional interface.
                let cancelled = if cancellation_masked {
                    None
                } else {
                    match cancellation.reserve_prepared_wait_owned() {
                        Ok(cancelled) => Some(cancelled),
                        Err(error) => return Exit::Fail(SemaphoreError::Memory(error)),
                    }
                };
                let acquisition = match handle.owner.acquire(count) {
                    Ok(acquisition) => acquisition,
                    Err(failure) => return Exit::Fail(error(&failure)),
                };
                let Some(cancelled) = cancelled else {
                    return match acquisition.await {
                        Ok(permit) => Exit::Success(SemaphorePermit {
                            inner: None,
                            regional: Some(RegionalPermit {
                                permit,
                                _owner: handle.owner,
                            }),
                            count,
                        }),
                        Err(error) => Exit::Fail(error),
                    };
                };
                let acquisition = pin!(acquisition);
                let cancelled = pin!(cancelled.wait());
                match select(acquisition, cancelled).await {
                    Either::Left((Ok(permit), _)) => {
                        if cancellation.is_requested() {
                            drop(permit);
                            Exit::Interrupted
                        } else {
                            Exit::Success(SemaphorePermit {
                                inner: None,
                                regional: Some(RegionalPermit {
                                    permit,
                                    _owner: handle.owner,
                                }),
                                count,
                            })
                        }
                    }
                    Either::Left((Err(error), _)) => {
                        if cancellation.is_requested() {
                            Exit::Interrupted
                        } else {
                            Exit::Fail(error)
                        }
                    }
                    Either::Right(_) => Exit::Interrupted,
                }
            }
        }, }.with_empty_cleanup()
    })
}
/// Build an effect that closes this same semaphore instance on execution.
pub(super) fn close<R: Send + Sync + 'static>(
    handle: &RegionalHandle,
) -> Effect<bool, SemaphoreError, R> {
    prepared(handle, |handle, storage| {
        crate::effect_sync! { storage: storage, body: move || handle.close_now(), }
    })
}

#[cfg(test)]
/// Tests for regional permit transfers, cancellation races, and backing reuse.
mod tests;
