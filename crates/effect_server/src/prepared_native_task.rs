//! Physically admitted native task owners using the existing prepared provider.
use effect::memory::PreparedUnitFuture;
use effect::prepared_provider::PreparedCancellation;
use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll};

#[derive(Clone)]
/// Selected Tokio runtime handle entered while prepared native futures are polled.
pub struct TokioNativeContext(
    /// Runtime handle entered while native work is polled or retired.
    pub(crate) tokio::runtime::Handle,
);
impl effect::prepared_provider::ProviderWorkerContext for TokioNativeContext {
    /// Guard that restores the previous Tokio context when dropped.
    type Guard<'a> = tokio::runtime::EnterGuard<'a>;
    /// Enter the selected Tokio runtime for this worker's current operation.
    fn enter(&self) -> Self::Guard<'_> {
        self.0.enter()
    }
    /// Retain another worker-local handle to the selected Tokio runtime.
    fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        Ok(self.clone())
    }
}

/// Provider-stored native unit future, polled and destroyed in its selected
/// Tokio runtime context. The runtime handle does not own the provider runtime.
pub struct PreparedNativeTaskFuture {
    /// Prepared future owned until completion or cancellation retirement.
    future: Option<PreparedUnitFuture>,
    /// Provider cancellation state checked before each poll.
    cancellation: PreparedCancellation,
    /// Tokio handle entered for both polling and destruction.
    runtime: tokio::runtime::Handle,
}
impl Unpin for PreparedNativeTaskFuture {}
impl PreparedNativeTaskFuture {
    /// Bind an admitted future to the provider cancellation state and selected runtime.
    pub(crate) const fn new(
        future: PreparedUnitFuture,
        cancellation: PreparedCancellation,
        runtime: tokio::runtime::Handle,
    ) -> Self {
        Self {
            future: Some(future),
            cancellation,
            runtime,
        }
    }
}
impl Future for PreparedNativeTaskFuture {
    /// Unit result reported after the native task has completed or retired.
    type Output = ();
    /// Poll inside the selected runtime, retiring the future if cancellation was requested.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        let this = self.get_mut();
        let _entered = this.runtime.enter();
        if this.cancellation.is_requested() {
            drop(this.future.take());
            return Poll::Ready(());
        }
        this.future
            .as_mut()
            .map_or(Poll::Ready(()), |future| Pin::new(future).poll(cx))
    }
}
impl Drop for PreparedNativeTaskFuture {
    /// Enter the selected runtime and destroy the future before leaving that context.
    fn drop(&mut self) {
        let mut failures = effect::__private::CleanupUnwinds::new();
        let mut entered = None;
        let runtime = &self.runtime;
        failures.capture(|| entered = Some(runtime.enter()));
        failures.capture(|| drop(self.future.take()));
        failures.capture(|| drop(entered));
        failures.finish();
    }
}

// Before provider publication, refusal/unwind still destroys the native
// future while the caller-selected reactor is entered.
/// Native future and runtime handle held before submission publishes the task.
struct PendingNativeParts {
    /// Concrete prepared unit future awaiting submission.
    future: PreparedUnitFuture,
    /// Runtime entered to retire the future on refusal.
    runtime: tokio::runtime::Handle,
}
/// Enter the selected runtime before dropping an unpublished future and its handle.
fn retire_pending_native(parts: PendingNativeParts) {
    let PendingNativeParts { future, runtime } = parts;
    // The handle outlives both future destruction and the reactor entry guard,
    // including unwind from native future destruction.
    let mut failures = effect::__private::CleanupUnwinds::new();
    let mut entered = None;
    failures.capture(|| entered = Some(runtime.enter()));
    failures.capture(move || drop(future));
    failures.capture(|| drop(entered));
    failures.capture(move || drop(runtime));
    failures.finish();
}
/// Owns a native future whose refusal path must enter its selected runtime.
struct PendingNativeFuture {
    /// Guard that drops unpublished work under the selected runtime.
    parts: std::mem::DropGuard<PendingNativeParts, fn(PendingNativeParts)>,
}
impl PendingNativeFuture {
    /// Arm context-aware retirement until the future is transferred to the provider.
    fn new(future: PreparedUnitFuture, runtime: tokio::runtime::Handle) -> Self {
        Self {
            parts: std::mem::DropGuard::new(
                PendingNativeParts { future, runtime },
                retire_pending_native,
            ),
        }
    }
    /// Transfer the future and runtime into the admitted cancellable task.
    fn into_task(self, cancellation: PreparedCancellation) -> PreparedNativeTaskFuture {
        let PendingNativeParts { future, runtime } = std::mem::DropGuard::dismiss(self.parts);
        PreparedNativeTaskFuture::new(future, cancellation, runtime)
    }
}

