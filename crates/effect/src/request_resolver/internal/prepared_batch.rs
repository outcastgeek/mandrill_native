use super::RequestResolverError;
use crate::memory::{
    Bytes, FixedVector, FramePool, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotLease,
    SlotPool,
};
use crate::{
    CleanupFailures, Exit, Finalization, PreparedCleanupConfig, PreparedCleanupPool,
    PreparedExitMapper, SharedValue,
};
use std::mem::MaybeUninit;
use std::ops::Range;
use std::sync::{Mutex, MutexGuard};

/// One admitted request position, including its output and completion reservation.
pub(super) struct Position<Q, A, E: Send + 'static> {
    /// Input payload until the resolver consumes this position.
    pub(super) request: Option<Q>,
    /// Written terminal outcome until publication takes it.
    outcome: Option<Exit<A, E>>,
    /// Preheld destination for mapping and retaining the terminal outcome.
    completion: Option<CompletionStorage<A, E>>,
}

impl<Q, A, E: Send + 'static> Position<Q, A, E> {
    /// Initialize an unwritten position with its retained completion storage.
    pub(super) const fn new(completion: CompletionStorage<A, E>) -> Self {
        Self {
            request: None,
            outcome: None,
            completion: Some(completion),
        }
    }
}

/// Exclusive payload cell initialized when a shared value is published.
type PayloadSlot<T> = SlotLease<'static, MaybeUninit<crate::memory::MetadataLock<T>>>;
/// Regional pool of vacant shared-value payload cells.
type PayloadPool<T> = SlotPool<'static, MaybeUninit<crate::memory::MetadataLock<T>>>;
/// Fixed list of reserved error payload owners.
type Errors<E> = FixedVector<'static, PayloadSlot<E>>;

/// Reusable regional lists admitting error payloads for each completion.
pub(super) type ErrorLists<E> = SlotPool<'static, Errors<E>>;

/// Retirement guard returning unused error payloads before their list slot.
struct ReservedErrors<E: Send + 'static>(
    /** Exclusive list holding the preadmitted error cells. */ SlotLease<'static, Errors<E>>,
);

impl<E: Send + 'static> Drop for ReservedErrors<E> {
    /// Return unused payload slots while the error list is still leased.
    fn drop(&mut self) {
        self.0.clear();
    }
}

/// Regional backing for sharing request outcomes and their cleanup diagnostics.
pub(super) struct CompletionPools<A, E: Send + 'static> {
    /// Cells reserved for successful result values.
    pub(super) values: PayloadPool<A>,
    /// Cells reserved for primary and retained secondary errors.
    pub(super) errors: PayloadPool<E>,
    /// Fixed lists carrying reserved error cells for individual completions.
    pub(super) lists: ErrorLists<E>,
    /// Prepared backing for the mapped cleanup failure suffix.
    pub(super) cleanup: PreparedCleanupConfig<RequestResolverError<E>>,
    /// Maximum number of secondary cleanup failures retained per outcome.
    pub(super) retained: usize,
}

