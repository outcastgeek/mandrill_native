//! Private coordination of shared pending request loads.

use super::{
    BatchRunner, HasRequestScope, RequestBatchInput, RequestResolverError, RequestScope,
    ResolverRunner,
};
use crate::fiber::{PreparedForkDispatch, PreparedUnitFork, PreparedUnitForks};
use crate::internal::notification::notify_all;
use crate::internal::outcome;
use crate::internal::runtime::{self, Context, Step};
use crate::memory::prepared_notification;
use crate::memory::{
    Bytes, FixedVector, FramePool, InitializedSharedSlot, MemoryError, PreparedMemory, RegionId,
    SharedSlot, SlotLease, SlotPool,
};
use crate::{
    Defect, Effect, Exit, Fiber, HasTaskSpawner, LibraryDefect, Request, RequestGroup, RequestKey,
    Scope, SharedValue,
};
use event_listener::Event;
use futures_util::{
    FutureExt,
    future::{Either, select},
};
use std::collections::HashMap;
use std::future::{Future, poll_fn};
use std::mem::MaybeUninit;
use std::panic::AssertUnwindSafe;
use std::pin::{Pin, pin};
use std::sync::{Arc, Mutex, MutexGuard};

/// Prepared batch admission, evaluation, and per-request settlement.
mod direct_batch;
/// Regional input and output ownership for prepared batch callbacks.
mod prepared_batch;
/// Ordinary and regional collectors for resolver outcomes.
mod results;
use direct_batch::{BatchTracking, PreparedBatchTask, PreparedInvocation};
pub use prepared_batch::PreparedRequestBatch;
use prepared_batch::{
    BatchValues, CompletionPools, CompletionStorage, Diagnostics, Position, ValueTable,
    clone_with_diagnostics, try_clone_with_diagnostics,
};
pub use results::PreparedResolvedBatch;
pub(super) use results::ResultCollector;
use results::ResultPool;

/// Type alias for shared result in request resolver internal mod.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
type SharedResult<A, E> = Exit<SharedValue<A>, RequestResolverError<E>>;

// Refusing an observer alias never consumes the canonical recorded outcome.
/// Retain an observer's result without consuming the recorded canonical outcome.
fn clone_shared_result<A: Send + 'static, E: Send + 'static>(
    outcome: &SharedResult<A, E>,
    destination: &mut Option<crate::CleanupFailures<RequestResolverError<E>>>,
) -> SharedResult<A, E> {
    try_clone_with_diagnostics(outcome, destination, SharedValue::try_clone)
        .unwrap_or_else(|error| Exit::Fail(RequestResolverError::Memory(error)))
}
/// Ready output and retained batch fiber observed under the same pending-entry lock.
type ObservationSnapshot<A, E> = (
    Option<SharedResult<A, E>>,
    Option<Fiber<(), RequestResolverError<E>>>,
);

/// Type alias for grouped requests in request resolver internal mod.
///
/// # Type parameters
/// - `Q`: Request type.
/// - `A`: Application value type.
/// - `E`: Domain-error type.
type GroupedRequests<Q, A, E> = Vec<OrdinaryGroup<Q, A, E>>;
/// Validated ordinary request count and capacity admitted per group.
type OrdinaryValidation<Q, A, E> = (usize, GroupedRequests<Q, A, E>);

/// Ordinary batch state reserved before any of its entries become visible to observers.
struct OrdinaryGroup<Q: Send + 'static, A: Send + 'static, E: Send + 'static> {
    /// Batch group identity used to select a resolver invocation.
    group: RequestGroup,
    /// Maximum number of inputs admitted for this group.
    width: usize,
    /// Owned request inputs moved into the resolver.
    payloads: Vec<Q>,
    /// Entry owners transferred to the child batch.
    children: Vec<PendingRef<A, E>>,
    /// Entry aliases retained by the parent to record fork admission.
    parent: Vec<PendingRef<A, E>>,
}
/// Fixed regional storage for owning references to pending entries.
type PendingEntries<A, E> = FixedVector<'static, PendingRef<A, E>>;
/// Regional cells for constructing individual pending records.
type PendingRecords<A, E> = SlotPool<'static, MaybeUninit<Pending<A, E>>>;
/// Two retained capacity tokens for the prepared dispatch and its settlement path.
type ForkPermit = (SharedSlot<'static, ()>, SharedSlot<'static, ()>);
/// Grouped request position, pending entry, and staged publication owner.
type GroupItem<Q, A, E> = (
    RequestGroup,
    usize,
    Option<Q>,
    PendingRef<A, E>,
    Option<PendingRef<A, E>>,
);
/// A bounded range of entries paired with the shared slot keeping it live.
type EntryRange<A, E> = (
    std::ops::Range<usize>,
    SharedSlot<'static, PendingEntries<A, E>>,
);
/// Maps physical admission refusal to the request resolver's expected error.
type CapacityMapper<E> = dyn Fn(MemoryError) -> RequestResolverError<E> + Send + Sync;
/// Prepared resolver storage paired with its selected capacity-error mapper.
pub(super) type PreparedConfiguration<Q, A, E> =
    (PreparedResolverIndex<Q, A, E>, Arc<CapacityMapper<E>>);

/// Explicit limits for prepared request resolution.
#[derive(Clone, Copy, Debug)]
pub struct PreparedResolverCapacity {
    /// Distinct currently pending keys.
    pub pending: usize,
    /// Concurrent batches, including batches suspended on a shared result.
    pub invocations: usize,
    /// Input positions per batch, including duplicate requests.
    pub requests_per_batch: usize,
    /// Maximum encoded bytes in an admitted key identity.
    pub key_bytes: usize,
    /// Maximum encoded bytes in an admitted batch identity.
    pub group_bytes: usize,
    /// Each pool's maximum live success values or expected errors, including
    /// cells reserved for pending requests and values retained by callers.
    pub retained_values: usize,
    /// Total prepared cleanup destinations across admitted work and live results.
    pub cleanup_copies: usize,
    /// Secondary failures retained per cleanup destination beyond the first.
    /// Additional secondary failures are represented by the cleanup overflow diagnostic.
    pub cleanup_retained: usize,
    /// Simultaneous prepared cancellation listeners per selected loader group.
    pub child_cancellation_listeners: usize,
}

