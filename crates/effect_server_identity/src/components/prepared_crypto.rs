//! Application-wide admission for the existing native password workers.

use crate::IdentityError;
use effect::memory::{Bytes, MemoryError, PreparedMemory, RegionId};
use effect::{
    AdmissionError, PreparedAdmissionError, PreparedSemaphore, PreparedSemaphoreError,
    PreparedSemaphorePermit, PreparedSharedValuePool, SemaphoreError, SharedValue,
};
use std::num::NonZeroUsize;
use std::sync::Arc;

/// Regional capacity shared by selected native user-manager compositions.
/// Native cryptographic algorithms, their internal data, and Tokio blocking
/// workers remain with the supplied providers.
pub struct PreparedIdentityCrypto {
    /// Shared application-wide native password-work semaphore.
    workers: PreparedSemaphore,
    /// Prepared shared-value slots retaining active invocation permits.
    retained: PreparedSharedValuePool<PreparedSemaphorePermit>,
    /// Maximum worker request accepted by this selected crypto owner.
    maximum: NonZeroUsize,
}

impl PreparedIdentityCrypto {
    /// Actual regional semaphore and retained invocation records.
    ///
    /// # Errors
    ///
    /// Returns an arithmetic or layout error if the selected manager capacity cannot be represented.
    pub fn storage_bytes(managers: NonZeroUsize) -> Result<Bytes, MemoryError> {
        PreparedSemaphore::storage_bytes(0)?.checked_add(PreparedSharedValuePool::<
            PreparedSemaphorePermit,
        >::storage_bytes(managers.get())?)
    }

    /// Provision the combined worker quota and affine invocation records.
    /// Share the same owner across definitions using this native worker budget.
    ///
    /// # Errors
    ///
    /// Propagates memory or semaphore admission errors while provisioning the selected worker quota and retained records.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        workers: NonZeroUsize,
        managers: NonZeroUsize,
    ) -> Result<Self, IdentityError> {
        Self::storage_bytes(managers).map_err(memory_error)?;
        Ok(Self {
            workers: PreparedSemaphore::prepare(memory, region, workers, workers.get(), 0)
                .map_err(|error| semaphore_error(&error))?,
            retained: PreparedSharedValuePool::prepare(memory, region, managers.get())
                .map_err(memory_error)?,
            maximum: workers,
        })
    }

    /// Reject manager worker limits exceeding this shared cryptographic budget.
    pub(super) fn validate(&self, workers: NonZeroUsize) -> Result<(), IdentityError> {
        if workers > self.maximum {
            return Err(IdentityError::Configuration("identity password work limit"));
        }
        Ok(())
    }

    /// Admit a retained manager record and acquire its complete worker quota immediately.
    /// Capacity refusal releases the record without starting native password work.
    pub(super) fn reserve(
        self: &Arc<Self>,
        workers: NonZeroUsize,
    ) -> Result<PreparedPasswordWork, IdentityError> {
        let reservation = self.retained.reserve().map_err(memory_error)?;
        let permit = self
            .workers
            .try_acquire_now(workers)
            .map_err(|error| semaphore_error(&error))?
            .ok_or(IdentityError::Admission(PreparedAdmissionError::Admission(
                AdmissionError::Full,
            )))?;
        Ok(PreparedPasswordWork {
            permit: reservation.publish(permit),
            owner: Arc::clone(self),
            workers,
        })
    }
}

/// Affine admission token transferred to one selected native manager.
/// The underlying work quota follows any retained native child alias.
pub struct PreparedPasswordWork {
    /// Retained worker permit following native child aliases.
    permit: SharedValue<PreparedSemaphorePermit>,
    /// Exact crypto-owner identity that minted this work token.
    owner: Arc<PreparedIdentityCrypto>,
    /// Exact worker count admitted for this native-manager token.
    workers: NonZeroUsize,
}

impl PreparedPasswordWork {
    /// Transfer the retained permit only for the exact selected owner and worker count.
    ///
    /// Mismatched composition returns `WrongConfiguration` and retires this token.
    pub(super) fn admitted_hasher(
        self,
        owner: &Arc<PreparedIdentityCrypto>,
        workers: NonZeroUsize,
    ) -> Result<SharedValue<PreparedSemaphorePermit>, IdentityError> {
        if !Arc::ptr_eq(&self.owner, owner) || self.workers != workers {
            return Err(IdentityError::WrongConfiguration);
        }
        Ok(self.permit)
    }
}

/// Preserve prepared memory refusal in the Identity admission error channel.
const fn memory_error(error: MemoryError) -> IdentityError {
    IdentityError::Admission(PreparedAdmissionError::Memory(error))
}

/// Map closed/full infrastructure separately from invalid worker-budget configuration.
const fn semaphore_error(error: &PreparedSemaphoreError) -> IdentityError {
    match error {
        PreparedSemaphoreError::Memory(error)
        | PreparedSemaphoreError::Semaphore(SemaphoreError::Memory(error)) => memory_error(*error),
        PreparedSemaphoreError::Semaphore(SemaphoreError::Closed) => {
            IdentityError::Admission(PreparedAdmissionError::Admission(AdmissionError::Closed))
        }
        PreparedSemaphoreError::Semaphore(
            SemaphoreError::RequestExceedsCapacity
            | SemaphoreError::InvalidInitialPermits
            | SemaphoreError::CapacityExceeded
            | SemaphoreError::WaiterIdExhausted
            | SemaphoreError::PermitAccountingViolation
            | SemaphoreError::PartitionKeyConsumed,
        ) => IdentityError::Configuration("identity password work limit"),
    }
}
