//! Typed provider submission with physical, startup-prepared storage.
//!
//! This compatible backend does not call Tokio spawn, Rayon `HeapJob`, or the
//! native runtime's allocating submit API. Ordinary providers remain available.
//! Each reservation covers one queue cell, concrete future/capture, completion,
//! cancellation flag, notification registration and retained result. Worker
//! stacks and std thread controls are separately budgeted native storage.
//! Arbitrary future/output pointees are NOT covered by their inline layouts.
#![doc = include_str!("prepared_provider/README.md")]

use crate::internal::destruction::{DestructionNode, enqueue_prepared};
use crate::memory::{
    Bytes, FixedVector, FrameReservation, MemoryError, MemoryPolicy, PreparedMemory, RegionId,
    SharedSlot, SlotLease, SlotPool,
};
use std::any::Any;
use std::cell::UnsafeCell;
use std::future::Future;
use std::mem::{ManuallyDrop, MaybeUninit};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::pin::Pin;
use std::ptr::NonNull;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Condvar, Mutex, MutexGuard};
use std::task::{Context, Poll, Waker};
use std::thread::{self, JoinHandle};

/// Worker context installation and provider working-set contracts.
///
mod context;
/// Prepared diagnostics retained through worker shutdown and retirement.
///
mod diagnostic;
/// Coordination between provider-entry and graph-output retirement.
///
mod graph_retirement;
/// Regional parking state for provider worker wakeups.
///
mod parker;
/// Worker startup handshakes and rollback outcomes.
///
mod startup;
/// Integration between provider receipts and prepared graph tasks.
///
mod task;
/// Regressions for provider wake ownership and worker handoff.
///
#[cfg(test)]
mod wake_handoff_tests;
/// Provider wake signals tied to a specific admitted entry.
///
mod wake_signal;
pub use context::{PlainWorker, ProviderWorkerContext, SynchronousJob};
pub use diagnostic::{
    PreparedDiagnosticLease, ProviderBudget, ProviderDiagnostic, ProviderDiagnosticSinkLease,
    ProviderDiagnosticSite,
};
pub(crate) use graph_retirement::GraphRetirement;
use graph_retirement::RetirementPart;
pub use graph_retirement::{GraphRetirementPool, GraphRetirementReservation};
pub use parker::{PreparedParkWake, PreparedParker};
use startup::{Outcome as StartupOutcome, StartupHandshake};
use wake_signal::WakeSignal;

/// Supplies a prepared retirement slot and its two waker owners and diagnostic
/// lease. Refusal must not run the scheduled operation or use a fallback.
pub trait HasGraphRetirement {
    ///
    /// # Errors
    /// Returns actual retirement slot, wake-owner, or diagnostic-lease refusal before starting the scheduled operation.
    fn reserve_graph_retirement(&self) -> Result<GraphRetirementReservation, MemoryError>;
}
pub use task::{
    BlockingProvider, ConstructionProvider, CpuProvider, HasPreparedProvider,
    PreparedProviderConstruction, PreparedTaskFuture, TaskProvider,
};

/// A lease for the separately budgeted transitive working set.
///
/// Implementors must keep capture/input/output pointee and dependency
/// allocation budgets alive through destruction of the last result consumer.
/// This is a native contract, not a claim that `size_of::<Self/F/T>()` covers
/// those allocations.
///
/// # Safety
/// The named contract must bound all storage outside this module's region and
/// configured worker stacks, including callback/future internals and any cloned
/// caller waker. No unbounded or System fallback is allowed under that contract.
/// The implementation must retain the actual backing/budget, not just a count.
pub unsafe trait ProviderWorkingSet: Send + 'static {
    /// Name the native budget contract covering all transitive working-set storage.
    const CONTRACT: &'static str;
}

/// A working set eligible for the opt-in retiring graph handoff.
///
/// # Safety
/// Destruction of the working set and any retirement it initiates, including
/// deferred prepared descendants, must not unwind. The last entry owner may
/// retire it on the graph polling thread or on the provider worker. Ordinary
/// [`ProviderWorkingSet`] implementations need not provide this guarantee.
pub unsafe trait RetiringProviderWorkingSet: ProviderWorkingSet {}

/// Explicit native startup envelope.
///
/// The application separately budgets the fixed number of OS threads and
/// mutex/condvar OS internals under `contract`. The startup handshake state,
/// worker wake controls, `JoinHandle` and worker-panic pointer arrays use
/// region backing. The opaque platform costs are not reported as region bytes
/// or pointer-sized proofs.
#[derive(Clone, Copy, Debug)]
pub struct ProviderNativeEnvelope {
    /// Number of provider-owned operating-system worker threads.
    pub workers: usize,
    /// Requested native stack size for each worker thread.
    pub stack_bytes: usize,
    /// Application description accounting for opaque native startup costs.
    pub contract: &'static str,
}

#[derive(Clone, Copy, Debug)]
/// Admission or startup refusal before provider ownership can be accepted.
pub enum ProviderRefusal {
    /// Actual region storage or ownership admission failed.
    Memory(
        /// Actual memory refusal before accepting work.
        MemoryError,
    ),
    /// The provider no longer accepts work.
    Closed,
    /// The native worker envelope failed validation.
    InvalidEnvelope,
    /// Available workers cannot satisfy the execution requirement.
    InsufficientWorkers,
}
impl From<MemoryError> for ProviderRefusal {
    /// Classify a memory failure as provider preparation refusal.
    fn from(error: MemoryError) -> Self {
        Self::Memory(error)
    }
}

/// Raw owner-thread failures retain their startup-provisioned result storage;
/// no formatting, default diagnostic loss, or native copying is performed.
pub struct ProviderWorkerPanics(
    /// Optional preallocated buffer of retained worker panic payloads.
    Option<FixedVector<'static, Box<dyn Any + Send>>>,
);
impl ProviderWorkerPanics {
    #[must_use]
    /// Borrow raw worker panic payloads without formatting or cloning them.
    pub fn payloads(&self) -> &[Box<dyn Any + Send>] {
        match &self.0 {
            Some(values) => values.as_slice(),
            None => &[],
        }
    }
}
impl std::fmt::Debug for ProviderWorkerPanics {
    /// Report the number of retained panic payloads without inspecting them.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ProviderWorkerPanics")
            .field("count", &self.payloads().len())
            .finish()
    }
}
#[derive(Debug)]
/// Startup failure retaining any worker panic owners collected during rollback.
pub enum ProviderStartupError {
    /// Initial preparation failed before workers were started.
    Reservation(
        /// Refusal encountered before starting workers.
        ProviderRefusal,
    ),
    /// Preparation failed after startup began.
    DuringStartup(
        /// Refusal encountered during startup.
        ProviderRefusal,
        /// Raw worker panic payloads collected during rollback.
        ProviderWorkerPanics,
    ),
    /// The operating system rejected creation of a worker thread.
    Thread(
        /// Operating system thread-creation error.
        std::io::Error,
        /// Raw worker panic payloads collected during rollback.
        ProviderWorkerPanics,
    ),
    /// Construction of a worker context panicked.
    Context(
        /// Raw panic payload from entering the worker context.
        Box<dyn Any + Send>,
        /// Raw worker panic payloads collected during rollback.
        ProviderWorkerPanics,
    ),
    /// A worker exited without completing its startup handshake.
    WorkerStartupLost(
        /// Raw worker panic payloads collected after losing a startup handshake.
        ProviderWorkerPanics,
    ),
}
impl From<MemoryError> for ProviderStartupError {
    /// Report actual memory failure as an initial startup reservation refusal.
    fn from(error: MemoryError) -> Self {
        Self::Reservation(error.into())
    }
}

/// Panic payloads are retained without copying/formatting or selecting a new
/// diagnostic saturation policy. Expected errors (including E = !) stay in T.
pub enum ProviderSettlement<T> {
    /// The submitted callback returned its value.
    Returned(
        /// Value produced by the submitted callback.
        T,
    ),
    /// The submitted callback unwound with this owned raw payload.
    Panicked(
        /// Owned panic payload produced when the callback unwinds.
        Box<dyn Any + Send>,
    ),
}