/// Actual pending membership and invocation admission for a scoped resolver.
pub struct PreparedResolverIndex<Q: Send + 'static, A: Send + 'static, E: Send + 'static> {
    /// Startup bounds used to size and admit prepared resolver work.
    capacity: PreparedResolverCapacity,
    /// Reusable regional vectors backing the active pending index.
    entries: SlotPool<'static, PendingEntries<A, E>>,
    /// Exclusive staging workspace for concurrent invocations.
    invocations: SlotPool<'static, PreparedWork<Q, A, E>>,
    /// Prepared entry vectors retained throughout batch dispatch and settlement.
    batches: SlotPool<'static, PendingEntries<A, E>>,
    /// Physical request and outcome table backing, when prepared batch storage is selected.
    values: Option<SlotPool<'static, ValueTable<Q, A, E>>>,
    /// Optional result collectors admitted before publishing prepared requests.
    results: Option<ResultPool<A, E>>,
    /// Per-position completion and diagnostic reservations for prepared outcomes.
    completion: Option<CompletionPools<A, E>>,
    /// Regional backing for individually owned pending records.
    pending_records: PendingRecords<A, E>,
    /// Shared prepared change notification channel.
    changes: prepared_notification::Event,
    /// Physical dispatch tokens kept until prepared launch retirement.
    fork_permits: SlotPool<'static, ()>,
    /// Prepared child-fork reservations used by each batch.
    prepared_forks: PreparedUnitForks<RequestResolverError<E>>,
    /// Optional frames in which prepared batch evaluators run.
    batch_evaluation: Option<FramePool<'static>>,
}
impl<Q: Send + 'static, A: Send + 'static, E: Send + 'static> PreparedResolverIndex<Q, A, E> {
    /// Payload bytes for membership, invocation scratch, and shared fork tracking.
    /// The region also needs allocation bookkeeping and alignment space.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the selected membership,
    /// invocation, batch, notification, and fork-tracking storage cannot be represented.
    pub fn storage_bytes(capacity: PreparedResolverCapacity) -> Result<Bytes, MemoryError> {
        let entries = std::alloc::Layout::array::<PendingRef<A, E>>(capacity.pending)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let width = capacity.requests_per_batch;
        let scratch = Bytes::new(
            std::alloc::Layout::array::<PendingRef<A, E>>(width)
                .map_err(|_| MemoryError::InvalidLayout)?
                .size(),
        )
        .checked_add(Bytes::new(
            std::alloc::Layout::array::<GroupItem<Q, A, E>>(width)
                .map_err(|_| MemoryError::InvalidLayout)?
                .size(),
        ))?
        .checked_add(Bytes::new(
            std::alloc::Layout::array::<Q>(width)
                .map_err(|_| MemoryError::InvalidLayout)?
                .size(),
        ))?
        .checked_add(Bytes::new(
            std::alloc::Layout::array::<PreparedLaunch<Q, A, E>>(width)
                .map_err(|_| MemoryError::InvalidLayout)?
                .size(),
        ))?
        .checked_add(Bytes::new(
            std::alloc::Layout::array::<Diagnostics<E>>(width)
                .map_err(|_| MemoryError::InvalidLayout)?
                .size(),
        ))?
        .checked_mul(capacity.invocations)?;
        let batch_slots = capacity.batch_slots()?;
        let batch_data = Bytes::new(
            std::alloc::Layout::array::<PendingRef<A, E>>(width)
                .map_err(|_| MemoryError::InvalidLayout)?
                .size(),
        )
        .checked_mul(batch_slots)?;
        SlotPool::<PendingEntries<A, E>>::storage_bytes(1)?
            .checked_add(Bytes::new(entries.size()))?
            .checked_add(SlotPool::<PreparedWork<Q, A, E>>::storage_bytes(
                capacity.invocations,
            )?)?
            .checked_add(scratch)?
            .checked_add(SlotPool::<PendingEntries<A, E>>::storage_bytes(
                batch_slots,
            )?)?
            .checked_add(batch_data)?
            .checked_add(PendingRecords::<A, E>::storage_bytes(
                capacity.record_slots()?,
            )?)?
            .checked_add(prepared_notification::Event::storage_bytes(
                capacity.invocations,
            )?)?
            .checked_add(SlotPool::<()>::storage_bytes(batch_slots)?)?
            .checked_add(PreparedUnitForks::<RequestResolverError<E>>::storage_bytes(
                batch_slots,
            )?)
    }

    /// Payload bytes for prepared membership and owned per-request input/output storage.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the index, request/outcome
    /// cells, completion backing, or prepared batch-task demand cannot be represented.
    pub fn storage_bytes_with_batches<
        R: HasTaskSpawner + HasRequestScope + Send + Sync + 'static,
    >(
        capacity: PreparedResolverCapacity,
    ) -> Result<Bytes, MemoryError> {
        let batches = capacity.batch_slots()?;
        let payload = std::alloc::Layout::array::<Position<Q, A, E>>(capacity.requests_per_batch)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let outcomes = std::alloc::Layout::array::<SharedResult<A, E>>(capacity.requests_per_batch)
            .map_err(|_| MemoryError::InvalidLayout)?;
        Self::storage_bytes(capacity)?
            .checked_add(SlotPool::<ValueTable<Q, A, E>>::storage_bytes(batches)?)?
            .checked_add(Bytes::new(payload.size()).checked_mul(batches)?)?
            .checked_add(ResultPool::<A, E>::storage_bytes(capacity.invocations)?)?
            .checked_add(Bytes::new(outcomes.size()).checked_mul(capacity.invocations)?)?
            .checked_add(CompletionPools::<A, E>::storage_bytes(
                capacity.retained_values,
                capacity.cleanup_copies,
                capacity.cleanup_retained,
            )?)?
            .checked_add(PreparedInvocation::<Q, A, E>::storage_bytes(batches)?)?
            .checked_add(
                PreparedUnitForks::<RequestResolverError<E>>::task_storage_bytes(
                    batches,
                    capacity.child_cancellation_listeners,
                    PreparedBatchTask::<Q, A, E, R>::layout(),
                )?,
            )
    }

    /// Provision the fixed index and independent invocation admissions.
    ///
    /// # Errors
    /// Returns a layout, regional allocation, or preparation error if the
    /// index, invocation scratch, pending records, notifications, or fork controls
    /// cannot be provisioned for the selected capacity.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedResolverCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(capacity)?;
        let entries = memory.slots(region, 1, |_| {
            FixedVector::prepare(memory.allocator(region)?, capacity.pending)
        })?;
        let invocations = memory.slots(region, capacity.invocations, |_| {
            let width = capacity.requests_per_batch;
            Ok(PreparedWork {
                selected: FixedVector::prepare(memory.allocator(region)?, width)?,
                groups: FixedVector::prepare(memory.allocator(region)?, width)?,
                discard: FixedVector::prepare(memory.allocator(region)?, width)?,
                launches: FixedVector::prepare(memory.allocator(region)?, width)?,
                observations: FixedVector::prepare(memory.allocator(region)?, width)?,
                values: None,
            })
        })?;
        let batches = memory.slots(region, capacity.batch_slots()?, |_| {
            FixedVector::prepare(memory.allocator(region)?, capacity.requests_per_batch)
        })?;
        let pending_records = memory.slots(region, capacity.record_slots()?, |_| {
            Ok(MaybeUninit::uninit())
        })?;
        let changes = prepared_notification::Event::prepare(memory, region, capacity.invocations)?;
        let fork_permits = memory.slots(region, capacity.batch_slots()?, |_| Ok(()))?;
        let prepared_forks = PreparedUnitForks::prepare(memory, region, capacity.batch_slots()?)?;
        Ok(Self {
            capacity,
            entries,
            invocations,
            batches,
            values: None,
            results: None,
            completion: None,
            pending_records,
            changes,
            fork_permits,
            prepared_forks,
            batch_evaluation: None,
        })
    }

    /// Provision the existing index and fixed per-batch request/outcome ownership.
    ///
    /// # Errors
    /// Returns a layout, regional allocation, or preparation error if the
    /// index, owned request/outcome cells, completion backing, evaluation frames,
    /// or prepared batch tasks cannot be provisioned.
    pub fn prepare_with_batches<R: HasTaskSpawner + HasRequestScope + Send + Sync + 'static>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedResolverCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes_with_batches::<R>(capacity)?;
        let mut index = Self::prepare(memory, region, capacity)?;
        index.values = Some(memory.slots(region, capacity.batch_slots()?, |_| {
            Ok(Mutex::new(FixedVector::prepare(
                memory.allocator(region)?,
                capacity.requests_per_batch,
            )?))
        })?);
        index.results = Some(memory.slots(region, capacity.invocations, |_| {
            FixedVector::prepare(memory.allocator(region)?, capacity.requests_per_batch)
        })?);
        index.completion = Some(CompletionPools::prepare(
            memory,
            region,
            capacity.retained_values,
            capacity.cleanup_copies,
            capacity.cleanup_retained,
        )?);
        index.batch_evaluation = Some(PreparedInvocation::<Q, A, E>::prepare(
            memory,
            region,
            capacity.batch_slots()?,
        )?);
        index.prepared_forks.prepare_tasks(
            memory,
            region,
            capacity.batch_slots()?,
            capacity.child_cancellation_listeners,
            PreparedBatchTask::<Q, A, E, R>::layout(),
        )?;
        Ok(index)
    }

    /// Share the same physical storage without opening an independent budget.
    ///
    /// # Errors
    /// Returns an owner-retention error if any of the shared index, invocation,
    /// batch, completion, notification, fork, or evaluation controls cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            capacity: self.capacity,
            entries: self.entries.try_clone()?,
            invocations: self.invocations.try_clone()?,
            batches: self.batches.try_clone()?,
            values: self.values.as_ref().map(SlotPool::try_clone).transpose()?,
            results: self.results.as_ref().map(SlotPool::try_clone).transpose()?,
            completion: self
                .completion
                .as_ref()
                .map(CompletionPools::try_clone)
                .transpose()?,
            pending_records: self.pending_records.try_clone()?,
            changes: self.changes.try_clone()?,
            fork_permits: self.fork_permits.try_clone()?,
            prepared_forks: self.prepared_forks.try_clone()?,
            batch_evaluation: self
                .batch_evaluation
                .as_ref()
                .map(FramePool::try_clone)
                .transpose()?,
        })
    }

    /// Report whether prepared request and outcome storage was provisioned.
    pub(super) const fn has_batch_storage(&self) -> bool {
        self.values.is_some()
    }
}

impl PreparedResolverCapacity {
    /// Size batch controls for active invocations, pending keys, and retirement.
    fn batch_slots(&self) -> Result<usize, MemoryError> {
        // A caller or fresh pending keys keep an outstanding dispatch active.
        // Physical admission also accounts for slots still being retired.
        self.pending
            .checked_add(self.invocations)
            .ok_or(MemoryError::ArithmeticOverflow)
    }

    /// Count regional records needed for active pending keys and observation positions.
    fn record_slots(&self) -> Result<usize, MemoryError> {
        self.invocations
            .checked_mul(self.requests_per_batch)
            .and_then(|observers| self.pending.checked_add(observers))
            .ok_or(MemoryError::ArithmeticOverflow)
    }
}

/// Shared entry range whose final owner clears reusable batch storage.
struct PreparedEntries<A: Send + 'static, E: Send + 'static>(
    /** Retained backing and the exact entry range selected by this owner. */
    Option<EntryRange<A, E>>,
);

impl<A: Send + 'static, E: Send + 'static> Drop for PreparedEntries<A, E> {
    /// Clear the batch vector only when its last range owner retires.
    fn drop(&mut self) {
        if let Some((_, shared)) = self.0.take()
            && let Some(mut entries) = shared.into_last()
        {
            entries.clear();
        }
    }
}

impl<A: Send + 'static, E: Send + 'static> PreparedEntries<A, E> {
    /// Validate a subrange and retain the same shared entry backing.
    fn range(&self, range: std::ops::Range<usize>) -> Result<Self, MemoryError> {
        let (_, shared) = self.0.as_ref().ok_or(MemoryError::MissingRuntimeStorage)?;
        shared
            .as_slice()
            .get(range.clone())
            .ok_or(MemoryError::InvalidRange)?;
        Ok(Self(Some((range, shared.try_clone()?))))
    }

    /// Borrow admitted entries in range order, or return empty for an absent owner.
    fn entries(&self) -> &[PendingRef<A, E>] {
        self.0
            .as_ref()
            .and_then(|(range, shared)| shared.as_slice().get(range.clone()))
            .unwrap_or_default()
    }
}

/// Entry owners used to dispatch a batch or to publish its outcomes.
enum BatchEntries<A: Send + 'static, E: Send + 'static> {
    /// Ordinary entries retained in a vector.
    Ordinary(/** Owning vector of entries in batch order. */ Vec<PendingRef<A, E>>),
    /// Prepared entries borrowing a range from retained regional backing.
    Prepared(/** Range owner keeping its pending records live. */ PreparedEntries<A, E>),
}

impl<A: Send + 'static, E: Send + 'static> BatchEntries<A, E> {
    /// Borrow the ordered entry set regardless of storage policy.
    fn entries(&self) -> &[PendingRef<A, E>] {
        match self {
            Self::Ordinary(entries) => entries,
            Self::Prepared(entries) => entries.entries(),
        }
    }
}

/// Admitted launch packet staged before registering a prepared group's new keys.
struct PreparedLaunch<Q: Send + 'static, A: Send + 'static, E: Send + 'static> {
    /// Number of adjacent staged inputs belonging to this launch.
    width: usize,
    /// Entries retained by the parent to publish admission or refusal.
    parent: PreparedEntries<A, E>,
    /// Entry owners transferred to the child evaluation.
    child: PreparedEntries<A, E>,
    /// Optional prepared value table and evaluator, distinct from the compatibility path.
    values: Option<PreparedInvocation<Q, A, E>>,
    /// Notification used to observe prepared settlement.
    settlement: prepared_notification::Event,
    /// Physical capacity tokens held until dispatch and settlement retire.
    permits: ForkPermit,
    /// Admitted fork used to start the batch without allocating a new task.
    fork: PreparedUnitFork<RequestResolverError<E>>,
}