// Explicit pair preserves future-before-retirement order even before a
// provisional receipt record can be claimed.
/// Unpublished future and footer with future-before-retirement drop order.
struct UnpublishedOwners {
    /// Native future awaiting transfer to the provider.
    future: Option<PendingNativeFuture>,
    /// Lease retaining backing beyond the native future's destructor.
    retirement: Option<effect::prepared_provider::PreparedExecutionLease>,
}
impl Drop for UnpublishedOwners {
    /// Destroy the native future before releasing the post-retirement lease.
    fn drop(&mut self) {
        let retirement = self.retirement.take();
        let mut failures = effect::__private::CleanupUnwinds::new();
        failures.capture(|| drop(self.future.take()));
        failures.capture(move || drop(retirement));
        failures.finish();
    }
}

use crate::partition_demand::{PartitionDemand, fixed_vector_demand, slot_pool_demand};
use crate::prepared_connection_retention::ConnectionHandle;
use effect::memory::{
    Bytes, FixedVector, FramePool, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool,
};
use effect::prepared_provider::{
    PreparedExecutionLease, PreparedReceipt, PreparedSubmitter, ProviderBudget, ProviderRefusal,
    ProviderSettlement, ProviderWorkingSet,
};
use effect::{Defect, PreparedPanicPool, PreparedPanicReservation};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

/// Wake an observer whose pending receipt state has been updated.
fn wake_waiter(waiter: Option<std::task::Waker>) {
    if let Some(waiter) = waiter {
        waiter.wake();
    }
}

/// Provider receipt for a submitted native unit task.
type Receipt<D> = PreparedReceipt<PreparedNativeTaskFuture, (), D>;
/// Retire an unbound receipt without replacing the original admission refusal.
fn refuse_unbound_receipt<D: ProviderWorkingSet>(
    receipt: Receipt<D>,
    diagnostic: PreparedPanicReservation,
) -> ProviderRefusal {
    // Receipt retirement requests cancellation; the provider still retains
    // the native future's post-retirement lease. Cleanup cannot replace refusal.
    if let Err(payload) =
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || drop(receipt)))
    {
        effect::__private::retire_panic_payload(payload);
    }
    if let Err(payload) =
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || drop(diagnostic)))
    {
        effect::__private::retire_panic_payload(payload);
    }
    ProviderRefusal::Memory(MemoryError::ConstructionUnbound)
}
/// One startup-prepared record for a native task receipt.
struct TaskRecord<E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet> {
    /// Slot state guarded during publication and observer handoff.
    state: Mutex<TaskState<E, R, D>>,
}
/// Publication and observation lifecycle of one reusable task record.
enum TaskState<E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet> {
    /// Record available to claim for another native task.
    Vacant,
    /// Record claimed for submission or temporarily lacking its withdrawn receipt.
    Busy {
        /// Connection owner retaining the provisional record's native lifecycle.
        connection: ConnectionHandle<E, R>,
        /// Whether cancellation was requested while the record was busy.
        cancel: bool,
        /// Whether a competing observer requested notification when work returns.
        notify: bool,
        /// Whether observation was abandoned before the busy operation returned.
        abandoned: bool,
        /// Most recent observer waiting for a receipt to be published or restored.
        waiter: Option<std::task::Waker>,
    },
    /// Submitted receipt awaiting observation and physical execution retirement.
    Pending {
        /// Connection whose native work owns this receipt.
        connection: ConnectionHandle<E, R>,
        /// Receipt used to cancel or observe provider settlement.
        receipt: Receipt<D>,
        /// Preadmitted diagnostic lease for a provider panic.
        diagnostic: PreparedPanicReservation,
        /// Whether the restored receipt still needs a cancellation request.
        cancel: bool,
        /// Registered observer of this connection's task retirement.
        waiter: Option<std::task::Waker>,
    },
}
/// Caller-supplied admission for the native provider's real working set.
type BudgetFactory<D> = dyn Fn() -> Result<ProviderBudget<D>, MemoryError> + Send + Sync;
/// Fixed region-backed native-task receipt registry using a caller-prepared provider.
///
/// D and its diagnostic leases must own the real native working set; this type
/// does not infer or certify Hyper's captured pointees or parser storage.
pub struct PreparedNativeTaskPool<
    E: Send + 'static,
    R: Send + Sync + 'static,
    D: ProviderWorkingSet,