/// Shared cancellation, settlement, and wake-registration state for one operation.
struct CancelRecord {
    /// Sticky flag recording a cancellation request.
    requested: AtomicBool,
    /// Flag set after worker execution and required retirement reach final settlement.
    settled: AtomicBool,
    // Private registration: only the provider-owned worker waker goes here.
    /// Provider worker waker installed on first polling.
    worker: Mutex<Option<Waker>>,
}
/// Cooperative request authority with separately prepared notification backing.
/// Retaining a token retains its cancellation slot, never a future/result cycle.
pub struct PreparedCancellation {
    /// Prepared slot retaining operation cancellation and settlement state.
    record: SharedSlot<'static, CancelRecord>,
}
impl PreparedCancellation {
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the existing owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            record: self.record.try_clone()?,
        })
    }
    #[must_use]
    /// Observe whether cooperative cancellation has been requested.
    pub fn is_requested(&self) -> bool {
        self.record.requested.load(Ordering::Acquire)
    }
    /// Request cooperative cancellation and notify its registered worker.
    pub fn request(&self) {
        self.record.requested.store(true, Ordering::Release);
        let worker = lock(&self.record.worker);
        if let Some(waker) = worker.as_ref() {
            // This internal waker only takes the queue lock. No holder of
            // that lock takes this registration lock. Borrowing here avoids
            // a retain at the hard count limit, including from receipt Drop.
            waker.wake_by_ref();
        }
    }
}
/// Exact-layout execution ownership (for example native parent/drain permits).
///
/// Destruction uses the prepared `FlatDrop` lane, with no erased heap allocation.
/// Its lifetime is set by the attachment site, not by the lease type. An
/// execution-slot lease is dropped before final settlement and waiter wake;
/// retirement observation has separate polling and notification leases.
pub struct PreparedExecutionLease {
    /// Erased frame retaining the supplied owner for the lease lifetime.
    _frame: crate::memory::RuntimeFrame,
}
impl PreparedExecutionLease {
    /// Initialize a pre-reserved frame as an execution-lifetime ownership lease.
    pub fn new<T: Send + 'static>(reservation: FrameReservation<'static, T>, value: T) -> Self {
        Self {
            _frame: reservation.erase(value),
        }
    }
}
/// Locked operation results, waiter, and ownership retained through retirement.
struct State<T, D> {
    /// Terminal result pending consumption by a result observer.
    result: Option<ProviderSettlement<T>>,
    /// Working set reserved before constructing the operation.
    budget: Option<D>,
    /// Graph-specific ownership origins retired with the working set.
    graph_origins: Option<crate::internal::runtime::NativeGraphOrigins<D>>,
    /// Latest waiter registered by the receipt.
    waiter: Option<Waker>,
    // The entry's actual cancellation/control slot survives result/budget
    // descendant retirement, independent of any observer's field-drop order.
    /// Cancellation hold retained until the entry's descendants retire.
    control: Option<PreparedCancellation>,
    /// Lease released after the entry and its cancellation hold.
    post_retirement: Option<PreparedExecutionLease>,
    /// Graph-side notification part released after the provider entry is returned.
    graph_retirement: Option<RetirementPart>,
}
/// Reusable provider entry with pinned future storage and retirement state.
struct Entry<F: 'static, T: 'static, D: 'static> {
    /// Mutex protecting results, waiter registration, and ownership metadata.
    state: Mutex<State<T, D>>,
    /// Stable storage filled before a worker can poll the future.
    future: UnsafeCell<MaybeUninit<F>>,
    /// Whether the future slot holds a live value.
    initialized: AtomicBool,
    /// Prepared wake signal driving this entry's queue eligibility.
    signal: WakeSignal<F, T, D>,
    /// Intrusive node for postorder retirement of the entry and its descendants.
    retirement: UnsafeCell<DestructionNode>,
    /// Unique slot lease installed for final retirement before the node is queued.
    retiring_owner: UnsafeCell<MaybeUninit<SlotLease<'static, Self>>>,
}
// SAFETY: future access is private: unique prepublication reservation places F;
// one Work owner leaves the locked queue to poll/drop F in place. Last-owner
// retirement is exclusive and cannot overlap a Work owner. Shared receivers
// access only locked result state, never F. F/T/D must transfer between workers.
unsafe impl<F: Send, T: Send, D: Send> Send for Entry<F, T, D> {}
// SAFETY: the same unique queue-owner protocol serializes all future mutation;
// result/budget/waiter state is separately mutex protected, even for !Sync T/D.
unsafe impl<F: Send, T: Send, D: Send> Sync for Entry<F, T, D> {}
impl<F, T, D> Entry<F, T, D> {
    /// Drop the future in place once after clearing its live flag.
    unsafe fn clear_future(&self) {
        if self.initialized.swap(false, Ordering::AcqRel) {
            // SAFETY: caller owns the private Work or unique final retirement.
            // Clear before user Drop, so unwinding never leaves a live flag.
            unsafe { std::ptr::drop_in_place((*self.future.get()).as_mut_ptr()) };
        }
    }
}
/// Guard dropping the retained result and waiter after future retirement.
struct RetireState<'a, F: 'static, T: 'static, D: 'static>(
    /// Entry whose result and waiter the guard retires.
    &'a Entry<F, T, D>,
);
impl<F, T, D> Drop for RetireState<'_, F, T, D> {
    /// Move the result and waiter out of the lock before dropping them.
    fn drop(&mut self) {
        let payloads = {
            let mut state = lock(&self.0.state);
            (state.result.take(), state.waiter.take())
        };
        drop(payloads);
    }
}

/// Retire the future, result, and waiter in the destruction node's payload phase.
unsafe fn retire_entry<F: 'static, T: 'static, D: 'static>(node: NonNull<DestructionNode>) {
    // SAFETY: EntryOwner last-owner transfer installed this exact live entry.
    let entry = unsafe { &*DestructionNode::context(node).cast::<Entry<F, T, D>>() };
    let result = RetireState(entry);
    // SAFETY: no Work or observer remains; flag clears before user destruction.
    unsafe { entry.clear_future() };
    drop(result);
}
/// Retire the working set and graph origins after payload descendants finish.
unsafe fn retire_budget<F: 'static, T: 'static, D: 'static>(node: NonNull<DestructionNode>) {
    // SAFETY: payload and all nested prepared descendants finished; entry is
    // still retained, and no result observer or work owner can access it.
    let entry = unsafe { &*DestructionNode::context(node).cast::<Entry<F, T, D>>() };
    let (budget, origins) = {
        let mut state = lock(&entry.state);
        (state.budget.take(), state.graph_origins.take())
    };
    match origins {
        Some(origins) => origins.retire(budget),
        None => drop(budget),
    }
}
/// Return the unique entry owner, then release settlement holds in order.
unsafe fn release_entry<F: 'static, T: 'static, D: 'static>(node: NonNull<DestructionNode>) {
    // SAFETY: both payload/footer descendant trees have finished; consume the
    // unique queued owner once. Its pool storage may disappear during Drop.
    unsafe {
        let entry = &*DestructionNode::context(node).cast::<Entry<F, T, D>>();
        let (control, post_retirement, graph_retirement) = {
            let mut state = lock(&entry.state);
            (
                state.control.take(),
                state.post_retirement.take(),
                state.graph_retirement.take(),
            )
        };
        let owner = (*entry.retiring_owner.get()).assume_init_read();
        drop(owner);
        drop(control);
        // Real F/T/D payloads and both descendant phases, PLUS entry/control
        // return, precede a serving actor's final settlement notification.
        drop(post_retirement);
        drop(graph_retirement);
    }
}

// SharedSlot normally preserves initialized values between checkouts. This
// wrapper retires all operation payloads outside the pool metadata lock before
// returning the final slot, including on abandoned receivers and panic unwind.
/// Shared entry owner that schedules payload retirement when the last alias drops.
struct EntryOwner<F: 'static, T: 'static, D: 'static>(
    /// Manually transferred regional slot owner.
    ManuallyDrop<SharedSlot<'static, Entry<F, T, D>>>,
);
impl<F, T, D> EntryOwner<F, T, D> {
    /// Borrow the entry retained by this owner.
    fn entry(&self) -> &Entry<F, T, D> {
        &self.0
    }
    /// Retain the same regional entry, reporting ownership capacity refusal.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(ManuallyDrop::new(self.0.try_clone()?)))
    }
}
impl<F, T, D> Drop for EntryOwner<F, T, D> {
    /// Queue postorder retirement when releasing the last entry owner.
    fn drop(&mut self) {
        // SAFETY: Drop consumes the one live owner exactly once; no access to
        // self.0 follows this transfer, including on payload unwind.
        let owner = unsafe { ManuallyDrop::take(&mut self.0) };
        if let Some(slot) = owner.into_last() {
            // SAFETY: the unique last-owner slot has no Work/readers. Actual
            // constructors require Send futures/results/budgets; the queued
            // record retains that exact backing until postorder retirement.
            unsafe {
                let entry = &*slot;
                let node = NonNull::new_unchecked(entry.retirement.get());
                (*node.as_ptr()).set_context(std::ptr::from_ref(entry).cast_mut().cast());
                (*entry.retiring_owner.get()).write(slot);
                enqueue_prepared(node);
            }
        }
    }
}