#[allow(clippy::large_enum_variant)] // The prepared invocation carries its admitted frame handles inline.
/// Input ownership transferred into an ordinary or prepared batch callback.
enum BatchPayload<Q: Send + 'static, A: Send + 'static, E: Send + 'static> {
    /// Compatibility input carried in an owned vector.
    Ordinary(/** Request inputs in the order the callback receives them. */ Vec<Q>),
    /// Prepared writer and evaluator reservation.
    Prepared(
        /** Admitted invocation that takes ownership of the prepared batch input. */
        PreparedInvocation<Q, A, E>,
    ),
}

#[allow(clippy::large_enum_variant)] // Keep the preheld group controls inline through dispatcher transfer.
/// Parent-side owners used to register the child or withdraw refused entries.
enum BatchParent<A: Send + 'static, E: Send + 'static> {
    /// Parent entries held in ordinary vector backing.
    Ordinary(/** Entry owners needed to publish ordinary child admission. */ Vec<PendingRef<A, E>>),
    /// Parent state that retains prepared dispatch backings.
    Prepared {
        /// Range of entries the parent must complete or withdraw.
        entries: PreparedEntries<A, E>,
        /// Prepared notification for child settlement.
        settlement: prepared_notification::Event,
        /// Preheld dispatch and settlement permits.
        permits: ForkPermit,
        /// Fork reservation not yet transferred into execution.
        fork: PreparedUnitFork<RequestResolverError<E>>,
    },
}

/// One batch ready to be dispatched with both parent and child ownership.
struct Batch<Q: Send + 'static, A: Send + 'static, E: Send + 'static> {
    /// Group identity shared by every input in the batch.
    group: RequestGroup,
    /// Ordered owned request payloads.
    payloads: BatchPayload<Q, A, E>,
    /// Parent admission and settlement state.
    parent: BatchParent<A, E>,
    /// Child's ordered entry owners for final outcome publication.
    child: BatchEntries<A, E>,
}

/// Exclusive staging workspace returned to the resolver after invocation retirement.
struct PreparedWork<Q: Send + 'static, A: Send + 'static, E: Send + 'static> {
    /// Pending result aliases in caller input order.
    selected: PendingEntries<A, E>,
    /// Per-group inputs, entry owners and staged publications.
    groups: FixedVector<'static, GroupItem<Q, A, E>>,
    /// Duplicate payloads deferred until they can be dropped outside the index gate.
    discard: FixedVector<'static, Q>,
    /// Complete prepared launch packets staged before pending-key publication.
    launches: FixedVector<'static, PreparedLaunch<Q, A, E>>,
    /// Optional value table assembled while preparing a launch.
    values: Option<BatchValues<Q, A, E>>,
    /// Diagnostic storage retained for each prepared observation.
    observations: FixedVector<'static, Diagnostics<E>>,
}

/// Admit a completion for every position before moving requests into a prepared table.
fn prepare_batch_values<Q: Send + 'static, A: Send + 'static, E: Send + 'static>(
    work: &mut PreparedWork<Q, A, E>,
    storage: &PreparedResolverIndex<Q, A, E>,
    width: usize,
) -> Result<(), MemoryError> {
    let pool = storage
        .values
        .as_ref()
        .ok_or(MemoryError::MissingRuntimeStorage)?;
    let completion = storage
        .completion
        .as_ref()
        .ok_or(MemoryError::MissingRuntimeStorage)?;
    let mut values = std::mem::DropGuard::new(
        pool.checkout()?,
        |mut values: SlotLease<'static, ValueTable<Q, A, E>>| {
            values
                .get_mut()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .clear();
        },
    );
    let positions = values
        .get_mut()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    for _ in 0..width {
        positions.push_reserved(Position::new(completion.reserve()?));
    }
    for (position, (_, _, payload, _, _)) in positions
        .as_mut_slice()
        .iter_mut()
        .zip(work.groups.as_mut_slice().iter_mut().rev())
    {
        position.request = payload.take();
    }
    work.values = Some(BatchValues::new(
        std::mem::DropGuard::dismiss(values).share(),
    ));
    Ok(())
}

/// Checked-out invocation workspace paired with an admitted observer.
struct Invocation<Q: Send + 'static, A: Send + 'static, E: Send + 'static>(
    /// Exclusive slot used for per-invocation staging.
    SlotLease<'static, PreparedWork<Q, A, E>>,
    /// Prepared notification registration retained for pending changes or settlement.
    prepared_notification::Registration,
);

impl<Q: Send + 'static, A: Send + 'static, E: Send + 'static> Drop for Invocation<Q, A, E> {
    /// Clear all per-invocation staging before returning its regional workspace.
    fn drop(&mut self) {
        let work = &mut *self.0;
        let _values = work.values.take();
        let _selected = std::mem::DropGuard::new(&mut work.selected, FixedVector::clear);
        let _groups = std::mem::DropGuard::new(&mut work.groups, FixedVector::clear);
        let _discard = std::mem::DropGuard::new(&mut work.discard, FixedVector::clear);
        let _observations = std::mem::DropGuard::new(&mut work.observations, FixedVector::clear);
        work.launches.clear();
    }
}

/// Policy-specific staging for selecting entries and admitting batch work.
enum Work<Q: Send + 'static, A: Send + 'static, E: Send + 'static> {
    /// Ordinary staging held in owned collections.
    Ordinary {
        /// Selected pending aliases in input order.
        selected: Vec<PendingRef<A, E>>,
        /// Groups reserved and filled during staging.
        groups: GroupedRequests<Q, A, E>,
        /// New keys staged privately until their batches are fully admitted.
        registrations: HashMap<RequestKey, PendingRef<A, E>>,
        /// Duplicate request inputs retired after leaving the registry gate.
        discard: Vec<Q>,
    },
    /// Prepared workspace and observer retained together.
    Prepared(/** Checked-out work area and notification registration. */ Invocation<Q, A, E>),
}