> {
    /// Fixed registry of reusable task receipt slots.
    records: FixedVector<'static, SharedSlot<'static, TaskRecord<E, R, D>>>,
    /// Rotating start index for amortized O(1) free-slot lookup.
    cursor: AtomicUsize,
    /// Selected provider that consumes admitted native futures.
    submitter: PreparedSubmitter<PreparedNativeTaskFuture, (), D>,
    /// Physical frames used to construct native tasks and post-retirement leases.
    frames: FramePool<'static>,
    /// Pool from which receipt-specific panic diagnostics are admitted.
    panics: PreparedPanicPool,
    /// Factory for the caller's selected provider working-set budget.
    budget: Arc<BudgetFactory<D>>,
}
impl<E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet>
    PreparedNativeTaskPool<E, R, D>
{
    /// Region bytes for receipt records and their fixed index; provider, frame,
    /// diagnostic and caller-native backing are separately provisioned.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout if the selected task-record
    /// and index capacities cannot be represented.
    pub fn storage_bytes(capacity: usize) -> Result<Bytes, MemoryError> {
        let index = std::alloc::Layout::array::<SharedSlot<'static, TaskRecord<E, R, D>>>(capacity)
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<TaskRecord<E, R, D>>::storage_bytes(capacity)?
            .checked_add(Bytes::new(index.size()))
    }
    /// Exact fresh-partition demand (including allocator headers & alignment) for preparing
    /// this native-task receipt pool inside a `RegionAllocator` partition.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout if the selected capacity cannot be represented.
    pub fn partition_demand(capacity: usize) -> Result<PartitionDemand, MemoryError> {
        let _ = Self::storage_bytes(capacity)?;
        slot_pool_demand::<TaskRecord<E, R, D>>(capacity)?.checked_add(fixed_vector_demand::<
            SharedSlot<'static, TaskRecord<E, R, D>>,
        >(capacity)?)
    }
    /// Retain the caller's already prepared provider, frame pool and budget factory.
    ///
    /// # Errors
    ///
    /// Propagates selected-region allocation, layout, record checkout and index
    /// construction failures before any task is submitted.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        submitter: PreparedSubmitter<PreparedNativeTaskFuture, (), D>,
        frames: FramePool<'static>,
        capacity: usize,
        panics: PreparedPanicPool,
        budget: Arc<BudgetFactory<D>>,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(capacity)?;
        let slots = memory.slots(region, capacity, |_| {
            Ok(TaskRecord {
                state: Mutex::new(TaskState::Vacant),
            })
        })?;
        let mut records = FixedVector::prepare(memory.allocator(region)?, capacity)?;
        for _ in 0..capacity {
            records
                .push(slots.checkout()?.share())
                .map_err(|_| MemoryError::NoSlot)?;
        }
        Ok(Self {
            records,
            cursor: AtomicUsize::new(0),
            submitter,
            frames,
            panics,
            budget,
        })
    }
    /// Borrow the pool backing the staged future and its retirement lease.
    pub(crate) const fn frames(&self) -> &FramePool<'static> {
        &self.frames
    }
    /// Claim a vacant receipt slot while retaining the connection before provider submission.
    fn claim_provisional(
        &self,
        connection: &ConnectionHandle<E, R>,
    ) -> Result<&TaskRecord<E, R, D>, ProviderRefusal> {
        let mut owner = Some(connection.try_clone().map_err(ProviderRefusal::Memory)?);
        let slice = self.records.as_slice();
        let mut selected: Option<&TaskRecord<E, R, D>> = None;
        if !slice.is_empty() {
            let start = self.cursor.fetch_add(1, Ordering::Relaxed) % slice.len();
            if let Some((head, tail)) = slice.split_at_checked(start) {
                for record in tail.iter().chain(head.iter()) {
                    let mut state = record
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    if matches!(*state, TaskState::Vacant) {
                        let Some(connection) = owner.take() else {
                            break;
                        };
                        *state = TaskState::Busy {
                            connection,
                            cancel: false,
                            notify: false,
                            abandoned: false,
                            waiter: None,
                        };
                        drop(state);
                        selected = Some(record);
                        break;
                    }
                }
            }
        }
        drop(owner);
        selected.ok_or(ProviderRefusal::Memory(MemoryError::NoSlot))
    }
    /// Admit provider resources and publish the receipt, honoring concurrent cancel or abandonment.
    pub(crate) fn submit(
        &self,
        connection: &ConnectionHandle<E, R>,
        future: PreparedUnitFuture,
        retirement: PreparedExecutionLease,
        runtime: tokio::runtime::Handle,
    ) -> Result<(), ProviderRefusal> {
        let owners = UnpublishedOwners {
            future: Some(PendingNativeFuture::new(future, runtime)),
            retirement: Some(retirement),
        };
        let record = self.claim_provisional(connection)?;
        let mut provisional = Provisional {
            record,
            owners: Some(owners),
            armed: true,
        };
        // Claim-before-close is visible to abandonment; claim-after-close is
        // refused here before provider, budget or native factory work.
        if connection.is_closed() {
            return Err(ProviderRefusal::Closed);
        }
        connection.signal_tasks();
        let diagnostic = self.panics.try_reserve().map_err(ProviderRefusal::Memory)?;
        let submission = self.submitter.reserve()?;
        let budget = (self.budget)().map_err(ProviderRefusal::Memory)?;
        // Verify the complete unpublished pair before moving either owner.
        // On refusal Provisional still retires the future before its footer.
        let owners = provisional
            .owners
            .as_mut()
            .ok_or(ProviderRefusal::Memory(MemoryError::ConstructionUnbound))?;
        if owners.future.is_none() || owners.retirement.is_none() {
            return Err(ProviderRefusal::Memory(MemoryError::ConstructionUnbound));
        }
        let future = owners
            .future
            .take()
            .ok_or(ProviderRefusal::Memory(MemoryError::ConstructionUnbound))?;
        let retirement = owners
            .retirement
            .take()
            .ok_or(ProviderRefusal::Memory(MemoryError::ConstructionUnbound))?;
        // The provider owns the footer before the infallible ownership-only
        // future factory can publish the task. Normal admission refusals precede
        // acceptance; an exceptional observer retirement keeps this provider lease.
        let submission = submission.with_post_retirement_lease(retirement);
        let receipt = submission
            .submit(
                || Ok::<_, MemoryError>(budget),
                move |_, cancellation| future.into_task(cancellation),
            )
            .map_err(|error| match error {
                effect::prepared_provider::PreparedSubmitError::Refused(error) => error,
                effect::prepared_provider::PreparedSubmitError::WorkingSet(error) => {
                    ProviderRefusal::Memory(error)
                }
            })?;
        let (cancel, waiter, abandoned) = {
            let mut state = record
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let settled = match std::mem::replace(&mut *state, TaskState::Vacant) {
                TaskState::Busy {
                    connection,
                    cancel,
                    waiter,
                    abandoned,
                    ..
                } => {
                    if abandoned {
                        (cancel, waiter, Some((receipt, diagnostic, connection)))
                    } else {
                        *state = TaskState::Pending {
                            connection,
                            receipt,
                            diagnostic,
                            cancel,
                            waiter: None,
                        };
                        (cancel, waiter, None)
                    }
                }
                previous @ (TaskState::Vacant | TaskState::Pending { .. }) => {
                    *state = previous;
                    provisional.armed = false;
                    drop(state);
                    return Err(refuse_unbound_receipt(receipt, diagnostic));
                }
            };
            drop(state);
            settled
        };
        provisional.armed = false;
        let mut failures = effect::__private::CleanupUnwinds::new();
        if let Some((receipt, diagnostic, owner)) = abandoned {
            failures.capture(move || drop(receipt));
            failures.capture(move || drop(diagnostic));
            failures.capture(move || drop(owner));
        } else if cancel {
            failures.capture(|| self.cancel_connection(connection));
        }
        failures.capture(move || wake_waiter(waiter));
        failures.finish();
        Ok(())
    }
}
/// Rolls back a claimed record unless native task publication is resolved.
struct Provisional<'a, E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet> {
    /// Receipt record claimed before provider admission.
    record: &'a TaskRecord<E, R, D>,
    /// Native future and retirement owners awaiting publication or refusal.
    owners: Option<UnpublishedOwners>,
    /// Whether this guard must still undo the provisional claim.
    armed: bool,
}
impl<E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet> Drop
    for Provisional<'_, E, R, D>
{
    /// Retire the unpublished owners before releasing a provisional record and notifying observers.
    fn drop(&mut self) {
        if self.armed {
            let mut failures = effect::__private::CleanupUnwinds::new();
            failures.capture(|| drop(self.owners.take()));
            failures.capture(|| {
                let previous = {
                    let mut state = self
                        .record
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    std::mem::replace(&mut *state, TaskState::Vacant)
                };
                if let TaskState::Busy {
                    connection, waiter, ..
                } = previous
                {
                    let mut retirement = effect::__private::CleanupUnwinds::new();
                    retirement.capture(move || drop(connection));
                    retirement.capture(move || wake_waiter(waiter));
                    retirement.finish();
                } else {
                    drop(previous);
                }
            });
            failures.finish();
        }
    }
}