impl<A, E: Send + 'static> CompletionPools<A, E> {
    /// Size the regional payload, error-list, and diagnostic inventory.
    pub(super) fn storage_bytes(
        values: usize,
        cleanup_copies: usize,
        retained: usize,
    ) -> Result<Bytes, MemoryError> {
        let per_outcome = retained
            .checked_add(2)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let error_slots = values
            .checked_mul(per_outcome)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let list = std::alloc::Layout::array::<PayloadSlot<E>>(per_outcome)
            .map_err(|_| MemoryError::InvalidLayout)?;
        PayloadPool::<A>::storage_bytes(values)?
            .checked_add(PayloadPool::<E>::storage_bytes(error_slots)?)?
            .checked_add(ErrorLists::<E>::storage_bytes(values)?)?
            .checked_add(Bytes::new(list.size()).checked_mul(values)?)?
            .checked_add(
                PreparedCleanupPool::<RequestResolverError<E>>::storage_bytes(
                    cleanup_copies,
                    retained,
                )?,
            )?
            .checked_add(FramePool::storage_bytes(
                cleanup_copies,
                PreparedCleanupPool::<RequestResolverError<E>>::frame_layout(),
            )?)
    }

    /// Prepare all shared-value and diagnostic backing for completion publication.
    pub(super) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        values: usize,
        cleanup_copies: usize,
        retained: usize,
    ) -> Result<Self, MemoryError> {
        let per_outcome = retained
            .checked_add(2)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let error_slots = values
            .checked_mul(per_outcome)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let values = memory.slots(region, values, |_| Ok(MaybeUninit::uninit()))?;
        let lists = memory.slots(region, values.capacity(), |_| {
            FixedVector::prepare(memory.allocator(region)?, per_outcome)
        })?;
        let errors = memory.slots(region, error_slots, |_| Ok(MaybeUninit::uninit()))?;
        let pool = PreparedCleanupPool::prepare(memory, region, cleanup_copies, retained)?;
        let frames = memory.frames(
            region,
            cleanup_copies,
            PreparedCleanupPool::<RequestResolverError<E>>::frame_layout(),
        )?;
        Ok(Self {
            values,
            errors,
            lists,
            cleanup: PreparedCleanupConfig::new(pool, frames),
            retained,
        })
    }

    /// Admit value, error and diagnostic ownership before executing the request.
    pub(super) fn reserve(&self) -> Result<CompletionStorage<A, E>, MemoryError> {
        let mut errors = ReservedErrors(self.lists.checkout()?);
        for _ in 0..errors.0.capacity() {
            errors.0.push_reserved(self.errors.checkout()?);
        }
        Ok(CompletionStorage {
            value: self.values.checkout()?,
            errors,
            // Resolver completion projects to its declared retained suffix;
            // admit a carrier that preserves every entry of that projection.
            diagnostics: PreparedExitMapper::admit_bounded(&self.cleanup, self.retained)?,
            retained: self.retained,
        })
    }

    /// Retain access to the same pools without preparing another inventory.
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            values: self.values.try_clone()?,
            errors: self.errors.try_clone()?,
            lists: self.lists.try_clone()?,
            cleanup: self.cleanup.try_clone()?,
            retained: self.retained,
        })
    }

    /// Admit a new destination for observing cleanup diagnostics.
    pub(super) fn reserve_diagnostics(&self) -> Result<Diagnostics<E>, MemoryError> {
        self.cleanup.reserve_failures()
    }
}

/// Cleanup failure suffix retained in the resolver's expected error type.
pub(super) type Diagnostics<E> = CleanupFailures<RequestResolverError<E>>;

/// Preheld payload and diagnostic slots for publishing one request outcome.
pub(super) struct CompletionStorage<A, E: Send + 'static> {
    /// Reserved cell for the success value if the request succeeds.
    value: PayloadSlot<A>,
    /// Reserved cells for the expected errors retained by the outcome.
    errors: ReservedErrors<E>,
    /// Prepared mapper that preserves the configured cleanup suffix.
    diagnostics: PreparedExitMapper<RequestResolverError<E>>,
    /// Maximum secondary failure count selected for publication.
    retained: usize,
}

impl<A, E: Send + 'static> CompletionStorage<A, E> {
    /// Map expected errors into preheld shared payloads and return the unused success cell.
    pub(super) fn share<B>(
        self,
        outcome: Exit<B, E>,
        error: impl Fn(SharedValue<E>) -> RequestResolverError<E>,
    ) -> (Exit<B, RequestResolverError<E>>, PayloadSlot<A>) {
        let Self {
            value,
            mut errors,
            diagnostics,
            retained,
        } = self;
        // Primary, first, and each retained secondary have preheld cells.
        let result = diagnostics.map_retained(outcome, retained, |reason| {
            let Some(slot) = errors.0.pop() else {
                if let Err(payload) =
                    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(reason)))
                {
                    crate::defect::retire_panic_payload(payload);
                }
                return RequestResolverError::Memory(MemoryError::UnsupportedRunContract);
            };
            error(SharedValue::from_reserved(slot, reason))
        });
        (result, value)
    }

    /// Transfer only the retained cleanup suffix backing to an observer.
    pub(super) fn into_diagnostics(self) -> Diagnostics<E> {
        self.diagnostics.into_rest()
    }
}