impl<Q: Send + 'static, A: Send + 'static, E: Send + 'static> Work<Q, A, E> {
    /// Borrow this invocation's prepared observer when one was admitted.
    const fn observer(&self) -> Option<&prepared_notification::Registration> {
        match self {
            Self::Ordinary { .. } => None,
            Self::Prepared(work) => Some(&work.1),
        }
    }

    /// Reserve diagnostic storage for every prepared result observation.
    fn reserve_observations(
        &mut self,
        count: usize,
        completion: &CompletionPools<A, E>,
    ) -> Result<(), MemoryError> {
        let Self::Prepared(work) = self else {
            return Err(MemoryError::MissingRuntimeStorage);
        };
        for _ in 0..count {
            work.0
                .observations
                .push_reserved(completion.reserve_diagnostics()?);
        }
        Ok(())
    }

    /// Transfer one reserved diagnostic destination to the observing request.
    fn next_observation(&mut self) -> Option<Diagnostics<E>> {
        match self {
            Self::Ordinary { .. } => None,
            Self::Prepared(work) => work.0.observations.pop(),
        }
    }

    /// Retain a selected entry for ordered result publication.
    fn select(&mut self, entry: PendingRef<A, E>) {
        match self {
            Self::Ordinary { selected, .. } => selected.push(entry),
            Self::Prepared(work) => work.0.selected.push_reserved(entry),
        }
    }

    /// Stage one fresh load and retain its parent and child entry owners.
    fn load(
        &mut self,
        position: usize,
        group: RequestGroup,
        payload: Q,
        entry: PendingRef<A, E>,
        registration: Option<(RequestKey, PendingRef<A, E>)>,
    ) -> Result<(), MemoryError> {
        match self {
            Self::Ordinary {
                groups,
                registrations,
                ..
            } => {
                let position = groups
                    .binary_search_by(|batch| group.cmp(&batch.group))
                    .map_err(|_| MemoryError::UnsupportedRunContract)?;
                let batch = groups
                    .get_mut(position)
                    .ok_or(MemoryError::UnsupportedRunContract)?;
                if batch.payloads.len() >= batch.width {
                    return Err(MemoryError::NoSlot);
                }
                let registration = registration.ok_or(MemoryError::UnsupportedRunContract)?;
                let parent = entry.try_clone()?;
                batch.payloads.push(payload);
                batch.children.push(entry);
                batch.parent.push(parent);
                let (key, registration) = registration;
                registrations.insert(key, registration);
            }
            Self::Prepared(work) => {
                work.0
                    .groups
                    .push_reserved((group, position, Some(payload), entry, None));
            }
        }
        Ok(())
    }

    /// Publish already-admitted ordinary registrations under the pending-index gate.
    fn publish_ordinary(&mut self, pending: &mut PendingIndex<A, E>) -> Result<(), MemoryError> {
        let Self::Ordinary { registrations, .. } = self else {
            return Ok(());
        };
        let PendingIndex::Ordinary(pending) = pending else {
            return Err(MemoryError::UnsupportedRunContract);
        };
        // All group lookups, aliases and storage are admitted before the first insert.
        for (key, entry) in registrations.drain() {
            pending.insert(key, entry);
        }
        Ok(())
    }

    /// Retain a duplicate input for retirement outside the registry gate.
    fn discard(&mut self, payload: Q) {
        match self {
            Self::Ordinary { discard, .. } => discard.push(payload),
            Self::Prepared(work) => work.0.discard.push_reserved(payload),
        }
    }

    /// Find a staged pending entry before the registry can observe it.
    fn staged(&self, key: &RequestKey) -> Option<&PendingRef<A, E>> {
        match self {
            Self::Ordinary { registrations, .. } => registrations.get(key),
            Self::Prepared(work) => work
                .0
                .groups
                .as_slice()
                .iter()
                .find_map(|(_, _, _, entry, _)| (entry.key == *key).then_some(entry)),
        }
    }

    /// Admit prepared launch ownership before publishing any staged registrations.
    fn prepare_groups<R: HasTaskSpawner + HasRequestScope + Send + Sync + 'static>(
        &mut self,
        storage: &PreparedResolverIndex<Q, A, E>,
        pending: &mut PendingIndex<A, E>,
        prepare_values: bool,
    ) -> Result<(), MemoryError> {
        let Self::Prepared(work) = self else {
            return Err(MemoryError::MissingRuntimeStorage);
        };
        if work.0.groups.is_empty() {
            return Ok(());
        }
        // Reversed for pop(). Original input position breaks same-group ties.
        work.0
            .groups
            .as_mut_slice()
            .sort_unstable_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.cmp(&a.1)));
        let mut entries = storage.batches.checkout()?;
        for (_, _, _, entry, publication) in work.0.groups.as_mut_slice().iter_mut().rev() {
            let batch_owner = entry.try_clone()?;
            let publishing_owner = entry.try_clone()?;
            entries.push_reserved(batch_owner);
            *publication = Some(publishing_owner);
        }
        let width = entries.len();
        let shared = PreparedEntries(Some((0..width, entries.share())));
        if prepare_values {
            prepare_batch_values(&mut work.0, storage, width)?;
        }
        let mut start = 0;
        for batch in shared.entries().chunk_by(|a, b| a.group == b.group) {
            let width = batch.len();
            let end = start + width;
            let parent = shared.range(start..end)?;
            let child = shared.range(start..end)?;
            let values = work
                .0
                .values
                .as_ref()
                .map(|values| {
                    let completion = storage
                        .completion
                        .as_ref()
                        .ok_or(MemoryError::MissingRuntimeStorage)?;
                    let pool = storage
                        .batch_evaluation
                        .as_ref()
                        .ok_or(MemoryError::MissingRuntimeStorage)?;
                    let values = values.view(start..end, completion.reserve_diagnostics()?)?;
                    PreparedInvocation::reserve(pool, values)
                })
                .transpose()?;
            let finalizer = storage.fork_permits.checkout()?.share();
            let task = finalizer.try_clone()?;
            let task_layout = values
                .as_ref()
                .map(|_| PreparedBatchTask::<Q, A, E, R>::layout());
            work.0.launches.push_reserved(PreparedLaunch {
                width,
                parent,
                child,
                values,
                settlement: storage.changes.try_clone()?,
                permits: (finalizer, task),
                fork: storage.prepared_forks.reserve(task_layout)?,
            });
            start = end;
        }
        work.0.launches.as_mut_slice().reverse();

        // All regions and shared controls have been admitted. Publication
        // below cannot refuse the invocation partway through insertion.
        if work.0.groups.as_slice().iter().any(|item| item.4.is_none()) {
            return Err(MemoryError::MissingRuntimeStorage);
        }
        for (_, _, _, _, publication) in work.0.groups.as_mut_slice().iter_mut().rev() {
            // Every owner was checked before payload transfer or publication.
            if let Some(entry) = publication.take() {
                pending.insert_reserved(entry.key.clone(), entry);
            }
        }
        Ok(())
    }

    /// Transfer the next complete batch, checking compatibility vector capacity first.
    fn next_group(&mut self) -> Result<Option<Batch<Q, A, E>>, MemoryError> {
        let mut ordinary_payloads = Vec::new();
        if let Self::Prepared(work) = self
            && let Some(launch) = work.0.launches.as_slice().last()
            && launch.values.is_none()
        {
            ordinary_payloads
                .try_reserve_exact(launch.width)
                .map_err(|_| MemoryError::CollectionReservationFailed)?;
        }
        Ok((|| match self {
            Self::Ordinary { groups, .. } => {
                let OrdinaryGroup {
                    group,
                    payloads,
                    children,
                    parent,
                    ..
                } = groups.pop()?;
                Some(Batch {
                    group,
                    payloads: BatchPayload::Ordinary(payloads),
                    parent: BatchParent::Ordinary(parent),
                    child: BatchEntries::Ordinary(children),
                })
            }
            Self::Prepared(work) => {
                let launch = work.0.launches.pop()?;
                let (group, _, payload, _, _) = work.0.groups.pop()?;
                let payloads = if let Some(batch) = launch.values {
                    for _ in 1..launch.width {
                        work.0.groups.pop()?;
                    }
                    BatchPayload::Prepared(batch)
                } else {
                    // The compatibility callback takes an owned Vec.
                    let mut payloads = ordinary_payloads;
                    payloads.push(payload?);
                    for _ in 1..launch.width {
                        let (_, _, payload, _, _) = work.0.groups.pop()?;
                        payloads.push(payload?);
                    }
                    BatchPayload::Ordinary(payloads)
                };
                Some(Batch {
                    group,
                    payloads,
                    parent: BatchParent::Prepared {
                        entries: launch.parent,
                        settlement: launch.settlement,
                        permits: launch.permits,
                        fork: launch.fork,
                    },
                    child: BatchEntries::Prepared(launch.child),
                })
            }
        })())
    }

    /// Retire duplicate payloads after leaving the registry gate.
    fn drop_duplicates(&mut self) {
        match self {
            Self::Ordinary { discard, .. } => discard.clear(),
            Self::Prepared(work) => work.0.discard.clear(),
        }
    }

    /// Arrange selected aliases so popping them preserves original input order.
    fn order_results(&mut self) -> usize {
        match self {
            Self::Ordinary { selected, .. } => {
                selected.reverse();
                selected.len()
            }
            Self::Prepared(work) => {
                work.0.selected.as_mut_slice().reverse();
                work.0.selected.len()
            }
        }
    }

    /// Transfer the next selected alias to its observer.
    fn next_selected(&mut self) -> Option<PendingRef<A, E>> {
        match self {
            Self::Ordinary { selected, .. } => selected.pop(),
            Self::Prepared(work) => work.0.selected.pop(),
        }
    }
}

/// Exclusive owner that clears the prepared registry vector at retirement.
struct PreparedPendingEntries<A: Send + 'static, E: Send + 'static>(
    /// Regional pending-index vector kept checked out while this registry lives.
    SlotLease<'static, PendingEntries<A, E>>,
);
impl<A: Send + 'static, E: Send + 'static> Drop for PreparedPendingEntries<A, E> {
    /// Clear pending owners before returning the indexed backing.
    fn drop(&mut self) {
        self.0.clear();
    }
}

/// Pending registry backing selected by the resolver's storage policy.
enum PendingIndex<A: Send + 'static, E: Send + 'static> {
    /// Ordinary dynamic lookup by request key.
    Ordinary(
        /** Ordinary map retaining each registered entry. */ HashMap<RequestKey, PendingRef<A, E>>,
    ),
    /// Fixed prepared pending-entry vector.
    Prepared(
        /** Exclusive backing for the prepared pending registry. */ PreparedPendingEntries<A, E>,
    ),
}
impl<A: Send + 'static, E: Send + 'static> Default for PendingIndex<A, E> {
    /// Initialize an empty ordinary pending registry.
    fn default() -> Self {
        Self::Ordinary(HashMap::new())
    }
}
impl<A: Send + 'static, E: Send + 'static> PendingIndex<A, E> {
    /// Borrow the pending owner for this exact request key.
    fn get(&self, key: &RequestKey) -> Option<&PendingRef<A, E>> {
        match self {
            Self::Ordinary(entries) => entries.get(key),
            Self::Prepared(entries) => entries.0.as_slice().iter().find(|entry| entry.key == *key),
        }
    }

    /// Withdraw the entry matching both key and owner identity in one lookup.
    fn remove_if_same(&mut self, entry: &PendingRef<A, E>) -> Option<PendingRef<A, E>> {
        match self {
            Self::Ordinary(entries) => {
                if let std::collections::hash_map::Entry::Occupied(occupied) =
                    entries.entry(entry.key.clone())
                    && occupied.get().same(entry)
                {
                    return Some(occupied.remove());
                }
                None
            }
            Self::Prepared(entries) => {
                let position = entries
                    .0
                    .as_slice()
                    .iter()
                    .position(|current| current.same(entry))?;
                entries.0.swap_remove(position)
            }
        }
    }

    /// Publish an entry after the caller has secured backing for it.
    fn insert_reserved(&mut self, key: RequestKey, entry: PendingRef<A, E>) {
        match self {
            Self::Ordinary(entries) => {
                entries.insert(key, entry);
            }
            Self::Prepared(entries) => entries.0.push_reserved(entry),
        }
    }
}

/// Typed registry used by request resolver internal mod.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct Registry<A: Send + 'static, E: Send + 'static> {
    /// Whether the request scope has stopped accepting invocations.
    closed: bool,
    /// Pending-entry index guarded with the closed flag.
    pending: PendingIndex<A, E>,
}

/// Invocation whose output, work, and cancellation observer have been admitted.
struct AdmittedInvocation<Q: Send + 'static, A: Send + 'static, E: Send + 'static, Out, Wait> {
    /// Owned staging and observer state.
    work: Work<Q, A, E>,
    /// Admitted result collector for this caller.
    results: Out,
    /// Optional prepared cancellation registration retained while observing entries.
    prepared_cancellation: Option<Wait>,
}

/// Admission result retaining the registry guard on the continuation path.
type RegistryAdmission<'a, Q, A, E, Out, Wait> = std::ops::ControlFlow<
    Exit<Out, RequestResolverError<E>>,
    (
        MutexGuard<'a, Registry<A, E>>,
        AdmittedInvocation<Q, A, E, Out, Wait>,
    ),
>;
/// Staging result that carries the admitted invocation into its commit phase.
type StagedInvocation<Q, A, E, Out, Wait> = std::ops::ControlFlow<
    Exit<Out, RequestResolverError<E>>,
    AdmittedInvocation<Q, A, E, Out, Wait>,
>;

/// Prepare ordinary staging collections before publishing any new keys.
fn prepare_ordinary_work<Q: Send + 'static, A: Send + 'static, E: Send + 'static>(
    registry: &mut Registry<A, E>,
    requests: &[Request<Q, A, E>],
) -> Result<Work<Q, A, E>, RequestResolverError<E>> {
    let (discard_count, groups) = validate_ordinary(&registry.pending, requests)?;
    let mut selected = Vec::new();
    selected
        .try_reserve_exact(requests.len())
        .map_err(|_| RequestResolverError::Memory(MemoryError::CollectionReservationFailed))?;
    let mut discard = Vec::new();
    discard
        .try_reserve_exact(discard_count)
        .map_err(|_| RequestResolverError::Memory(MemoryError::CollectionReservationFailed))?;
    let fresh = requests
        .len()
        .checked_sub(discard_count)
        .ok_or(RequestResolverError::Memory(
            MemoryError::ArithmeticOverflow,
        ))?;
    let mut registrations = HashMap::new();
    registrations
        .try_reserve(fresh)
        .map_err(|_| RequestResolverError::Memory(MemoryError::CollectionReservationFailed))?;
    if let PendingIndex::Ordinary(pending) = &mut registry.pending {
        pending
            .try_reserve(fresh)
            .map_err(|_| RequestResolverError::Memory(MemoryError::CollectionReservationFailed))?;
    }
    Ok(Work::Ordinary {
        selected,
        groups,
        registrations,
        discard,
    })
}