// An operation owns a receipt outside the metadata gate. If its poll or wake
// unwinds, Drop restores the receipt before notifying any competing observer.
/// Temporarily withdraws a receipt to poll or cancel it outside the slot lock.
struct ReceiptOperation<'a, E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet> {
    /// Record marked busy until this receipt operation resolves.
    record: &'a TaskRecord<E, R, D>,
    /// Submitted receipt currently owned by this operation.
    receipt: Option<Receipt<D>>,
    /// Diagnostic reservation kept with the withdrawn receipt.
    diagnostic: Option<PreparedPanicReservation>,
}
impl<E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet>
    ReceiptOperation<'_, E, R, D>
{
    /// Withdraw this connection's pending receipt, or request notification if it is busy.
    fn take<'a>(
        record: &'a TaskRecord<E, R, D>,
        connection: &ConnectionHandle<E, R>,
    ) -> Option<ReceiptOperation<'a, E, R, D>> {
        let mut state = record
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        match &mut *state {
            TaskState::Pending {
                connection: owner, ..
            } if owner.same_connection(connection) => {}
            TaskState::Busy {
                connection: owner,
                notify,
                ..
            } if owner.same_connection(connection) => {
                *notify = true;
                return None;
            }
            TaskState::Vacant | TaskState::Busy { .. } | TaskState::Pending { .. } => return None,
        }
        let previous = std::mem::replace(&mut *state, TaskState::Vacant);
        if let TaskState::Pending {
            connection,
            receipt,
            diagnostic,
            cancel,
            waiter,
        } = previous
        {
            *state = TaskState::Busy {
                connection,
                cancel,
                notify: false,
                abandoned: false,
                waiter,
            };
            drop(state);
            Some(ReceiptOperation {
                record,
                receipt: Some(receipt),
                diagnostic: Some(diagnostic),
            })
        } else {
            None
        }
    }
    /// Capture any provider defect, then release the settled receipt and its operation.
    fn retire(mut self) -> Option<Defect> {
        let receipt = self.receipt.take()?;
        let diagnostic = self.diagnostic.take()?;
        let defect = {
            let result = receipt.result();
            match result.as_ref().and_then(|value| value.settlement()) {
                Some(ProviderSettlement::Panicked(payload)) => {
                    Some(diagnostic.capture_borrowed(payload.as_ref()))
                }
                Some(ProviderSettlement::Returned(())) => None,
                None => Some(effect::LibraryDefect::PreparedConstructionUnbound.into()),
            }
        };
        drop(receipt);
        drop(self);
        defect
    }
}
// Owns the receipt while request_cancel invokes its waker outside metadata gates.
// Its Drop restores the pending record even if that waker unwinds.
/// Restores a withdrawn receipt if an out-of-lock cancellation callback unwinds.
struct ReceiptRestore<'a, E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet> {
    /// Busy record that receives the restored receipt.
    record: &'a TaskRecord<E, R, D>,
    /// Receipt awaiting restoration or retirement after abandonment.
    receipt: Option<Receipt<D>>,
    /// Diagnostic reservation paired with the receipt.
    diagnostic: Option<PreparedPanicReservation>,
    /// Whether cleanup must restore or retire the withdrawn owners.
    armed: bool,
}
impl<E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet> Drop
    for ReceiptRestore<'_, E, R, D>
{
    /// Restore the pending record or retire abandoned owners before waking its observer.
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let (owner, notify) = {
            let mut state = self
                .record
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let restored = match std::mem::replace(&mut *state, TaskState::Vacant) {
                TaskState::Busy {
                    connection,
                    cancel,
                    notify,
                    abandoned,
                    mut waiter,
                } => {
                    if !abandoned
                        && let (Some(receipt), Some(diagnostic)) =
                            (self.receipt.take(), self.diagnostic.take())
                    {
                        *state = TaskState::Pending {
                            connection,
                            receipt,
                            diagnostic,
                            cancel,
                            waiter: if notify || cancel {
                                None
                            } else {
                                waiter.take()
                            },
                        };
                        (None, waiter)
                    } else {
                        (Some(connection), waiter)
                    }
                }
                other @ (TaskState::Vacant | TaskState::Pending { .. }) => {
                    *state = other;
                    (None, None)
                }
            };
            drop(state);
            restored
        };
        let mut failures = effect::__private::CleanupUnwinds::new();
        failures.capture(move || drop(owner));
        failures.capture(move || wake_waiter(notify));
        failures.capture(|| drop(self.receipt.take()));
        failures.capture(|| drop(self.diagnostic.take()));
        failures.finish();
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet> Drop
    for ReceiptOperation<'_, E, R, D>
{
    /// Deliver queued cancellation outside the lock and restore any receipt still owned.
    fn drop(&mut self) {
        let mut restore = ReceiptRestore {
            record: self.record,
            receipt: self.receipt.take(),
            diagnostic: self.diagnostic.take(),
            armed: true,
        };
        let mut requested = false;
        loop {
            let mut state = self
                .record
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if let TaskState::Busy { cancel: true, .. } = &*state
                && !requested
                && restore.receipt.is_some()
            {
                drop(state);
                if let Some(receipt) = &restore.receipt {
                    receipt.request_cancel();
                }
                requested = true;
                continue;
            }
            let previous = std::mem::replace(&mut *state, TaskState::Vacant);
            let (owner, notify) = match previous {
                TaskState::Busy {
                    connection,
                    cancel,
                    notify,
                    abandoned,
                    mut waiter,
                } => {
                    if !abandoned
                        && let (Some(receipt), Some(diagnostic)) =
                            (restore.receipt.take(), restore.diagnostic.take())
                    {
                        *state = TaskState::Pending {
                            connection,
                            receipt,
                            diagnostic,
                            cancel: if requested { false } else { cancel },
                            waiter: if notify { None } else { waiter.take() },
                        };
                        (None, waiter)
                    } else {
                        (Some(connection), waiter)
                    }
                }
                other @ (TaskState::Vacant | TaskState::Pending { .. }) => {
                    *state = other;
                    (None, None)
                }
            };
            restore.armed = false;
            drop(state);
            let mut failures = effect::__private::CleanupUnwinds::new();
            failures.capture(move || drop(owner));
            failures.capture(move || wake_waiter(notify));
            failures.capture(|| drop(restore.receipt.take()));
            failures.capture(|| drop(restore.diagnostic.take()));
            failures.finish();
            break;
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet>
    PreparedNativeTaskPool<E, R, D>
{
    /// Request cancellation for matching records and advance receipts that can be withdrawn.
    pub(crate) fn cancel_connection(&self, connection: &ConnectionHandle<E, R>) {
        for record in self.records.as_slice() {
            let matches = {
                let mut state = record
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                match &mut *state {
                    TaskState::Busy {
                        connection: owner,
                        cancel,
                        notify,
                        ..
                    } if owner.same_connection(connection) => {
                        *cancel = true;
                        *notify = true;
                        true
                    }
                    TaskState::Pending {
                        connection: owner,
                        cancel,
                        ..
                    } if owner.same_connection(connection) => {
                        *cancel = true;
                        true
                    }
                    TaskState::Vacant | TaskState::Busy { .. } | TaskState::Pending { .. } => false,
                }
            };
            if matches {
                drop(ReceiptOperation::take(record, connection));
            }
        }
    }
    /// Poll matching receipts until retirement, returning any completed provider defect.
    pub(crate) fn poll_connection(
        &self,
        connection: &ConnectionHandle<E, R>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Defect>> {
        let mut pending = false;
        for record in self.records.as_slice() {
            let relevant = {
                let state = record
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                matches!(&*state, TaskState::Busy { connection: owner, .. } | TaskState::Pending { connection: owner, .. } if owner.same_connection(connection))
            };
            if !relevant {
                continue;
            }
            // Clone outside the gate, then recheck this retained generation.
            let mut candidate = Some(cx.waker().clone());
            let previous = {
                let mut state = record
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                match &mut *state {
                    TaskState::Busy {
                        connection: owner,
                        waiter,
                        ..
                    }
                    | TaskState::Pending {
                        connection: owner,
                        waiter,
                        ..
                    } if owner.same_connection(connection) => {
                        Some(std::mem::replace(waiter, candidate.take()))
                    }
                    TaskState::Vacant | TaskState::Busy { .. } | TaskState::Pending { .. } => None,
                }
            };
            drop(candidate);
            let Some(previous) = previous else { continue };
            drop(previous);
            if let Some(mut operation) = ReceiptOperation::take(record, connection) {
                let Some(receipt) = &mut operation.receipt else {
                    continue;
                };
                match receipt.poll_execution_settled(cx) {
                    Poll::Pending => {
                        pending = true;
                        drop(operation);
                    }
                    Poll::Ready(()) => {
                        if let Some(defect) = operation.retire() {
                            return Poll::Ready(Some(defect));
                        }
                    }
                }
            } else {
                let state = record
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if matches!(&*state, TaskState::Busy { connection: owner, .. } | TaskState::Pending { connection: owner, .. } if owner.same_connection(connection))
                {
                    pending = true;
                }
            }
        }
        if pending {
            Poll::Pending
        } else {
            Poll::Ready(None)
        }
    }
}

/// Private type-erased server boundary; the caller-supplied D remains held by
/// the typed pool and no future or working-set backing is erased here.
pub trait NativeTaskDispatch<E: Send + 'static, R: Send + Sync + 'static>: Send + Sync {
    /// Borrow the physical frames used to stage concrete native task futures.
    fn frames(&self) -> &FramePool<'static>;
    /// Admit a concrete native future for this connection with its retirement lease.
    /// Return the selected provider refusal if dispatch cannot be established.
    fn submit(
        &self,
        connection: ConnectionHandle<E, R>,
        future: PreparedUnitFuture,
        retirement: PreparedExecutionLease,
        runtime: tokio::runtime::Handle,
    ) -> Result<(), ProviderRefusal>;
    /// Request cancellation of native tasks belonging to this exact connection.
    fn cancel_connection(&self, connection: &ConnectionHandle<E, R>);
    /// Retire abandoned native work for this connection through the dispatcher's ownership path.
    fn abandon_connection(&self, connection: &ConnectionHandle<E, R>);
    /// Poll native tasks for this connection and surface a completed task defect.
    fn poll_connection(
        &self,
        connection: &ConnectionHandle<E, R>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Defect>>;
}
impl<E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet> NativeTaskDispatch<E, R>
    for PreparedNativeTaskPool<E, R, D>
{
    /// Borrow the typed pool's physical staging frames.
    fn frames(&self) -> &FramePool<'static> {
        self.frames()
    }
    /// Dispatch a native task using the typed provider receipt registry.
    fn submit(
        &self,
        connection: ConnectionHandle<E, R>,
        future: PreparedUnitFuture,
        retirement: PreparedExecutionLease,
        runtime: tokio::runtime::Handle,
    ) -> Result<(), ProviderRefusal> {
        self.submit(&connection, future, retirement, runtime)
    }
    /// Mark matching records and deliver cancellation through the typed pool.
    fn cancel_connection(&self, connection: &ConnectionHandle<E, R>) {
        self.cancel_connection(connection);
    }
    /// Retire abandoned observations through the typed pool.
    fn abandon_connection(&self, connection: &ConnectionHandle<E, R>) {
        self.abandon_connection(connection);
    }
    /// Poll the typed provider records belonging to this connection.
    fn poll_connection(
        &self,
        connection: &ConnectionHandle<E, R>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Defect>> {
        self.poll_connection(connection, cx)
    }
}

// Advance before dropping each observer; unwinding resumes the remaining scan.
/// Resumable scan for retiring one abandoned connection's task observation.
struct AbandonDrain<'a, E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet> {
    /// Typed task registry scanned for matching connection owners.
    pool: &'a PreparedNativeTaskPool<E, R, D>,
    /// Connection identity selected for abandonment.
    connection: &'a ConnectionHandle<E, R>,
    /// Next record index, advanced before dropping a retired observer.
    next: usize,
    /// Whether the scan must still run to completion during unwind.
    active: bool,
}
impl<E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet> AbandonDrain<'_, E, R, D> {
    /// Mark busy records and retire pending observations outside their locks.
    fn run(&mut self) {
        while let Some(record) = self.pool.records.as_slice().get(self.next) {
            self.next += 1;
            let removed = {
                let mut state = record
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                match &mut *state {
                    TaskState::Busy {
                        connection,
                        cancel,
                        notify,
                        abandoned,
                        waiter,
                    } if connection.same_connection(self.connection) => {
                        *cancel = true;
                        *notify = true;
                        *abandoned = true;
                        let old = waiter.take();
                        drop(state);
                        drop(old);
                        continue;
                    }
                    TaskState::Pending { connection, .. }
                        if connection.same_connection(self.connection) =>
                    {
                        Some(std::mem::replace(&mut *state, TaskState::Vacant))
                    }
                    TaskState::Vacant | TaskState::Busy { .. } | TaskState::Pending { .. } => None,
                }
            };
            drop(removed);
        }
        self.active = false;
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet> Drop
    for AbandonDrain<'_, E, R, D>
{
    /// Continue an unfinished scan during unwind.
    fn drop(&mut self) {
        if self.active {
            self.run();
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static, D: ProviderWorkingSet>
    PreparedNativeTaskPool<E, R, D>
{
    /// Stop observing this connection's tasks and cancel work still in publication.
    pub(crate) fn abandon_connection(&self, connection: &ConnectionHandle<E, R>) {
        AbandonDrain {
            pool: self,
            connection,
            next: 0,
            active: true,
        }
        .run();
    }
}

/// Dispatch authority and exact connection identity retained by the native actor.
type NativeActorOwner<E, R> = (Arc<dyn NativeTaskDispatch<E, R>>, ConnectionHandle<E, R>);
/// The native connection future is destroyed before its unique observer owner.
pub struct NativeConnectionActor<F, E: Send + 'static, R: Send + Sync + 'static> {
    /// Native connection future structurally pinned by the actor.
    future: F,
    /// Optional observer owner released after the concrete connection future.
    _guard: Option<NativeActorGuard<E, R>>,
}
/// Closes the connection and abandons its native task observations on drop.
struct NativeActorGuard<E: Send + 'static, R: Send + Sync + 'static> {
    /// Dispatcher notified when the actor no longer observes native tasks.
    tasks: Arc<dyn NativeTaskDispatch<E, R>>,
    /// Exact connection whose work is retired by this guard.
    connection: ConnectionHandle<E, R>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for NativeActorGuard<E, R> {
    /// Close native admission and abandon the connection's retained observations.
    fn drop(&mut self) {
        self.connection.close();
        self.tasks.abandon_connection(&self.connection);
    }
}
impl<F, E: Send + 'static, R: Send + Sync + 'static> NativeConnectionActor<F, E, R> {
    /// Wrap the concrete connection future with its optional observer retirement guard.
    pub(crate) fn new(future: F, owner: Option<NativeActorOwner<E, R>>) -> Self {
        Self {
            future,
            _guard: owner.map(|(tasks, connection)| NativeActorGuard { tasks, connection }),
        }
    }
}
impl<F: Future, E: Send + 'static, R: Send + Sync + 'static> Future
    for NativeConnectionActor<F, E, R>
{
    /// Output forwarded from the concrete native connection future.
    type Output = F::Output;
    /// Poll the pinned connection future while retaining its observation guard.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        // SAFETY: the future is structurally pinned and dropped before its guard.
        unsafe { self.map_unchecked_mut(|this| &mut this.future) }.poll(cx)
    }
}