/// Fixed regional table of request positions.
type Positions<Q, A, E> = FixedVector<'static, Position<Q, A, E>>;
/// Gate protecting the request and outcome slots in a prepared batch.
pub(super) type ValueTable<Q, A, E> = Mutex<Positions<Q, A, E>>;

/// Shared owner that clears a reusable position table on final retirement.
pub(super) struct BatchValues<Q: 'static, A: 'static, E: Send + 'static>(
    /// Retained table slot, vacant only after ownership is taken for retirement.
    Option<SharedSlot<'static, ValueTable<Q, A, E>>>,
);

impl<Q, A, E: Send + 'static> BatchValues<Q, A, E> {
    /// Take ownership of a populated prepared table.
    pub(super) const fn new(values: SharedSlot<'static, ValueTable<Q, A, E>>) -> Self {
        Self(Some(values))
    }

    /// Lock the retained position table or report absent runtime backing.
    fn table(&self) -> Result<MutexGuard<'_, Positions<Q, A, E>>, MemoryError> {
        Ok(self
            .0
            .as_ref()
            .ok_or(MemoryError::MissingRuntimeStorage)?
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner))
    }

    /// Retain the same prepared table without copying its contents.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        self.0
            .as_ref()
            .ok_or(MemoryError::MissingRuntimeStorage)?
            .try_clone()
            .map(Self::new)
    }

    /// Validate a range and admit separate table owners for the writer and expected identity.
    pub(super) fn view(
        &self,
        range: Range<usize>,
        first_copy: Diagnostics<E>,
    ) -> Result<PreparedValueBatch<Q, A, E>, MemoryError> {
        self.table()?
            .as_slice()
            .get(range.clone())
            .ok_or(MemoryError::InvalidRange)?;
        Ok(PreparedValueBatch {
            first_copy,
            expected: BatchIdentity {
                values: self.try_clone()?,
                range: range.clone(),
            },
            writer: PreparedRequestBatch {
                values: self.try_clone()?,
                range,
                read: 0,
                written: 0,
                failure: None,
            },
        })
    }
}

impl<Q, A, E: Send + 'static> Drop for BatchValues<Q, A, E> {
    /// Clear the table on its final release, before the regional slot is recycled.
    fn drop(&mut self) {
        if let Some(shared) = self.0.take()
            && let Some(mut lease) = shared.into_last()
        {
            lease
                .get_mut()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .clear();
        }
    }
}

/// Admitted callback input paired with verification identity and first diagnostic storage.
pub(super) struct PreparedValueBatch<Q: 'static, A: 'static, E: Send + 'static> {
    /// Cleanup storage reserved for the first observer of a batch failure.
    pub(super) first_copy: Diagnostics<E>,
    /// Table allocation identity and range expected back from the callback.
    pub(super) expected: BatchIdentity<Q, A, E>,
    /// Writer transferred to the prepared resolver callback.
    pub(super) writer: PreparedRequestBatch<Q, A, E>,
}

/// Clone a complete outcome into admitted diagnostic storage or report a defect.
pub(super) fn clone_with_diagnostics<A: Clone, E: Clone>(
    outcome: &Exit<A, E>,
    destination: &mut Option<CleanupFailures<E>>,
) -> Exit<A, E> {
    try_clone_with_diagnostics(outcome, destination, |value| Ok(value.clone()))
        .unwrap_or_else(|error| Exit::Die(error.into()))
}