/// Validate ordinary input and determine group capacities before loading.
fn validate_ordinary<Q: Send + 'static, A: Send + 'static, E: Send + 'static>(
    pending: &PendingIndex<A, E>,
    requests: &[Request<Q, A, E>],
) -> Result<OrdinaryValidation<Q, A, E>, RequestResolverError<E>> {
    let mut seen = HashMap::new();
    let mut duplicates = 0;
    for request in requests {
        if !seen.contains_key(request.key()) {
            seen.try_reserve(1).map_err(|_| {
                RequestResolverError::Memory(MemoryError::CollectionReservationFailed)
            })?;
        }
        let previous = seen.insert(request.key(), request.group());
        let active = pending.get(request.key());
        if previous.is_some_and(|group| group != request.group())
            || active.is_some_and(|entry| entry.group != *request.group())
        {
            return Err(RequestResolverError::ConflictingGroup(
                request.key().clone(),
            ));
        }
        duplicates += usize::from(previous.is_some() || active.is_some());
    }
    let fresh = requests
        .len()
        .checked_sub(duplicates)
        .ok_or(RequestResolverError::Memory(
            MemoryError::ArithmeticOverflow,
        ))?;
    let groups =
        reserve_ordinary_groups(seen, pending, fresh).map_err(RequestResolverError::Memory)?;
    Ok((duplicates, groups))
}

/// Reserve storage for all validated ordinary batch groups.
fn reserve_ordinary_groups<Q: Send + 'static, A: Send + 'static, E: Send + 'static>(
    seen: HashMap<&RequestKey, &RequestGroup>,
    pending: &PendingIndex<A, E>,
    fresh: usize,
) -> Result<GroupedRequests<Q, A, E>, MemoryError> {
    let mut groups = Vec::new();
    groups
        .try_reserve_exact(fresh)
        .map_err(|_| MemoryError::CollectionReservationFailed)?;
    for (key, group) in seen {
        if pending.get(key).is_none() {
            groups.push(OrdinaryGroup {
                group: group.clone(),
                width: 1,
                payloads: Vec::new(),
                children: Vec::new(),
                parent: Vec::new(),
            });
        }
    }
    groups.sort_unstable_by(|left, right| right.group.cmp(&left.group));
    let mut overflow = false;
    groups.dedup_by(|current, previous| {
        if current.group != previous.group {
            return false;
        }
        match previous.width.checked_add(current.width) {
            Some(width) => previous.width = width,
            None => overflow = true,
        }
        true
    });
    if overflow {
        return Err(MemoryError::ArithmeticOverflow);
    }
    for batch in &mut groups {
        batch
            .payloads
            .try_reserve_exact(batch.width)
            .map_err(|_| MemoryError::CollectionReservationFailed)?;
        batch
            .children
            .try_reserve_exact(batch.width)
            .map_err(|_| MemoryError::CollectionReservationFailed)?;
        batch
            .parent
            .try_reserve_exact(batch.width)
            .map_err(|_| MemoryError::CollectionReservationFailed)?;
    }
    Ok(groups)
}

/// Admit workspace, result retention, and cancellation storage for one invocation.
fn prepare_invocation<Q: Send + 'static, A: Send + 'static, E: Send + 'static>(
    pending: &PendingIndex<A, E>,
    requests: &[Request<Q, A, E>],
    index: &PreparedResolverIndex<Q, A, E>,
) -> Result<Invocation<Q, A, E>, RequestResolverError<E>> {
    let capacity = index.capacity;
    if requests.len() > capacity.requests_per_batch {
        return Err(RequestResolverError::Memory(
            MemoryError::CapacityExceeded {
                resource: 0,
                requested: requests.len(),
                available: capacity.requests_per_batch,
                control: true,
            },
        ));
    }
    let mut fresh = 0;
    for (position, request) in requests.iter().enumerate() {
        for (requested, capacity) in [
            (request.key().as_bytes().len(), capacity.key_bytes),
            (request.group().as_bytes().len(), capacity.group_bytes),
        ] {
            if requested > capacity {
                return Err(RequestResolverError::Memory(MemoryError::ValueTooLarge {
                    requested: Bytes::new(requested),
                    capacity: Bytes::new(capacity),
                }));
            }
        }
        let earlier = requests
            .iter()
            .take(position)
            .find(|prior| prior.key() == request.key());
        let active = pending.get(request.key());
        if earlier.is_some_and(|prior| prior.group() != request.group())
            || active.is_some_and(|entry| entry.group != *request.group())
        {
            return Err(RequestResolverError::ConflictingGroup(
                request.key().clone(),
            ));
        }
        fresh += usize::from(earlier.is_none() && active.is_none());
    }
    let PendingIndex::Prepared(entries) = pending else {
        return Err(RequestResolverError::Memory(
            MemoryError::MissingRuntimeStorage,
        ));
    };
    let available = entries.0.capacity() - entries.0.len();
    if fresh > available {
        return Err(RequestResolverError::Memory(
            MemoryError::CapacityExceeded {
                resource: 0,
                requested: fresh,
                available,
                control: true,
            },
        ));
    }
    let work = index
        .invocations
        .checkout()
        .map_err(RequestResolverError::Memory)?;
    let registered = index
        .changes
        .listen()
        .map_err(RequestResolverError::Memory)?;
    Ok(Invocation(work, registered))
}

/// Typed pending state used by request resolver internal mod.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct PendingState<A: Send + 'static, E: Send + 'static> {
    /// Canonical terminal outcome once published for this request.
    outcome: Option<SharedResult<A, E>>,
    /// Retained batch fiber when a caller must wait for settlement.
    fiber: Option<Fiber<(), RequestResolverError<E>>>,
    /// Whether the parent has finished recording launch admission.
    admission_done: bool,
}

/// Pending-record owner independent of its registry membership.
enum PendingRef<A: Send + 'static, E: Send + 'static> {
    /// Ordinary shared pending record.
    Ordinary(/** Shared owner allocated for the ordinary pending record. */ Arc<Pending<A, E>>),
    /// Initialized record retained by a checked-out prepared slot.
    Prepared(
        /** Regional owner that destroys the record before releasing its slot. */
        InitializedSharedSlot<'static, Pending<A, E>>,
    ),
}

impl<A: Send + 'static, E: Send + 'static> PendingRef<A, E> {
    /// Create an ordinary pending record with its own change signal.
    fn ordinary(key: RequestKey, group: RequestGroup) -> Self {
        Self::Ordinary(Arc::new(Pending::new(
            key,
            group,
            PendingEvent::Ordinary(Event::new()),
        )))
    }

    /// Admit and initialize a pending record using the shared prepared signal.
    fn prepare(
        records: &PendingRecords<A, E>,
        changes: &prepared_notification::Event,
        key: RequestKey,
        group: RequestGroup,
    ) -> Result<Self, MemoryError> {
        let changes = changes.try_clone()?;
        let slot = records.checkout()?;
        Ok(Self::Prepared(InitializedSharedSlot::new(
            slot,
            Pending::new(key, group, PendingEvent::Prepared(changes)),
        )))
    }

    /// Compare owner identity, including prepared slot generation.
    fn same(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Ordinary(left), Self::Ordinary(right)) => Arc::ptr_eq(left, right),
            (Self::Prepared(left), Self::Prepared(right)) => left.same_slot(right),
            _ => false,
        }
    }
}

impl<A: Send + 'static, E: Send + 'static> PendingRef<A, E> {
    /// Retain the same pending record without changing registry membership.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(entry) => Ok(Self::Ordinary(Arc::clone(entry))),
            Self::Prepared(entry) => entry.try_clone().map(Self::Prepared),
        }
    }
}

impl<A: Send + 'static, E: Send + 'static> std::ops::Deref for PendingRef<A, E> {
    /// Record retained by either ordinary or prepared ownership.
    type Target = Pending<A, E>;

    /// Borrow the pending record through its retained owner.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(entry) => entry,
            Self::Prepared(entry) => entry,
        }
    }
}

/// Notification channel selected with the pending record's storage policy.
enum PendingEvent {
    /// Ordinary notification allocated with the individual record.
    Ordinary(/** Event used to signal changes to this ordinary record. */ Event),
    /// Prepared signal shared with the indexed resolver.
    Prepared(
        /** Retained notification handle used by prepared observers. */
        prepared_notification::Event,
    ),
}

impl PendingEvent {
    /// Wake all callers observing a change or settlement.
    fn notify_all(&self) {
        match self {
            Self::Ordinary(signal) => notify_all(signal),
            Self::Prepared(signal) => signal.notify_all(),
        }
    }
}

/// Typed pending used by request resolver internal mod.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct Pending<A: Send + 'static, E: Send + 'static> {
    /// Key used for lookup and conditional removal from the index.
    key: RequestKey,
    /// Group selected when this pending request was staged.
    group: RequestGroup,
    /// Outcome and fiber admission state changed together.
    state: Mutex<PendingState<A, E>>,
    /// Signal raised after publishing observable changes.
    changed: PendingEvent,
}

impl<A: Send + 'static, E: Send + 'static> Pending<A, E> {
    ///
    /// # Parameters
    /// - `key` (`RequestKey`): Stable key used to locate or identify the selected value.
    /// - `group` (`RequestGroup`): The group supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    const fn new(key: RequestKey, group: RequestGroup, changed: PendingEvent) -> Self {
        Self {
            key,
            group,
            state: Mutex::new(PendingState {
                outcome: None,
                fiber: None,
                admission_done: false,
            }),
            changed,
        }
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `outcome` (`SharedResult<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
    ///
    /// # Returns
    /// Type: `()`.
    fn complete(&self, outcome: SharedResult<A, E>) {
        let discarded = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.outcome.is_none() {
                state.outcome = Some(outcome);
                drop(state);
                None
            } else {
                drop(state);
                Some(outcome)
            }
        };
        if let Some(discarded) = discarded {
            drop(discarded);
        } else {
            self.changed.notify_all();
        }
    }

    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `fiber` (`Fiber<(), RequestResolverError<E>>`): The fiber supplied to this operation.
    ///
    /// # Returns
    /// Type: `()`.
    fn assign_fiber(&self, fiber: Fiber<(), RequestResolverError<E>>) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.fiber = Some(fiber);
        state.admission_done = true;
        drop(state);
        self.changed.notify_all();
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `outcome` (`SharedResult<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
    ///
    /// # Returns
    /// Type: `()`.
    fn reject(&self, outcome: SharedResult<A, E>) {
        let (discarded, notify) = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let newly_admitted = !std::mem::replace(&mut state.admission_done, true);
            if state.outcome.is_none() {
                state.outcome = Some(outcome);
                drop(state);
                (None, true)
            } else {
                drop(state);
                (Some(outcome), newly_admitted)
            }
        };
        drop(discarded);
        if notify {
            self.changed.notify_all();
        }
    }