/// Exclusive worker-side ownership removed from the queue while polling.
struct Work<F: 'static, T: 'static, D: 'static> {
    /// Shared entry owner containing the pinned future to poll.
    entry: EntryOwner<F, T, D>,
    /// Waker supplied to the operation's future.
    poll_waker: Waker,
    /// Waker retained until the worker installs its cancellation registration.
    cancellation_waker: Option<Waker>,
    /// Control slot queried by the worker and marked settled on completion.
    cancellation: PreparedCancellation,
    /// Execution lease kept through work retirement.
    execution: Option<PreparedExecutionLease>,
    /// Prepared backing for notification, worker retirement, and execution retirement diagnostics.
    diagnostics: (
        PreparedDiagnosticLease,
        PreparedDiagnosticLease,
        PreparedDiagnosticLease,
    ),
    /// Worker retirement notification part retained for graph execution.
    graph_retirement: Option<RetirementPart>,
}
/// Queue slot that stays reserved while its work is being polled.
struct QueueCell<F: 'static, T: 'static, D: 'static> {
    /// Whether a submission owns this slot, including during off-queue polling.
    occupied: bool,
    /// Work available to a poll worker when the signal indicates readiness.
    work: Option<Work<F, T, D>>,
}
/// Fixed-capacity queue and its shutdown accounting.
struct Queue<F: 'static, T: 'static, D: 'static> {
    /// All reusable queue slots admitted at startup.
    cells: FixedVector<'static, QueueCell<F, T, D>>,
    /// Index where the next round-robin search starts.
    next: usize,
    /// Index where the next free-cell search starts.
    free_cursor: usize,
    /// Count of currently occupied queue cells.
    occupied_count: usize,
    /// Whether the provider stopped accepting new reservations.
    stopped: bool,
    /// Outstanding accepted reservations that have yet to publish or roll back.
    preparing: usize,
    /// Count of jobs currently taken from their queue cells for polling.
    running: usize,
}
impl<F, T, D> Queue<F, T, D> {
    /// Report whether stop was requested and no preparing, running, or occupied work remains.
    const fn is_drained(&self) -> bool {
        self.stopped && self.preparing == 0 && self.running == 0 && self.occupied_count == 0
    }
}
/// Shared queue control and condition variable for provider workers.
struct Control<F: 'static, T: 'static, D: 'static> {
    /// Atomic mirror of `queue.stopped` for fast lock-free rejection in `reserve`.
    stopped: AtomicBool,
    /// Mutex serializing queue and shutdown state.
    queue: Mutex<Queue<F, T, D>>,
    /// Condition variable signaled after queue or shutdown transitions.
    changed: Condvar,
}
/// Acquire the mutex and recover the guard after poisoning.
fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}
/// Wait for a condition notification and reacquire the mutex even after poisoning.
fn wait<'a, T>(condvar: &Condvar, guard: MutexGuard<'a, T>) -> MutexGuard<'a, T> {
    condvar
        .wait(guard)
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Shutdown authority.
///
/// Dropping requests stop but never cancels or discards accepted work. `join`
/// is the synchronous owner boundary; use outside poll workers. Submission
/// handles do not have shutdown authority.
pub struct PreparedProvider<F: 'static, T: 'static, D: 'static> {
    /// Submission authority retained by the shutdown owner.
    handle: PreparedSubmitter<F, T, D>,
    /// Preallocated collection of running worker join handles.
    workers: FixedVector<'static, JoinHandle<()>>,
    /// Prepared buffer holding raw worker panic payloads.
    worker_panics: ProviderWorkerPanics,
}

/// Startup alone owns rollback through host-side unwinding. A running
/// provider's ordinary Drop remains a nonblocking stop request.
struct StartupRollback<'a, F: 'static, T: 'static, D: 'static> {
    /// Provider to join if startup fails while this guard is armed.
    provider: &'a mut PreparedProvider<F, T, D>,
    /// Whether dropping this guard still owes startup rollback.
    armed: bool,
}

impl<F, T, D> StartupRollback<'_, F, T, D> {
    /// Join already-started workers and return the collected panic payloads.
    fn fail(&mut self) -> ProviderWorkerPanics {
        self.provider.join();
        self.armed = false;
        ProviderWorkerPanics(self.provider.worker_panics.0.take())
    }

    /// Disarm startup rollback after the last worker starts successfully.
    fn finish(mut self) {
        self.armed = false;
    }
}

impl<F, T, D> Drop for StartupRollback<'_, F, T, D> {
    /// Join already-started workers if startup unwinds before the guard is disarmed.
    fn drop(&mut self) {
        if self.armed {
            self.provider.join();
        }
    }
}

/// Typed submission authority. No erased Box/Arc callback is constructed before
/// physical reservation. Sharing is explicit/fallible, without a new Clone rule.
pub struct PreparedSubmitter<F: 'static, T: 'static, D: 'static> {
    /// Regional control shared with the provider workers.
    control: SharedSlot<'static, Control<F, T, D>>,
    /// Pool of reusable operation entries.
    entries: SlotPool<'static, Entry<F, T, D>>,
    /// Pool backing operation cancellation and settlement state.
    cancellations: SlotPool<'static, CancelRecord>,
    /// Memory policy supplied to submissions and graph integration.
    policy: MemoryPolicy,
}