/// Retain an outcome using the supplied success-owner copier and reserved diagnostics.
pub(super) fn try_clone_with_diagnostics<A, E: Clone>(
    outcome: &Exit<A, E>,
    destination: &mut Option<CleanupFailures<E>>,
    retain_value: impl FnOnce(&A) -> Result<A, MemoryError>,
) -> Result<Exit<A, E>, MemoryError> {
    use crate::{CleanupFailure, PrimaryOutcome};
    /// Retain one cleanup failure, preserving its error, defect, or interruption classification.
    fn retain_failure<E: Clone>(
        failure: &CleanupFailure<E>,
    ) -> Result<CleanupFailure<E>, MemoryError> {
        Ok(match failure {
            CleanupFailure::ReleaseFailure(error) => CleanupFailure::ReleaseFailure(error.clone()),
            CleanupFailure::ReleaseDefect(defect) => {
                CleanupFailure::ReleaseDefect(defect.try_clone()?)
            }
            CleanupFailure::ReleaseInterrupted => CleanupFailure::ReleaseInterrupted,
        })
    }
    Ok(match outcome {
        Exit::Success(value) => Exit::Success(retain_value(value)?),
        Exit::Fail(error) => Exit::Fail(error.clone()),
        Exit::Die(defect) => Exit::Die(defect.try_clone()?),
        Exit::Interrupted => Exit::Interrupted,
        Exit::FinalizationFailed(source) => {
            let primary = match &source.primary {
                PrimaryOutcome::Succeeded => PrimaryOutcome::Succeeded,
                PrimaryOutcome::Failed(error) => PrimaryOutcome::Failed(error.clone()),
                PrimaryOutcome::Defected(defect) => PrimaryOutcome::Defected(defect.try_clone()?),
                PrimaryOutcome::WasInterrupted => PrimaryOutcome::WasInterrupted,
            };
            let first = retain_failure(&source.first)?;
            let reserved = destination.is_some();
            let mut rest = if let Some(rest) = destination.take() {
                rest
            } else {
                // The existing ordinary observer path owns a separate Vec;
                // reserve it fallibly rather than using infallible Clone.
                let mut values = Vec::new();
                values
                    .try_reserve_exact(source.rest.len())
                    .map_err(|_| MemoryError::BackingAllocationFailed)?;
                CleanupFailures::from(values)
            };
            for failure in &source.rest {
                match retain_failure(failure) {
                    Ok(failure) => rest.push(failure),
                    Err(error) => {
                        if reserved {
                            rest.clear();
                            *destination = Some(rest);
                        }
                        return Err(error);
                    }
                }
            }
            Exit::FinalizationFailed(Finalization {
                primary,
                first,
                rest,
            })
        }
    })
}

/// Expected owner and position range used to verify returned prepared batch output.
pub(super) struct BatchIdentity<Q: 'static, A: 'static, E: Send + 'static> {
    /// Shared reference to the exact expected table.
    values: BatchValues<Q, A, E>,
    /// Position range that belongs to this callback invocation.
    range: Range<usize>,
}

impl<Q, A, E: Send + 'static> BatchIdentity<Q, A, E> {
    /// Accept a returned writer only if its range and retained table match.
    pub(super) fn accepts(&self, batch: &PreparedRequestBatch<Q, A, E>) -> bool {
        self.range == batch.range
            && self
                .values
                .0
                .as_ref()
                .zip(batch.values.0.as_ref())
                .is_some_and(|(expected, actual)| expected.same_slot(actual))
    }

    /// Transfer the reserved completion for a position within the validated range.
    pub(super) fn take_completion(&self, offset: usize) -> Option<CompletionStorage<A, E>> {
        let index = self.range.clone().nth(offset)?;
        self.values
            .table()
            .ok()?
            .as_mut_slice()
            .get_mut(index)?
            .completion
            .take()
    }

    /// Verify that every position still owns its completion reservation.
    pub(super) fn verify_completions(&self) -> bool {
        self.values.table().is_ok_and(|values| {
            values
                .as_slice()
                .get(self.range.clone())
                .is_some_and(|positions| {
                    positions
                        .iter()
                        .all(|position| position.completion.is_some())
                })
        })
    }
}