    ///
    /// # Type parameters
    /// - `R`: Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
    /// - `context` (`&Context`): Execution context carrying cancellation, scope, and trace state.
    ///
    /// # Returns
    /// Type: `(SharedResult<A, E>, bool)`.
    /// Returns the observed result and whether the pending entry is known to be completed.
    async fn observe<R: Send + Sync + 'static, C: Future<Output = ()> + Send>(
        &self,
        env: Arc<R>,
        context: &Context,
        observer: Option<&prepared_notification::Registration>,
        mut diagnostics: Option<Diagnostics<E>>,
        mut prepared_cancellation: Option<Pin<&mut C>>,
    ) -> (SharedResult<A, E>, bool) {
        let mut listener = None;
        loop {
            if let Some(observer) = observer {
                observer.reset();
            }
            if context.cancelled() {
                return (Exit::Interrupted, false);
            }
            let (outcome, fiber) = match self.observation_snapshot(&mut diagnostics) {
                Ok(snapshot) => snapshot,
                Err(error) => return (Exit::Fail(RequestResolverError::Memory(error)), false),
            };
            if let Some(outcome) = outcome {
                // A batch-level error is owned by its child until one observer
                // marks it observed. Request-level errors are data in a
                // successful batch and need no child failure observation.
                if Self::needs_fiber(&outcome)
                    && let Some(fiber) = &fiber
                {
                    let result = if let Some(observer) = observer {
                        Self::observe_prepared_failure(fiber, observer, outcome).await
                    } else {
                        Self::observe_batch_failure(fiber, env, context, outcome).await
                    };
                    return (result, true);
                }
                return (outcome, true);
            }
            if let Some(fiber) = &fiber
                && fiber.settled_status().is_some()
            {
                if observer.is_some() {
                    let result = match fiber
                        .observe_ready(|outcome| clone_with_diagnostics(outcome, &mut diagnostics))
                    {
                        Ok(Some(outcome)) => Self::settled_result(outcome),
                        Ok(None) => continue,
                        Err(defect) => Exit::Die(defect),
                    };
                    return (result, false);
                }
                let protected = match context.try_protected_context() {
                    Ok(context) => context,
                    Err(error) => return (Exit::Fail(RequestResolverError::Memory(error)), false),
                };
                let seen =
                    runtime::evaluate_context(fiber.await_exit_shared::<R>(), env, &protected)
                        .await;
                let result = match seen.into_failure() {
                    Ok(shared) => match shared
                        .with(|outcome| clone_with_diagnostics(outcome, &mut diagnostics))
                    {
                        Ok(outcome) => Self::settled_result(outcome),
                        Err(defect) => Exit::Die(defect),
                    },
                    Err(failure) => failure,
                };
                let delivery = clone_shared_result(&result, &mut diagnostics);
                self.complete(result);
                return (delivery, true);
            }
            let cancelled = match (&self.changed, observer, prepared_cancellation.as_mut()) {
                (PendingEvent::Prepared(_), Some(observer), Some(cancelled)) => {
                    let wake = poll_fn(|context| observer.poll(context));
                    matches!(select(wake, cancelled.as_mut()).await, Either::Right(_))
                }
                (PendingEvent::Ordinary(changed), _, _) => {
                    let Some(changed) = listener.take() else {
                        listener = Some(changed.listen());
                        continue;
                    };
                    let cancelled = match context.cancellation.try_cancelled() {
                        Ok(cancelled) => cancelled,
                        Err(error) => {
                            return (Exit::Fail(RequestResolverError::Memory(error)), false);
                        }
                    };
                    let cancelled = pin!(cancelled);
                    if let Some(fiber) = fiber {
                        let finished = pin!(fiber.settled());
                        let wake = pin!(select(changed, finished));
                        match select(wake, cancelled).await {
                            Either::Right(_) => true,
                            Either::Left((Either::Right((Err(error), _)), _)) => {
                                return (Exit::Fail(error), false);
                            }
                            Either::Left(_) => false,
                        }
                    } else {
                        matches!(select(changed, cancelled).await, Either::Right(_))
                    }
                }
                (PendingEvent::Prepared(_), _, _) => {
                    let error = RequestResolverError::Memory(MemoryError::MissingRuntimeStorage);
                    return (Exit::Fail(error), false);
                }
            };
            if cancelled {
                return (Exit::Interrupted, false);
            }
        }
    }

    /// Retain any ready outcome and fiber under one observation of the entry state.
    fn observation_snapshot(
        &self,
        diagnostics: &mut Option<Diagnostics<E>>,
    ) -> Result<ObservationSnapshot<A, E>, MemoryError> {
        let state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let ready = state
            .outcome
            .as_ref()
            .filter(|outcome| state.admission_done || !Self::needs_fiber(outcome));
        let fiber = state.fiber.as_ref().map(Fiber::try_clone).transpose()?;
        let outcome = ready.map(|outcome| clone_shared_result(outcome, diagnostics));
        drop(state);
        Ok((outcome, fiber))
    }

    /// Await prepared fiber settlement using the already admitted notification observer.
    async fn observe_prepared_failure(
        fiber: &Fiber<(), RequestResolverError<E>>,
        observer: &prepared_notification::Registration,
        outcome: SharedResult<A, E>,
    ) -> SharedResult<A, E> {
        loop {
            observer.reset();
            match fiber.observe_ready(|_| ()) {
                Ok(Some(())) => return outcome,
                Err(defect) => {
                    return outcome::append_cleanup(outcome, Exit::Die(defect));
                }
                Ok(None) => poll_fn(|context| observer.poll(context)).await,
            }
        }
    }

    /// Await ordinary batch settlement under a protected context and retain cleanup details.
    async fn observe_batch_failure<R: Send + Sync + 'static>(
        fiber: &Fiber<(), RequestResolverError<E>>,
        env: Arc<R>,
        context: &Context,
        outcome: SharedResult<A, E>,
    ) -> SharedResult<A, E> {
        let protected = match context.try_protected_context() {
            Ok(context) => context,
            Err(error) => {
                return outcome::append_cleanup(
                    outcome,
                    Exit::Fail(RequestResolverError::Memory(error)),
                );
            }
        };
        let seen = runtime::evaluate_context(fiber.await_exit_shared::<R>(), env, &protected).await;
        match seen.into_failure::<()>() {
            Ok(_) => outcome,
            Err(failure) => outcome::append_cleanup(outcome, failure),
        }
    }

    /// Report a missing per-request completion if the batch settled successfully.
    fn settled_result(outcome: Exit<(), RequestResolverError<E>>) -> SharedResult<A, E> {
        match outcome.into_failure() {
            Ok(()) => Exit::Fail(RequestResolverError::Uncompleted),
            Err(failure) => failure,
        }
    }

    /// Determine whether a result must wait for batch admission or cleanup before publication.
    const fn needs_fiber(outcome: &SharedResult<A, E>) -> bool {
        !matches!(
            outcome,
            Exit::Success(_) | Exit::Fail(RequestResolverError::RequestFailed(_))
        )
    }
}

/// Typed resolver state used by request resolver internal mod.
///
/// # Type parameters
/// - `Q`: Request type. Bound or type: `Send + 'static`.
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
/// - `R`: Environment type. Bound or type: `HasTaskSpawner + HasRequestScope + Send + Sync + 'static`.
pub(super) struct ResolverState<
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasTaskSpawner + HasRequestScope + Send + Sync + 'static,
> {
    /// Scope owning launched batch fibers.
    scope: Scope<RequestResolverError<E>>,
    /// Request authority used for resolver runs and nested requests.
    request_scope: RequestScope,
    /// Selected ordinary or prepared resolver callback.
    run: ResolverRunner<Q, A, E, R>,
    /// Gate protecting the closed flag and pending index.
    registry: Mutex<Registry<A, E>>,
    /// Optional prepared storage and selected refusal mapping.
    prepared: Option<Arc<PreparedConfiguration<Q, A, E>>>,
}