impl<F, T, D> PreparedProvider<F, T, D>
where
    F: Future<Output = T> + Send + 'static,
    T: Send + 'static,
    D: ProviderWorkingSet,
{
    /// Provision all region storage and start exactly the declared workers.
    /// Any partial startup is stopped and joined before returning an error.
    /// `PreparedMemory` determines the allocation policy; after sealing, this
    /// backend only reuses slots, even in bounded-allocation mode. No fallback
    /// to an ordinary provider or to native spawn occurs on refusal.
    ///
    /// # Errors
    /// Returns invalid-envelope or insufficient-worker refusal, actual regional preparation failure, or native worker startup failure.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
        native: ProviderNativeEnvelope,
    ) -> Result<Self, ProviderStartupError> {
        validate_provider_envelope::<D>(capacity, &native)?;
        Self::prepare_with_context(memory, region, capacity, native, PlainWorker)
    }
    /// Same physical backend, with an explicit provider-owned worker context.
    /// The context is installed on the worker thread, never carried as a guard
    /// from the submitting/polling thread.
    ///
    /// # Errors
    /// Returns invalid-envelope or insufficient-worker refusal, actual regional preparation failure, or native worker startup failure.
    #[allow(clippy::too_many_lines)]
    pub fn prepare_with_context<C: ProviderWorkerContext>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
        native: ProviderNativeEnvelope,
        context: C,
    ) -> Result<Self, ProviderStartupError> {
        validate_provider_envelope::<D>(capacity, &native)?;
        let cancellations = memory.slots(region, capacity, |_| {
            Ok(CancelRecord {
                requested: AtomicBool::new(false),
                settled: AtomicBool::new(false),
                worker: Mutex::new(None),
            })
        })?;
        let mut cells = FixedVector::prepare(memory.allocator(region)?, capacity)?;
        for _ in 0..capacity {
            cells.push_reserved(QueueCell {
                occupied: false,
                work: None,
            });
        }
        let mut cells = Some(cells);
        let controls = memory.slots(region, 1, |_| {
            Ok(Control {
                stopped: AtomicBool::new(false),
                queue: Mutex::new(Queue {
                    cells: cells.take().ok_or(MemoryError::NoSlot)?,
                    next: 0,
                    free_cursor: 0,
                    occupied_count: 0,
                    stopped: false,
                    preparing: 0,
                    running: 0,
                }),
                changed: Condvar::new(),
            })
        })?;
        let control = controls.checkout()?.share();
        let entries = memory.slots(region, capacity, |_| {
            initialize_provider_entry(memory, region, &control)
        })?;
        let mut provider = Self {
            handle: PreparedSubmitter {
                control,
                entries,
                cancellations,
                policy: memory.policy(),
            },
            workers: FixedVector::prepare(memory.allocator(region)?, native.workers)?,
            worker_panics: ProviderWorkerPanics(Some(FixedVector::prepare(
                memory.allocator(region)?,
                native.workers,
            )?)),
        };
        let mut handshake = StartupHandshake::prepare(memory, region)?;
        let mut rollback = StartupRollback {
            provider: &mut provider,
            armed: true,
        };
        for _ in 0..native.workers {
            let control = match rollback.provider.handle.control.try_clone() {
                Ok(control) => control,
                Err(error) => {
                    return Err(ProviderStartupError::DuringStartup(
                        error.into(),
                        rollback.fail(),
                    ));
                }
            };
            let context = match catch_unwind(AssertUnwindSafe(|| context.try_clone())) {
                Ok(Ok(context)) => context,
                Ok(Err(error)) => {
                    return Err(ProviderStartupError::DuringStartup(
                        error.into(),
                        rollback.fail(),
                    ));
                }
                Err(payload) => {
                    return Err(ProviderStartupError::Context(payload, rollback.fail()));
                }
            };
            let (startup, started) = match handshake.begin() {
                Ok(endpoints) => endpoints,
                Err(error) => {
                    return Err(ProviderStartupError::DuringStartup(
                        error.into(),
                        rollback.fail(),
                    ));
                }
            };
            match thread::Builder::new()
                .stack_size(native.stack_bytes)
                .spawn(move || worker_with_context(control, context, started))
            {
                Ok(worker) => rollback.provider.workers.push_reserved(worker),
                Err(error) => {
                    drop(startup);
                    return Err(ProviderStartupError::Thread(error, rollback.fail()));
                }
            }
            // The join handle was recorded before waiting. No submission
            // handle escapes before every worker context enters.
            match startup.receive() {
                StartupOutcome::Ready => {}
                StartupOutcome::ContextPanicked(payload) => {
                    return Err(ProviderStartupError::Context(payload, rollback.fail()));
                }
                StartupOutcome::Lost => {
                    return Err(ProviderStartupError::WorkerStartupLost(rollback.fail()));
                }
            }
        }
        // The original context is still host-owned and may unwind on Drop.
        // Join the recorded workers before unwinding past startup in that case.
        drop(context);
        rollback.finish();
        Ok(provider)
    }
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the existing owner cannot be retained.
    pub fn submitter(&self) -> Result<PreparedSubmitter<F, T, D>, MemoryError> {
        self.handle.try_clone()
    }
}
impl<F, T, D> PreparedProvider<F, T, D> {
    /// Concrete region payloads including the startup-only handshake and
    /// per-entry wake controls that can outlive the entry slab. Allocator
    /// headers/padding appear additionally in `MemoryUsage`; worker stacks,
    /// native controls and F/T/D pointees require their explicit contracts.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested backing cannot be represented.
    pub fn storage_bytes(capacity: usize, workers: usize) -> Result<Bytes, MemoryError> {
        /// Calculate checked backing bytes for a fixed-capacity array.
        fn array<T>(count: usize) -> Result<Bytes, MemoryError> {
            std::alloc::Layout::array::<T>(count)
                .map(|layout| Bytes::new(layout.size()))
                .map_err(|_| MemoryError::InvalidLayout)
        }
        let signals = Bytes::new(WakeSignal::<F, T, D>::LAYOUT.size()).checked_mul(capacity)?;
        SlotPool::<Entry<F, T, D>>::storage_bytes(capacity)?
            .checked_add(signals)?
            .checked_add(SlotPool::<CancelRecord>::storage_bytes(capacity)?)?
            .checked_add(SlotPool::<Control<F, T, D>>::storage_bytes(1)?)?
            .checked_add(StartupHandshake::storage_bytes()?)?
            .checked_add(array::<QueueCell<F, T, D>>(capacity)?)?
            .checked_add(array::<JoinHandle<()>>(workers)?)?
            .checked_add(array::<Box<dyn Any + Send>>(workers)?)
    }
    /// Close provider admission and wake workers so accepted work can drain.
    pub fn stop(&self) {
        {
            let mut queue = lock(&self.handle.control.queue);
            self.handle.control.stopped.store(true, Ordering::Release);
            queue.stopped = true;
        }
        self.handle.entries.close();
        self.handle.cancellations.close();
        self.handle.control.changed.notify_all();
    }
    /// Waits for accepted execution, not retained consumer output. Output leases
    /// can outlive shutdown and continue to retain their complete slot/budget.
    pub fn join(&mut self) {
        self.stop();
        while let Some(worker) = self.workers.pop() {
            if let Err(payload) = worker.join() {
                match &mut self.worker_panics.0 {
                    Some(failures) => failures.push_reserved(payload),
                    // Storage transfers into a startup error only after every
                    // handle was joined. Never silently lose a raw payload if
                    // that private ownership invariant is violated.
                    None => std::panic::resume_unwind(payload),
                }
            }
        }
    }
    /// Inspect raw worker/context failures after join. The owner retains all
    /// payloads until its own destruction; no diagnostic policy is selected.
    #[must_use]
    pub const fn worker_panics(&self) -> &ProviderWorkerPanics {
        &self.worker_panics
    }
}
impl<F, T, D> Drop for PreparedProvider<F, T, D> {
    /// Request stop while leaving accepted work to drain.
    fn drop(&mut self) {
        self.stop();
    }
}

/// A physical operation reservation acquired before capture/future construction.
/// Dropping it rolls back all owned resources. Stop rejects new reservations;
/// an accepted reservation can still hand off once, and shutdown waits for it.
/// Refusal is independent of the workflow's error type.
struct Preparation<F: 'static, T: 'static, D: 'static> {
    /// Queue control whose accepted-preparation count this guard owns.
    control: SharedSlot<'static, Control<F, T, D>>,
    /// Whether rollback must decrement the accepted-preparation count.
    armed: bool,
}
impl<F, T, D> Drop for Preparation<F, T, D> {
    /// Return the outstanding preparation to the shutdown accounting and notify waiters.
    fn drop(&mut self) {
        if self.armed {
            let drained = {
                let mut queue = lock(&self.control.queue);
                queue.preparing -= 1;
                queue.is_drained()
            };
            if drained {
                self.control.changed.notify_all();
            }
        }
    }
}
/// Three admitted diagnostic leases retained for provider execution failures.
pub(crate) type ProviderDiagnostics = (
    PreparedDiagnosticLease,
    PreparedDiagnosticLease,
    PreparedDiagnosticLease,
);
/// Accepted submission preparation owning all resources until queue handoff or rollback.
#[must_use = "accepted preparation must hand off or roll back before shutdown settles"]
pub struct PreparedSubmission<F: 'static, T: 'static, D: 'static> {
    /// Entry owner used to initialize the future and publish work.
    producer: EntryOwner<F, T, D>,
    /// Prepared signal converted into the future's polling waker.
    poll_wake: WakeSignal<F, T, D>,
    /// Prepared signal converted into the worker cancellation waker.
    cancellation_wake: WakeSignal<F, T, D>,
    /// Entry owner transferred to the receipt after queue handoff.
    receiver: EntryOwner<F, T, D>,
    /// Cancellation authority supplied during future construction.
    cancellation: PreparedCancellation,
    /// Cancellation authority transferred with the worker.
    worker_cancellation: PreparedCancellation,
    /// Cancellation authority transferred to the result receipt.
    receiver_cancellation: PreparedCancellation,
    /// Lease retained through worker execution and retirement.
    execution: Option<PreparedExecutionLease>,
    /// Worker retirement part to transfer when installing graph work.
    graph_retirement: Option<RetirementPart>,
    // Release accepted-preparation/drain ownership AFTER all rollback drops.
    /// Drain-accounting guard released after the other fields roll back.
    preparation: Preparation<F, T, D>,
}
impl<F, T, D> PreparedSubmitter<F, T, D> {
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the existing owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            control: self.control.try_clone()?,
            entries: self.entries.try_clone()?,
            cancellations: self.cancellations.try_clone()?,
            policy: self.policy,
        })
    }
    /// Explicit region allocation policy chosen by the supplied memory plan.
    /// This backend reuses its fixed typed records under either policy; bounded
    /// working-set allocations require a separate real lease before factories.
    #[must_use]
    pub const fn memory_policy(&self) -> MemoryPolicy {
        self.policy
    }
    #[must_use]
    /// Return the current count of accepted provider entries.
    pub fn active(&self) -> usize {
        self.entries.active()
    }
    ///
    /// # Errors
    /// Returns actual closed, busy, slot-capacity, or ownership refusal before native budget or factory callbacks run.
    pub fn reserve(&self) -> Result<PreparedSubmission<F, T, D>, ProviderRefusal> {
        let control = self.control.try_clone()?;
        if control.stopped.load(Ordering::Acquire) {
            return Err(ProviderRefusal::Closed);
        }
        let entry = self.entries.checkout()?;
        let poll_wake = entry.signal.try_clone()?;
        let cancellation_wake = entry.signal.try_clone()?;
        let cancellation = self.cancellations.checkout()?;
        cancellation.requested.store(false, Ordering::Release);
        cancellation.settled.store(false, Ordering::Release);
        *lock(&cancellation.worker) = None;
        let cancellation = PreparedCancellation {
            record: cancellation.share(),
        };
        let worker_cancellation = cancellation.try_clone()?;
        let receiver_cancellation = cancellation.try_clone()?;
        let control_cancellation = cancellation.try_clone()?;
        lock(&entry.state).control = Some(control_cancellation);
        let producer = EntryOwner(ManuallyDrop::new(entry.share()));
        let receiver = producer.try_clone()?;
        {
            let mut queue = lock(&control.queue);
            if queue.stopped {
                return Err(ProviderRefusal::Closed);
            }
            // Each preparation retains one distinct pool slot, so this count
            // cannot exceed the already representable configured capacity.
            queue.preparing += 1;
        }
        Ok(PreparedSubmission {
            preparation: Preparation {
                control,
                armed: true,
            },
            producer,
            poll_wake,
            cancellation_wake,
            receiver,
            cancellation,
            worker_cancellation,
            receiver_cancellation,
            execution: None,
            graph_retirement: None,
        })
    }
}
impl<F, T, D> PreparedSubmission<F, T, D> {
    /// Install the two arrival owners before the work can be published. The
    /// fence is separate from result settlement and retains neither entry.
    pub(crate) fn with_graph_retirement(
        mut self,
        retirement: GraphRetirementReservation,
    ) -> (Self, GraphRetirement) {
        let (observer, entry, worker) = retirement.into_parts();
        let previous = lock(&self.producer.entry().state)
            .graph_retirement
            .replace(entry);
        drop(previous);
        self.graph_retirement = Some(worker);
        (self, observer)
    }