/// The owned inputs and fixed result writer for one admitted resolver group.
/// Return this batch from the loader after writing one outcome per input in order.
pub struct PreparedRequestBatch<Q: 'static, A: 'static, E: Send + 'static> {
    /// Retained regional table supplying input payloads and outcome slots.
    values: BatchValues<Q, A, E>,
    /// Admitted positions accessible through this writer.
    range: Range<usize>,
    /// Count of request inputs already taken in order.
    read: usize,
    /// Count of successfully written outcomes.
    written: usize,
    /// First write refusal that remains visible through final validation.
    failure: Option<MemoryError>,
}

impl<Q, A, E: Send + 'static> PreparedRequestBatch<Q, A, E> {
    /// The number of requested outcomes in this group.
    #[must_use]
    pub fn len(&self) -> usize {
        self.range.len()
    }

    /// Whether the batch has no requests.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.range.is_empty()
    }

    /// Take the next owned request in its original group order.
    pub fn next_request(&mut self) -> Option<Q> {
        let index = self.range.clone().nth(self.read)?;
        let request = self
            .values
            .table()
            .ok()?
            .as_mut_slice()
            .get_mut(index)?
            .request
            .take();
        self.read += 1;
        request
    }

    /// Append an outcome. A refused append prevents publication of the batch.
    ///
    /// # Errors
    /// Returns a previously recorded failure, `CapacityExceeded` if the batch
    /// has no remaining outcome position, or the backing-table access error.
    /// Returns `InvalidRange` for a missing or already populated position.
    /// Any new failure remains recorded to prevent later batch publication.
    pub fn push(&mut self, outcome: Exit<A, E>) -> Result<(), MemoryError> {
        if let Some(error) = self.failure {
            return Err(error);
        }
        let Some(index) = self.range.clone().nth(self.written) else {
            let error = MemoryError::CapacityExceeded {
                resource: 0,
                requested: self.written.saturating_add(1),
                available: self.len(),
                control: true,
            };
            self.failure = Some(error);
            return Err(error);
        };
        let appended = (|| {
            let mut values = self.values.table()?;
            let position = values
                .as_mut_slice()
                .get_mut(index)
                .ok_or(MemoryError::InvalidRange)?;
            if position.outcome.is_some() {
                return Err(MemoryError::InvalidRange);
            }
            position.outcome = Some(outcome);
            drop(values);
            Ok(())
        })();
        if let Err(error) = appended {
            self.failure = Some(error);
            return Err(error);
        }
        self.written += 1;
        Ok(())
    }

    /// Read the successful write count unless a refused write invalidated the batch.
    pub(super) fn written(&self) -> Result<usize, MemoryError> {
        self.failure.map_or(Ok(self.written), Err)
    }

    /// Transfer both the written outcome and its completion reservation under one table lock.
    pub(super) fn take_outcome_and_completion(
        &self,
        offset: usize,
    ) -> Option<(Exit<A, E>, CompletionStorage<A, E>)> {
        let index = self.range.clone().nth(offset)?;
        let mut table = self.values.table().ok()?;
        let position = table.as_mut_slice().get_mut(index)?;
        if position.outcome.is_none() || position.completion.is_none() {
            return None;
        }
        let outcome = position.outcome.take()?;
        let completion = position.completion.take()?;
        drop(table);
        Some((outcome, completion))
    }

    /// Check that every position has an outcome and a completion reservation.
    pub(super) fn verify_outcomes(&self) -> bool {
        self.values.table().is_ok_and(|values| {
            values
                .as_slice()
                .get(self.range.clone())
                .is_some_and(|positions| {
                    positions
                        .iter()
                        .all(|position| position.outcome.is_some() && position.completion.is_some())
                })
        })
    }
}