impl<
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasTaskSpawner + HasRequestScope + Send + Sync + 'static,
> ResolverState<Q, A, E, R>
{
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `Q`: Request type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `scope` (`Scope<RequestResolverError<E>>`): Owner that joins child work and releases resources at close.
    /// - `request_scope` (`RequestScope`): The request scope supplied to this operation.
    /// - `run`: Loader for the selected batch representation.
    /// - `capacity`: Error mapper for refused batch storage.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(super) fn new(
        scope: Scope<RequestResolverError<E>>,
        request_scope: RequestScope,
        run: ResolverRunner<Q, A, E, R>,
        prepared: Option<Arc<PreparedConfiguration<Q, A, E>>>,
    ) -> Result<Self, MemoryError> {
        if run.is_prepared()
            && !prepared
                .as_ref()
                .is_some_and(|config| config.0.has_batch_storage())
        {
            return Err(MemoryError::MissingRuntimeStorage);
        }
        let pending = match &prepared {
            Some(prepared) => {
                PendingIndex::Prepared(PreparedPendingEntries(prepared.0.entries.checkout()?))
            }
            None => PendingIndex::default(),
        };
        Ok(Self {
            scope,
            request_scope,
            run,
            registry: Mutex::new(Registry {
                closed: false,
                pending,
            }),
            prepared,
        })
    }

    /// # Type parameters
    /// - `Q`: Request type. Bound: `Send + 'static`.
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `HasTaskSpawner + HasRequestScope + Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `()`.
    pub(super) fn close(&self) {
        let pending = {
            let mut registry = self
                .registry
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            registry.closed = true;
            std::mem::take(&mut registry.pending)
        };
        match pending {
            PendingIndex::Ordinary(pending) => {
                for entry in pending.into_values() {
                    entry.reject(Exit::Fail(RequestResolverError::Closed));
                }
            }
            PendingIndex::Prepared(mut pending) => {
                while let Some(entry) = pending.0.pop() {
                    entry.reject(Exit::Fail(RequestResolverError::Closed));
                }
            }
        }
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `entry` (`&PendingRef<A, E>`): Stored record or event selected for this transition.
    ///
    /// # Returns
    /// Type: `()`.
    fn forget(&self, entry: &PendingRef<A, E>) {
        let removed = {
            let mut registry = self
                .registry
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            registry.pending.remove_if_same(entry)
        };
        drop(removed);
    }

    /// Remove every matching entry from the pending index under one registry lock.
    fn forget_batch(&self, entries: &[PendingRef<A, E>]) {
        if entries.is_empty() {
            return;
        }
        let mut registry = self
            .registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        for entry in entries {
            // `entries` retains a live strong owner for each `entry`, so
            // dropping the matching registry alias cannot run record teardown here.
            drop(registry.pending.remove_if_same(entry));
        }
    }

    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `Q`: Request type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `requests` (`Vec<Request<Q, A, E>>`): The requests supplied to this operation.
    /// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
    /// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
    ///
    /// # Returns
    /// Type: `Exit<Vec<SharedResult<A, E>>, RequestResolverError<E>>`.
    pub(super) async fn resolve<I, Out>(
        self: Arc<Self>,
        requests: I,
        env: Arc<R>,
        context: Context,
    ) -> Exit<Out, RequestResolverError<E>>
    where
        I: RequestBatchInput<Q, A, E>,
        Out: ResultCollector<A, E>,
    {
        if !self.request_scope.same(env.request_scope()) {
            return Exit::Fail(RequestResolverError::WrongEnvironment);
        }
        if context.cancelled() {
            return Exit::Interrupted;
        }
        let (registry, invocation) = match self.admit_invocation::<I, Out>(&requests, &context) {
            std::ops::ControlFlow::Continue(admitted) => admitted,
            std::ops::ControlFlow::Break(exit) => return exit,
        };
        let AdmittedInvocation {
            work,
            mut results,
            prepared_cancellation,
        } = match self.stage_requests(requests, registry, invocation) {
            std::ops::ControlFlow::Continue(invocation) => invocation,
            std::ops::ControlFlow::Break(exit) => return exit,
        };

        let mut work = std::mem::DropGuard::new(work, |work| {
            if let Work::Prepared(work) = work {
                for launch in work.0.launches.as_slice() {
                    self.withdraw(launch.parent.entries());
                }
            }
        });
        if let Err(error) = self
            .launch_invocation_groups(&mut work, &env, &context)
            .await
        {
            return Exit::Fail(error);
        }
        work.drop_duplicates();

        results.ready(work.order_results());
        let mut prepared_cancellation = pin!(prepared_cancellation);
        while let Some(entry) = work.next_selected() {
            let diagnostics = work.next_observation();
            let (result, completed) = entry
                .observe(
                    Arc::clone(&env),
                    &context,
                    work.observer(),
                    diagnostics,
                    prepared_cancellation.as_mut().as_pin_mut(),
                )
                .await;
            if completed {
                self.forget(&entry);
            }
            results.push(result);
        }
        Exit::Success(results.finish())
    }

    /// Check invocation authority and admit storage before reading or publishing request entries.
    fn admit_invocation<'a, 'b, I, Out>(
        &'a self,
        requests: &I,
        context: &'b Context,
    ) -> RegistryAdmission<'a, Q, A, E, Out, impl Future<Output = ()> + 'b>
    where
        I: RequestBatchInput<Q, A, E>,
        Out: ResultCollector<A, E>,
    {
        let mut registry = self
            .registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if registry.closed {
            return std::ops::ControlFlow::Break(Exit::Fail(RequestResolverError::Closed));
        }
        let count = requests.as_ref().len();
        let pool = self
            .prepared
            .as_ref()
            .and_then(|config| config.0.results.as_ref());
        if count == 0 {
            drop(registry);
            return std::ops::ControlFlow::Break(match Out::reserve(pool, 0) {
                Ok(result) => Exit::Success(result.finish()),
                Err(error) => Exit::Fail(self.capacity_error(error)),
            });
        }
        let mut work = if let Some(prepared) = &self.prepared {
            match prepare_invocation(&registry.pending, requests.as_ref(), &prepared.0) {
                Ok(invocation) => Work::Prepared(invocation),
                Err(error) => {
                    drop(registry);
                    return std::ops::ControlFlow::Break(Exit::Fail(
                        if let RequestResolverError::Memory(reason) = error {
                            (prepared.1)(reason)
                        } else {
                            error
                        },
                    ));
                }
            }
        } else {
            match prepare_ordinary_work(&mut registry, requests.as_ref()) {
                Ok(work) => work,
                Err(RequestResolverError::Memory(error)) => {
                    drop(registry);
                    return std::ops::ControlFlow::Break(Exit::Fail(self.capacity_error(error)));
                }
                Err(error) => return std::ops::ControlFlow::Break(Exit::Fail(error)),
            }
        };
        let results = match Out::reserve(pool, count) {
            Ok(results) => results,
            Err(error) => {
                drop(registry);
                drop(work);
                return std::ops::ControlFlow::Break(Exit::Fail(self.capacity_error(error)));
            }
        };
        let prepared_cancellation = if self.prepared.is_some() {
            match context.cancellation.try_cancelled() {
                Ok(wait) => Some(wait),
                Err(error) => {
                    drop(registry);
                    drop(work);
                    drop(results);
                    return std::ops::ControlFlow::Break(Exit::Fail(self.capacity_error(error)));
                }
            }
        } else {
            None
        };
        if self.run.is_prepared() {
            let admission = self
                .prepared
                .as_ref()
                .and_then(|config| config.0.completion.as_ref())
                .ok_or(MemoryError::MissingRuntimeStorage)
                .and_then(|completion| work.reserve_observations(count, completion));
            if let Err(error) = admission {
                drop(registry);
                drop(work);
                drop(results);
                drop(prepared_cancellation);
                return std::ops::ControlFlow::Break(Exit::Fail(self.capacity_error(error)));
            }
        }
        std::ops::ControlFlow::Continue((
            registry,
            AdmittedInvocation {
                work,
                results,
                prepared_cancellation,
            },
        ))
    }

    /// Stage existing aliases and new loads without exposing incomplete work to other callers.
    fn stage_requests<I, Out, Wait>(
        &self,
        requests: I,
        mut registry: MutexGuard<'_, Registry<A, E>>,
        invocation: AdmittedInvocation<Q, A, E, Out, Wait>,
    ) -> StagedInvocation<Q, A, E, Out, Wait>
    where
        I: RequestBatchInput<Q, A, E>,
        Out: ResultCollector<A, E>,
    {
        let AdmittedInvocation {
            mut work,
            results,
            prepared_cancellation,
        } = invocation;
        for (position, request) in requests.into_iter().enumerate() {
            let (key, group, payload) = request.into_parts();
            let entry = match registry
                .pending
                .get(&key)
                .or_else(|| work.staged(&key))
                .map(PendingRef::try_clone)
                .transpose()
            {
                Ok(Some(entry)) => {
                    work.discard(payload);
                    entry
                }
                Ok(None) => {
                    let (entry, registration) = if let Some(prepared) = &self.prepared {
                        match PendingRef::prepare(
                            &prepared.0.pending_records,
                            &prepared.0.changes,
                            key,
                            group.clone(),
                        ) {
                            Ok(entry) => (entry, None),
                            Err(error) => {
                                drop(registry);
                                drop(work);
                                drop(results);
                                drop(prepared_cancellation);
                                return std::ops::ControlFlow::Break(Exit::Fail((prepared.1)(
                                    error,
                                )));
                            }
                        }
                    } else {
                        let entry = PendingRef::ordinary(key.clone(), group.clone());
                        let registry_owner = match entry.try_clone() {
                            Ok(owner) => owner,
                            Err(error) => {
                                drop(registry);
                                drop(work);
                                drop(results);
                                drop(prepared_cancellation);
                                return std::ops::ControlFlow::Break(Exit::Fail(
                                    self.capacity_error(error),
                                ));
                            }
                        };
                        (entry, Some((key, registry_owner)))
                    };
                    let loader = match entry.try_clone() {
                        Ok(owner) => owner,
                        Err(error) => {
                            drop(registry);
                            drop(work);
                            drop(results);
                            drop(prepared_cancellation);
                            return std::ops::ControlFlow::Break(Exit::Fail(
                                self.capacity_error(error),
                            ));
                        }
                    };
                    if let Err(error) = work.load(position, group, payload, loader, registration) {
                        drop(registry);
                        drop(work);
                        drop(results);
                        drop(prepared_cancellation);
                        return std::ops::ControlFlow::Break(Exit::Fail(
                            self.capacity_error(error),
                        ));
                    }
                    entry
                }
                Err(error) => {
                    drop(registry);
                    drop(work);
                    drop(results);
                    drop(prepared_cancellation);
                    return std::ops::ControlFlow::Break(Exit::Fail(self.capacity_error(error)));
                }
            };
            work.select(entry);
        }
        if let Err(error) = self.commit_invocation(&mut work, &mut registry.pending) {
            drop(registry);
            drop(work);
            drop(results);
            drop(prepared_cancellation);
            return std::ops::ControlFlow::Break(Exit::Fail(self.capacity_error(error)));
        }
        std::ops::ControlFlow::Continue(AdmittedInvocation {
            work,
            results,
            prepared_cancellation,
        })
    }

    /// Publish a validated invocation's admitted registrations under the registry gate.
    fn commit_invocation(
        &self,
        work: &mut Work<Q, A, E>,
        pending: &mut PendingIndex<A, E>,
    ) -> Result<(), MemoryError> {
        if let Some(prepared) = &self.prepared {
            work.prepare_groups::<R>(&prepared.0, pending, self.run.is_prepared())?;
        }
        work.publish_ordinary(pending)
    }

    /// Dispatch admitted groups, then publish fiber ownership or record refusal.
    async fn launch_invocation_groups(
        self: &Arc<Self>,
        work: &mut Work<Q, A, E>,
        env: &Arc<R>,
        context: &Context,
    ) -> Result<(), RequestResolverError<E>> {
        loop {
            let batch = match work.next_group() {
                Ok(Some(batch)) => batch,
                Ok(None) => break,
                Err(error) => return Err(self.capacity_error(error)),
            };
            let Batch {
                group,
                payloads,
                parent,
                child,
            } = batch;
            let tracking = BatchTracking {
                entries: child,
                owner: Arc::downgrade(self),
            };
            let payloads = match payloads {
                BatchPayload::Ordinary(payloads) => payloads,
                BatchPayload::Prepared(invocation) => {
                    self.launch_prepared_batch(group, parent, tracking, invocation, env, context)
                        .await?;
                    continue;
                }
            };
            let ResolverRunner::Ordinary(run) = &self.run else {
                self.withdraw(tracking.entries.entries());
                return Err(self.capacity_error(MemoryError::UnsupportedRunContract));
            };
            let program = batch_effect(group, payloads, tracking, Arc::clone(run));
            match parent {
                BatchParent::Ordinary(parent) => {
                    let fork = crate::effect_scope! { fork; scope: self.scope, program: program, };
                    let spawned = match context.try_protected_context() {
                        Ok(protected) => {
                            runtime::evaluate_context(fork, Arc::clone(env), &protected).await
                        }
                        Err(error) => Exit::Fail(self.capacity_error(error)),
                    };
                    self.record_batch_admission(&parent, spawned);
                }
                BatchParent::Prepared {
                    entries: parent,
                    settlement,
                    permits,
                    fork,
                } => {
                    let pending = std::mem::DropGuard::new(parent, |entries| {
                        self.withdraw(entries.entries());
                    });
                    let Some(configuration) = self.prepared.as_ref() else {
                        return Err(self.capacity_error(MemoryError::UnsupportedRunContract));
                    };
                    self.scope.fork_recording_admission(
                        program,
                        env,
                        context,
                        crate::fiber::PreparedForkDispatch {
                            fork,
                            observers: crate::fiber::PreparedObservers {
                                event: settlement,
                                on_capacity: Arc::clone(&configuration.1),
                            },
                            permits,
                        },
                        |outcome| {
                            let entries = std::mem::DropGuard::dismiss(pending);
                            self.record_batch_admission(entries.entries(), outcome);
                        },
                    );
                }
            }
        }
        Ok(())
    }

    /// Transfer preadmitted task owners into the prepared fork and track its terminal publication.
    async fn launch_prepared_batch(
        &self,
        group: RequestGroup,
        parent: BatchParent<A, E>,
        tracking: BatchTracking<Q, A, E, R>,
        invocation: PreparedInvocation<Q, A, E>,
        env: &Arc<R>,
        context: &Context,
    ) -> Result<(), RequestResolverError<E>> {
        let (
            BatchParent::Prepared {
                entries,
                settlement,
                permits,
                fork,
            },
            ResolverRunner::Prepared(run),
            Some(configuration),
        ) = (parent, &self.run, &self.prepared)
        else {
            self.withdraw(tracking.entries.entries());
            return Err(self.capacity_error(MemoryError::UnsupportedRunContract));
        };
        let dispatch = PreparedForkDispatch {
            fork,
            observers: crate::fiber::PreparedObservers {
                event: settlement,
                on_capacity: Arc::clone(&configuration.1),
            },
            permits,
        };
        let run = Arc::clone(run);
        let capacity = Arc::clone(&configuration.1);
        let spawned =
            self.scope
                .start_prepared_fork(env, context, dispatch, move |env, context| {
                    PreparedBatchTask {
                        group,
                        invocation,
                        tracking,
                        run,
                        capacity,
                        env,
                        context,
                    }
                    .run()
                });
        self.record_batch_admission(entries.entries(), spawned);
        // Admission is recorded before yielding. A dropped caller
        // can withdraw only the still-unsubmitted groups.
        let mut yielded = false;
        poll_fn(|context| {
            if std::mem::replace(&mut yielded, true) {
                std::task::Poll::Ready(())
            } else {
                context.waker().wake_by_ref();
                std::task::Poll::Pending
            }
        })
        .await;
        Ok(())
    }

    /// Map storage refusal through the selected prepared admission policy.
    fn capacity_error(&self, error: MemoryError) -> RequestResolverError<E> {
        self.prepared
            .as_ref()
            .map_or(RequestResolverError::Memory(error), |config| {
                (config.1)(error)
            })
    }

    /// Interrupt entries whose launch was withdrawn and remove their registrations.
    fn withdraw(&self, entries: &[PendingRef<A, E>]) {
        for entry in entries {
            entry.reject(Exit::Interrupted);
        }
        self.forget_batch(entries);
    }

    /// Publish fork admission for every entry, transferring the canonical fiber to the last.
    fn record_batch_admission(
        &self,
        entries: &[PendingRef<A, E>],
        spawned: Exit<Fiber<(), RequestResolverError<E>>, RequestResolverError<E>>,
    ) {
        match spawned.into_failure::<SharedValue<A>>() {
            Ok(fiber) => {
                if let Some((last, prefix)) = entries.split_last() {
                    let mut rejected = false;
                    for entry in prefix {
                        match fiber.try_clone() {
                            Ok(retained) => entry.assign_fiber(retained),
                            Err(error) => {
                                entry.reject(Exit::Fail(self.capacity_error(error)));
                                rejected = true;
                            }
                        }
                    }
                    // The final request takes the canonical owner, avoiding
                    // an unnecessary retain and preserving its real lifetime.
                    last.assign_fiber(fiber);
                    if rejected {
                        let mut registry = self
                            .registry
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        for entry in prefix {
                            if entry
                                .state
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner)
                                .outcome
                                .is_some()
                            {
                                drop(registry.pending.remove_if_same(entry));
                            }
                        }
                    }
                }
            }
            Err(failure) => {
                for entry in entries {
                    entry.reject(clone_shared_result(&failure, &mut None));
                }
                self.forget_batch(entries);
            }
        }
    }
}

///
/// # Type parameters
/// - `A`: Bounds: `Send + 'static`.
/// - `E`: Bounds: `Send + 'static`.
///
/// # Parameters
/// - `outcome` (`Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
///
/// # Returns
/// Type: `SharedResult<A, E>`.
/// Returns `SharedResult<A, E>`.
fn share_request<A: Send + 'static, E: Send + 'static>(outcome: Exit<A, E>) -> SharedResult<A, E> {
    match outcome.map_error(|error| RequestResolverError::RequestFailed(SharedValue::new(error))) {
        Exit::Success(value) => Exit::Success(SharedValue::new(value)),
        Exit::Fail(error) => Exit::Fail(error),
        Exit::Die(defect) => Exit::Die(defect),
        Exit::Interrupted => Exit::Interrupted,
        Exit::FinalizationFailed(details) => Exit::FinalizationFailed(details),
    }
}