    /// Native actor receipt-retirement companion. Unlike execution publication,
    /// this owner survives all F/T/D descendants and actual entry/control return.
    /// It is acquired/installed before constructing the accepted native Future.
    pub fn with_post_retirement_lease(self, lease: PreparedExecutionLease) -> Self {
        let previous = lock(&self.producer.entry().state)
            .post_retirement
            .replace(lease);
        drop(previous);
        self
    }
    /// Attach a physically reserved execution owner before constructing work.
    /// The worker releases it before final settlement and waiter notification.
    pub fn with_execution_lease(mut self, lease: PreparedExecutionLease) -> Self {
        let previous = self.execution.replace(lease);
        drop(previous);
        self
    }
}
impl<F, T, D> PreparedSubmission<F, T, D>
where
    F: Future<Output = T> + Send + 'static,
    T: Send + 'static,
    D: ProviderWorkingSet,
{
    /// Install graph ownership origins before publishing work or exposing result aliases.
    pub(crate) fn install_graph_origins(
        &self,
        origins: crate::internal::runtime::NativeGraphOrigins<D>,
    ) {
        // Fresh private submission, no Work/result aliases; installed once.
        lock(&self.producer.entry().state).graph_origins = Some(origins);
    }
    /// Private guard reserved before business factories. It never reads or
    /// extracts a result; it keeps D live through task-cell waiter operations
    /// even when another observer transfers the receipt concurrently.
    pub(crate) fn retain_graph_origin_preflight(
        &self,
    ) -> Result<PreparedProviderOutputLease<F, T, D>, MemoryError> {
        Ok(PreparedProviderOutputLease {
            owner: self.receiver.try_clone()?,
            settlement: self.receiver_cancellation.try_clone()?,
        })
    }
    /// Acquire the actual transitive working-set lease BEFORE constructing F.
    /// Both hooks are caller code under D's named native contract. A budget
    /// refusal runs no factory. No provider allocation occurs in this method.
    ///
    /// # Errors
    /// Returns the selected working-set error or actual provider submission refusal before the factory is accepted.
    pub fn submit<X>(
        self,
        budget: impl FnOnce() -> Result<ProviderBudget<D>, X>,
        factory: impl FnOnce(&D, PreparedCancellation) -> F,
    ) -> Result<PreparedReceipt<F, T, D>, PreparedSubmitError<X>> {
        let diagnostics =
            self.install_graph_budget(budget().map_err(PreparedSubmitError::WorkingSet)?);
        self.submit_graph(diagnostics, factory)
            .map_err(PreparedSubmitError::Refused)
    }
    /// The generated graph installs D during native preflight, before even the
    /// outer descriptor factory. Ordinary submit uses this same installation.
    pub(crate) fn install_graph_budget(&self, budget: ProviderBudget<D>) -> ProviderDiagnostics {
        let ProviderBudget {
            working_set,
            notification,
            worker_retirement,
            execution_retirement,
        } = budget;
        // Fresh unpublished reservation, called exactly once by either submit
        // or PreparedProviderConstruction. No prior D or public result aliases.
        lock(&self.producer.entry().state).budget = Some(working_set);
        (notification, worker_retirement, execution_retirement)
    }
    /// Construct the graph future with its installed working set and submit it to the provider queue.
    pub(crate) fn submit_graph(
        self,
        diagnostics: ProviderDiagnostics,
        factory: impl FnOnce(&D, PreparedCancellation) -> F,
    ) -> Result<PreparedReceipt<F, T, D>, ProviderRefusal> {
        let (notification, worker_retirement, execution_retirement) = diagnostics;
        let entry = self.producer.entry();
        let working_set = {
            let mut state = lock(&entry.state);
            match state.budget.as_mut() {
                Some(budget) => NonNull::from(budget),
                None => return Err(MemoryError::UnsupportedRunContract.into()),
            }
        };
        // SAFETY: the unpublished submission exclusively controls budget writes.
        // No metadata lock spans user code; the borrow ends with this call. If
        // construction unwinds, EntryOwner's payload/descendant/footer retirement
        // owns D, including partially constructed prepared captures queued by Drop.
        let future = factory(unsafe { working_set.as_ref() }, self.cancellation);
        // SAFETY: no Work/receipt has been published; this unique submission
        // initializes exactly F at its final region-owned address before pinning.
        unsafe {
            (*entry.future.get()).write(future);
        }
        entry.initialized.store(true, Ordering::Release);
        let Self {
            mut preparation,
            producer,
            poll_wake,
            cancellation_wake,
            receiver,
            worker_cancellation,
            receiver_cancellation,
            execution,
            graph_retirement,
            ..
        } = self;
        producer
            .entry()
            .signal
            .ready()
            .store(true, Ordering::Release);
        let work = Work {
            entry: producer,
            poll_waker: poll_wake.into_waker(),
            cancellation_waker: Some(cancellation_wake.into_waker()),
            cancellation: worker_cancellation,
            execution,
            graph_retirement,
            diagnostics: (notification, worker_retirement, execution_retirement),
        };
        let mut queue = lock(&preparation.control.queue);
        // Every pending/running/result operation owns a distinct entry; queue
        // capacity equals the entry pool. Thus an admitted entry has a cell.
        let len = queue.cells.len();
        let start = queue.free_cursor;
        let Some((index, cell)) = queue
            .cells
            .as_mut_slice()
            .split_at_mut_checked(start)
            .and_then(|(head, tail)| {
                tail.iter_mut()
                    .enumerate()
                    .map(|(offset, cell)| (start + offset, cell))
                    .chain(head.iter_mut().enumerate())
                    .find(|(_, cell)| !cell.occupied)
            })
        else {
            // No user drops while holding the provider queue mutex, even if an
            // internal capacity invariant is violated. Return a typed refusal.
            drop(queue);
            return Err(MemoryError::NoSlot.into());
        };
        cell.occupied = true;
        cell.work = Some(work);
        queue.free_cursor = if index + 1 == len { 0 } else { index + 1 };
        queue.occupied_count += 1;
        queue.preparing -= 1;
        preparation.armed = false;
        drop(queue);
        preparation.control.changed.notify_one();
        Ok(PreparedReceipt {
            owner: receiver,
            cancellation: receiver_cancellation,
        })
    }
}
#[derive(Debug)]
/// Submission rejection before execution ownership transfers to a worker.
pub enum PreparedSubmitError<X> {
    /// Provider admission or resource preparation was refused.
    Refused(
        /// Admission or resource-preparation refusal.
        ProviderRefusal,
    ),
    /// The application working-set factory returned its typed error.
    WorkingSet(
        /// Expected error returned by the working-set factory.
        X,
    ),
}

