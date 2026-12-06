//! A single-permit gate using the prepared FIFO semaphore.
use crate::memory::{Bytes, MemoryError, PreparedMemory, RegionId};
use crate::{PreparedSemaphore, PreparedSemaphoreAcquire, PreparedSemaphoreError};
use std::num::NonZeroUsize;

/// A bounded gate with physically prepared waiter storage.
///
/// An admitted entry returns a semaphore acquisition whose permit releases on
/// drop; its `with_context` adapter uses the graph's cancellation listener.
pub struct PreparedGate {
    /// Single-permit prepared semaphore implementing exclusive gate ownership.
    semaphore: PreparedSemaphore,
}

impl PreparedGate {
    /// Payload and pool bytes; allocator headers and alignment padding are extra.
    ///
    /// # Errors
    /// Returns a memory error if the underlying semaphore state/listener layout or combined storage demand overflows.
    pub fn storage_bytes(waiters: usize) -> Result<Bytes, MemoryError> {
        PreparedSemaphore::storage_bytes(waiters)
    }

    /// Prepare the gate and caller-selected concurrent waiter capacity.
    ///
    /// # Errors
    /// Returns a prepared-semaphore error if the selected region cannot provide the gate state and its configured waiter backing.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        waiters: usize,
    ) -> Result<Self, PreparedSemaphoreError> {
        let capacity = NonZeroUsize::MIN;
        Ok(Self {
            semaphore: PreparedSemaphore::prepare(memory, region, capacity, 1, waiters)?,
        })
    }

    /// Retain the existing prepared gate without creating a new allocation.
    ///
    /// # Errors
    /// Returns a memory error if retaining the underlying semaphore state fails.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            semaphore: self.semaphore.try_clone()?,
        })
    }

    /// Admit one FIFO entry before polling; dropping it cancels its reservation.
    ///
    /// # Errors
    /// Returns a prepared-semaphore error if the gate is closed or its waiter/control ownership cannot be admitted.
    pub fn enter(&self) -> Result<PreparedSemaphoreAcquire, PreparedSemaphoreError> {
        self.semaphore.acquire(NonZeroUsize::MIN)
    }

    /// Close new and queued entries and wake admitted waiters.
    #[must_use]
    pub fn close_now(&self) -> bool {
        self.semaphore.close_now()
    }
}