/// Publish a prepared request outcome using its preadmitted value and error storage.
fn share_prepared_request<A: Send + 'static, E: Send + 'static>(
    outcome: Exit<A, E>,
    completion: CompletionStorage<A, E>,
) -> SharedResult<A, E> {
    let (outcome, value_slot) = completion.share(outcome, RequestResolverError::RequestFailed);
    match outcome.into_failure() {
        Ok(value) => Exit::Success(SharedValue::from_reserved(value_slot, value)),
        Err(failure) => failure,
    }
}

///
/// # Type parameters
/// - `B`: Transformed success-value type.
/// - `C`: Stream chunk or item type.
/// - `E`: Expected application-error type.
///
/// # Parameters
/// - `outcome` (`Exit<B, E>`): Complete terminal outcome, including expected errors and cleanup failures.
///
/// # Returns
/// Type: `Exit<C, E>`.
/// Returns `Exit<C, E>`.
fn failed<B, C, E>(outcome: Exit<B, E>) -> Exit<C, E> {
    match outcome.into_failure() {
        Ok(_) => Exit::Die(Defect::from(
            LibraryDefect::RequestResolverUnexpectedSuccess,
        )),
        Err(failure) => failure,
    }
}

/// Check batch cardinality before publishing each request outcome.
fn settle_batch<A: Send + 'static, E: Send + 'static>(
    entries: &[PendingRef<A, E>],
    count: usize,
    outcomes: impl Iterator<Item = Exit<A, E>>,
) -> Exit<(), RequestResolverError<E>> {
    if count != entries.len() {
        let error = RequestResolverError::CardinalityMismatch {
            expected: entries.len(),
            actual: count,
        };
        return finish_failed_batch(entries, Exit::Fail(error));
    }
    for (entry, result) in entries.iter().zip(outcomes) {
        entry.complete(share_request(result));
    }
    Exit::Success(())
}

/// Install the batch failure for every unresolved entry and return the original outcome.
fn finish_failed_batch<A: Send + 'static, E: Send + 'static>(
    entries: &[PendingRef<A, E>],
    failure: Exit<(), RequestResolverError<E>>,
) -> Exit<(), RequestResolverError<E>> {
    for entry in entries {
        entry.complete(failed::<_, SharedValue<A>, _>(clone_with_diagnostics(
            &failure, &mut None,
        )));
    }
    failure
}

// The compatibility runner retains its reusable ordinary Effect and owned Vec API.
/// Run the compatibility batch callback and keep registry ownership through settlement.
fn batch_effect<Q, A, E, R>(
    group: RequestGroup,
    payloads: Vec<Q>,
    tracking: BatchTracking<Q, A, E, R>,
    run: Arc<BatchRunner<Q, A, E, R>>,
) -> Effect<(), RequestResolverError<E>, R>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasTaskSpawner + HasRequestScope + Send + Sync + 'static,
{
    let batch = Mutex::new(Some((payloads, tracking)));
    Effect::new(move |env, context, finish| {
        let batch = batch
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let Some((payloads, tracking)) = batch else {
            return runtime::finish(finish, Exit::Fail(RequestResolverError::InputConsumed));
        };
        let group = group.clone();
        let run = Arc::clone(&run);
        Step::suspended(Box::pin(async move {
            let entries = tracking.entries.entries();
            let work = async {
                let program = run(group, payloads);
                let outcome = runtime::evaluate_context(program, env, &context).await;
                match outcome.into_failure() {
                    Ok(outcomes) => settle_batch(entries, outcomes.len(), outcomes.into_iter()),
                    Err(failure) => finish_failed_batch(
                        entries,
                        failure.map_error(|error| {
                            RequestResolverError::BatchFailed(SharedValue::new(error))
                        }),
                    ),
                }
            };
            let outcome = AssertUnwindSafe(work)
                .catch_unwind()
                .await
                .unwrap_or_else(|panic| {
                    finish_failed_batch(entries, Exit::Die(Defect::from_panic(panic)))
                });
            drop(tracking);
            runtime::finish(finish, outcome)
        }))
    })
}