/// Caller ownership is separate from execution ownership. Drop requests
/// cooperative cancellation but the worker retains storage until actual return.
#[must_use = "dropping requests cancellation, not execution settlement"]
pub struct PreparedReceipt<F: 'static, T: 'static, D: 'static> {
    /// Entry retained for receipt settlement and result inspection.
    owner: EntryOwner<F, T, D>,
    /// Cancellation and settlement control retained independently of worker ownership.
    cancellation: PreparedCancellation,
}
impl<F, T, D> PreparedReceipt<F, T, D> {
    /// Retain published output without requesting cancellation when this view
    /// is dropped. This clones only prepared owner metadata, not T or D.
    ///
    /// # Errors
    /// Returns actual owner-limit refusal while retaining published output and its settlement token.
    pub fn retain_result(&self) -> Result<Option<PreparedOutput<F, T, D>>, MemoryError> {
        if lock(&self.owner.entry().state).result.is_none() {
            return Ok(None);
        }
        Ok(Some(PreparedOutput {
            owner: self.owner.try_clone()?,
            settlement: self.cancellation.try_clone()?,
        }))
    }
    /// Request cooperative cancellation without releasing worker-owned execution storage.
    pub fn request_cancel(&self) {
        self.cancellation.request();
    }
    #[must_use]
    /// Observe the receipt cancellation flag.
    pub fn is_cancel_requested(&self) -> bool {
        self.cancellation.is_requested()
    }
    /// Await publication without transferring the result out of its backing.
    /// Waker clone/drop obeys D's separately budgeted notification contract.
    pub async fn settled(&mut self) {
        std::future::poll_fn(|cx| {
            let state = lock(&self.owner.entry().state);
            if state.result.is_some() {
                return Poll::Ready(());
            }
            if state
                .waiter
                .as_ref()
                .is_some_and(|w| w.will_wake(cx.waker()))
            {
                return Poll::Pending;
            }
            drop(state);
            // Caller Waker operations can allocate/panic/reenter under the
            // selected native contract, never under provider metadata locks.
            let waiter = cx.waker().clone();
            let mut state = lock(&self.owner.entry().state);
            if state.result.is_some() {
                drop(state);
                drop(waiter);
                return Poll::Ready(());
            }
            let previous = state.waiter.replace(waiter);
            drop(state);
            drop(previous);
            Poll::Pending
        })
        .await;
    }
    /// Actual execution/queue retirement, not merely result publication. Shares
    /// the receipt's single waiter; callers must not poll two observations at once.
    /// Native serving/drain companion: wait for real execution and queue
    /// retirement, not merely publication. Uses this receipt's one waiter and
    /// retains its actual output/working-set owner until the caller drops it.
    pub fn poll_execution_settled(&mut self, cx: &mut Context<'_>) -> Poll<()> {
        self.poll_final(cx)
    }
    /// Poll final worker settlement and refresh the receipt's waiter while execution remains active.
    pub(crate) fn poll_final(&self, cx: &Context<'_>) -> Poll<()> {
        let state = lock(&self.owner.entry().state);
        if self.cancellation.record.settled.load(Ordering::Acquire) {
            return Poll::Ready(());
        }
        if state
            .waiter
            .as_ref()
            .is_some_and(|w| w.will_wake(cx.waker()))
        {
            return Poll::Pending;
        }
        drop(state);
        let waiter = cx.waker().clone();
        let mut state = lock(&self.owner.entry().state);
        if self.cancellation.record.settled.load(Ordering::Acquire) {
            drop(state);
            drop(waiter);
            return Poll::Ready(());
        }
        let old = state.waiter.replace(waiter);
        drop(state);
        drop(old);
        Poll::Pending
    }
    /// # Safety
    /// Only graph-private task storage may call this after `poll_final` Ready,
    /// without ever exposing/cloning a public result observer. Worker result
    /// writes have ended before the final flag; its remaining owner only wakes
    /// and retires metadata. No public receipt/result alias may access T.
    pub(crate) unsafe fn into_owned_for_graph(self) -> PreparedOwnedProviderResult<F, T, D> {
        let this = ManuallyDrop::new(self);
        // SAFETY: consume the sole graph observer exactly once, avoiding caller
        // Drop cancellation after settlement; no later access to this follows.
        unsafe {
            PreparedOwnedProviderResult {
                lease: PreparedProviderOutputLease {
                    owner: std::ptr::read(&raw const this.owner),
                    settlement: std::ptr::read(&raw const this.cancellation),
                },
            }
        }
    }
    /// Nonblocking observation; result never moves out of its leased backing.
    #[must_use]
    pub fn result(&self) -> Option<ProviderResult<'_, T, D>> {
        let state = lock(&self.owner.entry().state);
        if state.result.is_some() {
            Some(ProviderResult { state })
        } else {
            None
        }
    }
}
impl<F, T, D> Drop for PreparedReceipt<F, T, D> {
    /// Request cooperative cancellation when the receipt is abandoned.
    fn drop(&mut self) {
        self.request_cancel();
    }
}
/// Independently retained consumer of already-published output. The final
/// consumer releases the payload and its working-set budget together.
#[must_use = "retains output backing until its final consumer drops"]
pub struct PreparedOutput<F: 'static, T: 'static, D: 'static> {
    /// Entry retaining results and working-set ownership.
    owner: EntryOwner<F, T, D>,
    /// Prepared control used to identify final worker settlement.
    settlement: PreparedCancellation,
}
impl<F, T, D> PreparedOutput<F, T, D> {
    ///
    /// # Errors
    /// Returns actual owner-limit refusal while retaining both provider output and its settlement token.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            settlement: self.settlement.try_clone()?,
        })
    }
    #[must_use]
    /// Borrow the provider settlement while retaining its entry and working-set budget.
    pub fn result(&self) -> ProviderResult<'_, T, D> {
        ProviderResult {
            state: lock(&self.owner.entry().state),
        }
    }
}

/// Physical provider result/budget owner used only by checked output transfer.
/// No public operation separates this owner from an extracted settlement.
pub struct PreparedProviderOutputLease<F: 'static, T: 'static, D: 'static> {
    /// Entry owner keeping the actual result backing and working set alive.
    owner: EntryOwner<F, T, D>,
    /// Cancellation control retained with the output entry.
    settlement: PreparedCancellation,
}
/// Exclusive finally-settled result view; the settlement stays in its actual
/// provider entry rather than being exposed as a bare owned T.
pub struct PreparedOwnedProviderResult<F: 'static, T: 'static, D: 'static> {
    /// Exclusive owner through which the settled result can be transferred.
    lease: PreparedProviderOutputLease<F, T, D>,
}
impl<F, T, D> PreparedOutput<F, T, D> {
    /// Nonblocking/recoverable exclusive-view admission after final worker
    /// settlement. No T is moved, cloned, or mutated through another observer.
    ///
    /// # Errors
    /// Returns the original recoverable output if worker settlement is incomplete, output ownership is shared, or no result is present.
    pub fn try_take(self) -> Result<PreparedOwnedProviderResult<F, T, D>, Self> {
        if !self.settlement.record.settled.load(Ordering::Acquire) || !self.owner.0.is_unique() {
            return Err(self);
        }
        if lock(&self.owner.entry().state).result.is_none() {
            return Err(self);
        }
        Ok(PreparedOwnedProviderResult {
            lease: PreparedProviderOutputLease {
                owner: self.owner,
                settlement: self.settlement,
            },
        })
    }
}
impl<F, T, D> PreparedProviderOutputLease<F, T, D> {
    /// Borrow the settlement under its original provider entry gate.
    #[must_use]
    pub fn result(&self) -> ProviderResult<'_, T, D> {
        ProviderResult {
            state: lock(&self.owner.entry().state),
        }
    }
}
/// Result of attaching an exclusive provider result to prepared output ownership.
/// On refusal the original result owner is returned with the memory error.
pub type PreparedProviderTransfer<F, T, D, A, E> = Result<
    crate::PreparedOutputOwnerView<PreparedProviderOutputLease<F, T, D>, A, E>,
    (MemoryError, PreparedOwnedProviderResult<F, T, D>),
>;
impl<F: Send, T: Send, D: Send> PreparedOwnedProviderResult<F, T, D> {
    #[must_use]
    /// Borrow the exclusively retained result through its original provider entry gate.
    pub fn settlement(&self) -> ProviderResult<'_, T, D> {
        self.lease.result()
    }
    /// Transfer the actual entry/D into a pre-reserved origin cell and return
    /// its pre-admitted output consumer. Only borrowed result access is exposed;
    /// neither concurrent output Drop nor context closure can detach its budget.
    ///
    /// # Errors
    /// Returns the actual attachment refusal together with this original exclusive result owner.
    pub fn transfer<A: Send + 'static, E: Send + 'static>(
        self,
        reservation: crate::PreparedOutputOwnerReservation<
            PreparedProviderOutputLease<F, T, D>,
            A,
            E,
        >,
    ) -> PreparedProviderTransfer<F, T, D, A, E> {
        match reservation.attach_retained(self.lease) {
            Ok(view) => Ok(view),
            Err((error, lease)) => Err((error, Self { lease })),
        }
    }
}

impl<F: Send, A: Send, D: Send> PreparedOwnedProviderResult<F, A, D> {
    /// Only the sealed provider-result graph operation calls this: its admission
    /// pre-holds the transfer cell/consumer and its Finish is supplied by the SAME
    /// live `PreparedInvocation` drive. This affine result was finally settled and
    /// uniquely checked by `try_take`; no public operation clones/removes its value.
    /// Install actual entry/D before moving non-Clone A into the private Finish.
    /// The temporary consumer spans publication and is then dropped, never stored
    /// as an internal same-root consumer inside the outcome or origin record.
    pub(crate) fn handoff<V: Send + 'static, E: Send + 'static>(
        self,
        reservation: crate::PreparedOutputOwnerReservation<
            PreparedProviderOutputLease<F, A, D>,
            V,
            E,
        >,
        context: &crate::PreparedRunContext<V, E>,
        panic: Option<crate::PreparedPanicReservation>,
        finish: crate::internal::runtime::Finish<A, E>,
    ) -> crate::internal::runtime::Step {
        let authority = reservation.install_for_invocation(self.lease);
        let settlement = lock(&authority.owner.entry().state).result.take();
        let outcome = match settlement {
            Some(ProviderSettlement::Returned(value)) => crate::Exit::Success(value),
            // Same native graph panic-to-Die boundary as existing native leaves;
            // diagnostic allocation remains its explicit unresolved contract.
            Some(ProviderSettlement::Panicked(payload)) => {
                crate::Exit::Die(crate::internal::runtime::panic_defect(panic, payload))
            }
            None => crate::Exit::Die(crate::Defect::from(
                crate::LibraryDefect::MissingInterpreterOutcome,
            )),
        };
        let next = finish
            .call(context.publish(outcome))
            .unwrap_or(crate::internal::runtime::Step::Done);
        drop(authority);
        next
    }
}

impl<F: Send, A: Send, E: Send, D: Send> PreparedOwnedProviderResult<F, crate::Exit<A, E>, D> {
    /// Report whether the native graph result was lost or replaced by a panic.
    pub(crate) fn graph_driver_lost(&self) -> bool {
        match lock(&self.lease.owner.entry().state).result.as_ref() {
            Some(ProviderSettlement::Returned(_)) => false,
            Some(ProviderSettlement::Panicked(_)) | None => true,
        }
    }

    /// Extract the settlement and release this consumer instead of attaching
    /// it to the graph output. The graph must observe both retirement parties
    /// before using the settlement to continue or rearm.
    ///
    /// # Safety
    /// The result and any effects of this operation must not export backing
    /// whose lifetime depends on the provider entry or its working set.
    pub(crate) unsafe fn take_retiring_exit(
        self,
        panic: Option<crate::PreparedPanicReservation>,
    ) -> crate::Exit<A, E> {
        let settlement = lock(&self.lease.owner.entry().state).result.take();
        let outcome = match settlement {
            Some(ProviderSettlement::Returned(exit)) => exit,
            Some(ProviderSettlement::Panicked(payload)) => {
                crate::Exit::Die(crate::internal::runtime::panic_defect(panic, payload))
            }
            None => crate::Exit::Die(crate::Defect::from(
                crate::LibraryDefect::MissingInterpreterOutcome,
            )),
        };
        let PreparedProviderOutputLease { owner, settlement } = self.lease;
        // The entry's own control hold covers teardown. Do not let this
        // consumer's cancellation alias outlive the entry-side arrival.
        drop(settlement);
        drop(owner);
        outcome
    }

    /// Move the settled exit through graph continuation while attaching its provider output ownership.
    pub(crate) fn handoff_exit<V: Send + 'static>(
        self,
        reservation: crate::PreparedOutputOwnerReservation<
            PreparedProviderOutputLease<F, crate::Exit<A, E>, D>,
            V,
            E,
        >,
        context: &crate::PreparedRunContext<V, E>,
        panic: Option<crate::PreparedPanicReservation>,
        finish: crate::internal::runtime::Finish<A, E>,
    ) -> crate::internal::runtime::Step {
        let authority = reservation.install_for_invocation(self.lease);
        let settlement = lock(&authority.owner.entry().state).result.take();
        let outcome = match settlement {
            Some(ProviderSettlement::Returned(exit)) => exit,
            Some(ProviderSettlement::Panicked(payload)) => {
                crate::Exit::Die(crate::internal::runtime::panic_defect(panic, payload))
            }
            None => crate::Exit::Die(crate::Defect::from(
                crate::LibraryDefect::MissingInterpreterOutcome,
            )),
        };
        let next = finish
            .call(context.publish(outcome))
            .unwrap_or(crate::internal::runtime::Step::Done);
        drop(authority);
        next
    }
}

/// Borrow of immutable result backing. Owned sharing retains the same entry;
/// result payloads themselves need not implement Clone or Sync.
pub struct ProviderResult<'a, T, D> {
    /// Mutex guard lending access to the published settlement.
    state: MutexGuard<'a, State<T, D>>,
}
impl<T, D> ProviderResult<'_, T, D> {
    #[must_use]
    /// Borrow the terminal result when it has been published into the entry.
    pub fn settlement(&self) -> Option<&ProviderSettlement<T>> {
        self.state.result.as_ref()
    }
}

// One polling actor owns this guard. Ready/panic drops F at its stable address;
// Pending disarms retirement so another worker can poll the same pinned cell.
/// Guard that drops a finished future at its pinned address.
struct PollFuture<'a, F: 'static, T: 'static, D: 'static> {
    /// Entry whose future is exclusively owned by the current polling worker.
    entry: &'a Entry<F, T, D>,
    /// Whether a pending poll keeps the future live for another worker.
    pending: bool,
}
impl<F, T, D> Drop for PollFuture<'_, F, T, D> {
    /// Clear the future unless the worker will return it to the queue for another poll.
    fn drop(&mut self) {
        if !self.pending {
            // SAFETY: the caller owns the one Work removed from its queue cell.
            unsafe { self.entry.clear_future() };
        }
    }
}
/// Prepare an empty provider entry, its retirement node, and its wake signal.
fn initialize_provider_entry<F, T, D>(
    memory: &PreparedMemory<'static>,
    region: RegionId,
    control: &SharedSlot<'static, Control<F, T, D>>,
) -> Result<Entry<F, T, D>, MemoryError>
where
    F: Future<Output = T> + Send + 'static,
    T: Send + 'static,
    D: ProviderWorkingSet,
{
    Ok(Entry {
        state: Mutex::new(State {
            result: None,
            budget: None,
            graph_origins: None,
            waiter: None,
            control: None,
            post_retirement: None,
            graph_retirement: None,
        }),
        future: UnsafeCell::new(MaybeUninit::uninit()),
        initialized: AtomicBool::new(false),
        retirement: UnsafeCell::new(DestructionNode::new(
            retire_entry::<F, T, D>,
            retire_budget::<F, T, D>,
            release_entry::<F, T, D>,
        )),
        retiring_owner: UnsafeCell::new(MaybeUninit::uninit()),
        signal: WakeSignal::prepare(memory, region, control.try_clone()?)?,
    })
}

/// Validate queue capacity, worker count, stack size, and named startup contracts.
fn validate_provider_envelope<D: ProviderWorkingSet>(
    capacity: usize,
    native: &ProviderNativeEnvelope,
) -> Result<(), ProviderStartupError> {
    if capacity == 0
        || native.workers == 0
        || native.stack_bytes == 0
        || isize::try_from(native.stack_bytes).is_err()
        || native.contract.is_empty()
        || D::CONTRACT.is_empty()
    {
        return Err(ProviderStartupError::Reservation(
            ProviderRefusal::InvalidEnvelope,
        ));
    }
    Ok(())
}

/// Enter the worker context, report startup, and service the queue with ordered teardown.
fn worker_with_context<F, T, D, C>(
    control: SharedSlot<'static, Control<F, T, D>>,
    context: C,
    started: startup::Publisher,
) where
    F: Future<Output = T> + Send + 'static,
    T: Send + 'static,
    D: ProviderWorkingSet,
    C: ProviderWorkerContext,
{
    let mut failures = crate::defect::CleanupUnwinds::new();
    let remaining_control = match catch_unwind(AssertUnwindSafe(|| context.enter())) {
        Ok(guard) => {
            let mut worker_started = false;
            failures.capture(|| {
                if started.publish(StartupOutcome::Ready) {
                    worker_started = true;
                    worker(&control);
                }
            });
            // A running worker owned this control inside its
            // action scope, before the entry guard retired.
            let remaining_control = if worker_started {
                failures.capture(move || drop(control));
                None
            } else {
                Some(control)
            };
            failures.capture(move || drop(guard));
            remaining_control
        }
        Err(payload) => {
            failures.capture(move || {
                let _ = started.publish(StartupOutcome::ContextPanicked(payload));
            });
            Some(control)
        }
    };
    // The guard's borrow ended with the entry match. Failed
    // startup retains the original control through context
    // teardown; a running worker already retired its owner.
    failures.capture(move || drop(context));
    failures.capture(move || drop(remaining_control));
    failures.finish();
}

/// Poll the pinned future exclusively and capture panics before returning the work result.
fn poll_prepared_work<F, T, D>(work: &mut Work<F, T, D>) -> std::thread::Result<Poll<T>>
where
    F: Future<Output = T> + Send + 'static,
    T: Send + 'static,
    D: ProviderWorkingSet,
{
    catch_unwind(AssertUnwindSafe(|| {
        let entry = work.entry.entry();
        let mut retirement = PollFuture {
            entry,
            pending: false,
        };
        // Both owners were checked before constructing or publishing F.
        // Install the owned cancellation registration once, without cloning.
        if let Some(waker) = work.cancellation_waker.take() {
            let requested = {
                let mut registration = lock(&work.cancellation.record.worker);
                *registration = Some(waker);
                let requested = work.cancellation.record.requested.load(Ordering::Acquire);
                drop(registration);
                requested
            };
            // A request before registration could only set its sticky bit.
            // Replay it once after releasing the gate, so a Pending first
            // poll cannot lose cancellation. Later requests see the waker.
            if requested {
                work.poll_waker.wake_by_ref();
            }
        }
        let waker = &work.poll_waker;
        // SAFETY: this worker exclusively owns Work outside the queue. F was
        // initialized once before publication; no mutable/pinned reference
        // to it can exist on any other thread. Cell address never changes.
        let future = unsafe { Pin::new_unchecked((&mut *entry.future.get()).assume_init_mut()) };
        let result = future.poll(&mut Context::from_waker(waker));
        retirement.pending = result.is_pending();
        drop(retirement);
        result
    }))
}

/// Take the next ready cell in round-robin order, waiting until work becomes ready or shutdown drains.
fn next_provider_work<F, T, D>(
    control: &SharedSlot<'static, Control<F, T, D>>,
) -> Option<(usize, Work<F, T, D>)>
where
    F: Future<Output = T> + Send + 'static,
    T: Send + 'static,
    D: ProviderWorkingSet,
{
    {
        let mut queue = lock(&control.queue);
        loop {
            let len = queue.cells.len();
            let next = queue.next;
            let cells = queue.cells.as_slice();
            let chosen = cells
                .iter()
                .enumerate()
                .skip(next)
                .chain(cells.iter().enumerate().take(next))
                .find_map(|(index, cell)| {
                    cell.work
                        .as_ref()
                        .filter(|work| work.entry.entry().signal.ready().load(Ordering::Acquire))
                        .map(|_| index)
                });
            let chosen = chosen.and_then(|index| {
                queue
                    .cells
                    .as_mut_slice()
                    .get_mut(index)
                    .and_then(|cell| cell.work.take().map(|work| (index, work)))
            });
            if let Some((index, work)) = chosen {
                work.entry
                    .entry()
                    .signal
                    .ready()
                    .swap(false, Ordering::AcqRel);
                queue.next = if index + 1 == len { 0 } else { index + 1 };
                queue.running += 1;
                return Some((index, work));
            }
            if queue.is_drained() {
                return None;
            }
            queue = wait(&control.changed, queue);
        }
    }
}

/// Poll accepted work, requeue pending futures, and publish terminal settlements.
fn worker<F, T, D>(control: &SharedSlot<'static, Control<F, T, D>>)
where
    F: Future<Output = T> + Send + 'static,
    T: Send + 'static,
    D: ProviderWorkingSet,
{
    loop {
        let Some((index, mut work)) = next_provider_work(control) else {
            return;
        };
        let result = poll_prepared_work(&mut work);
        let result = match result {
            Ok(Poll::Pending) => {
                let (ready, stopped) = {
                    let mut queue = lock(&control.queue);
                    let ready = work.entry.entry().signal.ready().load(Ordering::Acquire);
                    // SAFETY: index came from this fixed vector's enumeration.
                    // Its length is immutable, control retains its backing, and no
                    // other producer can claim this occupied polling cell.
                    unsafe { queue.cells.as_mut_slice().get_unchecked_mut(index) }.work =
                        Some(work);
                    queue.running -= 1;
                    (ready, queue.stopped)
                };
                if ready {
                    if stopped {
                        control.changed.notify_all();
                    } else {
                        control.changed.notify_one();
                    }
                }
                continue;
            }
            Ok(Poll::Ready(value)) => ProviderSettlement::Returned(value),
            Err(payload) => ProviderSettlement::Panicked(payload),
        };
        let Work {
            entry,
            poll_waker: _poll_waker,
            cancellation_waker: _cancellation_waker,
            execution,
            diagnostics,
            cancellation,
            graph_retirement,
        } = work;
        {
            let mut state = lock(&entry.entry().state);
            *lock(&cancellation.record.worker) = None;
            state.result = Some(result);
        }
        // All failure delivery owners were physically admitted before captures.
        // Delivery transfers raw payload and actual event ownership; it does not
        // allocate/copy a Defect or choose a diagnostic saturation/loss policy.
        let (notification, retirement, execution_retirement) = diagnostics;
        match catch_unwind(AssertUnwindSafe(|| drop(execution))) {
            Ok(()) => drop(execution_retirement),
            Err(payload) => {
                execution_retirement.report(ProviderDiagnosticSite::ExecutionRetirement, payload);
            }
        }
        let drained = {
            let mut queue = lock(&control.queue);
            // SAFETY: same immutable-length, worker-owned cell proof as on
            // Pending; completion releases the exact cell selected above.
            unsafe { queue.cells.as_mut_slice().get_unchecked_mut(index) }.occupied = false;
            queue.occupied_count -= 1;
            queue.running -= 1;
            queue.is_drained()
        };
        // Published results can precede native execution/queue retirement. Only
        // this final boundary enables once-only output transfer; consumer drop
        // or an earlier result notification cannot manufacture settlement.
        let waiter = {
            let mut state = lock(&entry.entry().state);
            cancellation.record.settled.store(true, Ordering::Release);
            state.waiter.take()
        };
        match catch_unwind(AssertUnwindSafe(|| {
            if let Some(waiter) = waiter {
                waiter.wake();
            }
        })) {
            Ok(()) => drop(notification),
            Err(payload) => notification.report(ProviderDiagnosticSite::Notification, payload),
        }
        match catch_unwind(AssertUnwindSafe(|| drop(entry))) {
            Ok(()) => drop(retirement),
            Err(payload) => retirement.report(ProviderDiagnosticSite::WorkerRetirement, payload),
        }

        if drained {
            control.changed.notify_all();
        }
        // Opt-in observers must wait for worker-side resources as well as
        // entry retirement. Ordinary result settlement above is unchanged.
        drop(cancellation);
        drop(graph_retirement);
    }
}
