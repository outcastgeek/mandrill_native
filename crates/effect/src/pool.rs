//! Scoped resource pooling, leases, and shutdown.

use crate::cancellation::{LoaderCancellation, PreparedCancellationBank};
use crate::effect_uninterruptible;
use crate::execution::PreparedTaskCompletion;
use crate::internal::gate::{Gate, GateError};
use crate::internal::notification::notify_all;
use crate::internal::outcome;
use crate::internal::runtime::{
    self, Context, Finish, ParallelContextReservation, PreparedNestedReservation, Step,
};
use crate::internal::runtime_storage::{ReservedOnce, ReservedOnceReservation};
use crate::internal::work_list::WorkList;
use crate::memory::prepared_notification;
use crate::memory::{
    Bytes, FixedVector, FramePool, FrameVacancy, MemoryError, PreparedMemory, PreparedUnitFuture,
    RegionId, SharedSlot, SlotLease, SlotPool,
};
use crate::scope::Registered;
use crate::{
    Cancellation, CleanupFailures, Clock, Defect, Effect, Exit, HasClock, LibraryDefect,
    PreparedCleanupAccumulator, PreparedCleanupConfig, PreparedCleanupPool, Scope,
};
use crate::{PreparedGate, PreparedSemaphoreError, PreparedSemaphorePermit, SemaphoreError};
use event_listener::Event;
use futures_util::{
    FutureExt,
    future::{Either, poll_fn, select},
    task::AtomicWaker,
};
use std::collections::VecDeque;
use std::future::Future;
use std::num::NonZeroUsize;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex, RwLock, Weak};
use std::task::Poll;
use std::time::Duration;

/// Typed resource-creation callback dispatched through the existing interpreter.
type Create<T, E> = Arc<dyn Fn(&Context, Finish<T, E>) -> Step + Send + Sync>;
/// Typed callback validating a retained resource entry with caller-selected execution controls.
type Validate<T, E> = Arc<dyn Fn(&EntryRef<T, E>, &Context, Finish<bool, E>) -> Step + Send + Sync>;
/// Typed exactly-once disposal callback consuming the owned resource value.
type Dispose<T, E> = Arc<dyn Fn(T, Context, Finish<(), E>) -> Step + Send + Sync>;
/// Optional pre-held nested terminal evaluation reservation for prepared execution.
type Evaluation<A, E> = Option<PreparedNestedReservation<A, E>>;
/// Optional independent cleanup-failure buffer reserved before business execution.
type CleanupReservation<E> = Option<CleanupFailures<E>>;
/// Selected reusable entry or new slot, complete lease controls, and two cleanup buffers.
type LeaseSelection<T, E> = (
    Result<(EntryRef<T, E>, Evaluation<bool, E>), Slot<T, E>>,
    LeaseReservation<T, E>,
    [CleanupReservation<E>; 2],
);
/// Continue with a selected lease admission or terminate with its preserved outcome.
type LeaseSelectionFlow<T, E> =
    std::ops::ControlFlow<Exit<LeaseClaim<T, E>, E>, Option<LeaseSelection<T, E>>>;

/// Detached FIFO idle entries paired with canonical shutdown cleanup storage.
type ShutdownIdle<T, E> = (IdleQueue<EntryRef<T, E>>, CleanupReservation<E>);
/// Population admission failure distinguishing closed owner, invalid target, cancellation, and physical refusal.
enum PopulationRefusalKind {
    /// Canonical shutdown/return settled or requested target violates the pool's configured capacity bound.
    Defect(/** Exact pool library defect rejecting population admission. */ LibraryDefect),
    /// Cancellation or interrupted admission preserved without fabricating an application error.
    Interrupted,
    /// Original physical admission refusal retained before population dispatch.
    Memory(/** Exact physical admission refusal reason. */ MemoryError),
}
/// Population refusal retaining already-acquired cleanup buffers for rollback.
struct PopulationRefusal<E> {
    /// Distinct closed, interrupted, or memory-refusal reason selected before population dispatch.
    kind: PopulationRefusalKind,
    /// Pre-admitted cleanup failure storage retained across the protected operation.
    cleanup: Option<[CleanupReservation<E>; 2]>,
}
/// Admitted cleanup-buffer pair or a population refusal retaining rollback ownership.
type PopulationAdmission<E> =
    std::ops::ControlFlow<PopulationRefusal<E>, [CleanupReservation<E>; 2]>;

/// Primary-aware cleanup accumulation over ordinary or pre-reserved failure storage.
enum PoolCleanup<A, E: Send + 'static> {
    /// Ordinary ownership/storage preserving its existing allocation and lifecycle semantics.
    Ordinary(
        /** Complete retained outcome preserving primary and cleanup failure channels. */
        Exit<A, E>,
    ),
    /// Counted caller-provisioned storage retaining the same physical generation through its final owner.
    Prepared(
        /** Pre-reserved failure accumulator retaining the original primary outcome. */
        PreparedCleanupAccumulator<A, E>,
    ),
}
impl<A, E: Send + 'static> PoolCleanup<A, E> {
    /// Initializes the selected ownership or state adapter from its supplied inputs.
    fn new(primary: Exit<A, E>, reserve: CleanupReservation<E>) -> Self {
        match reserve {
            Some(reserve) => {
                Self::Prepared(PreparedCleanupAccumulator::from_reserved(primary, reserve))
            }
            None => Self::Ordinary(primary),
        }
    }

    /// Appends cleanup through ordinary or reserved accumulation while preserving the original primary result.
    fn append(self, cleanup: Exit<(), E>) -> Self {
        match self {
            Self::Ordinary(primary) => Self::Ordinary(outcome::append_cleanup(primary, cleanup)),
            Self::Prepared(mut accumulator) => {
                accumulator.append_cleanup(cleanup);
                Self::Prepared(accumulator)
            }
        }
    }

    /// Returns the complete accumulated result after the retained cleanup work has been appended.
    fn finish(self) -> Exit<A, E> {
        match self {
            Self::Ordinary(outcome) => outcome,
            Self::Prepared(accumulator) => accumulator.finish(),
        }
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// Explicit resource bounds for pool.
pub enum PoolCapacity {
    /// No explicit capacity bound is imposed.
    Unbounded,
    /// The supplied positive capacity bound is enforced. Contains `NonZeroUsize`.
    Bounded(/** Strictly positive selected resource or retention bound. */ NonZeroUsize),
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// The status reported when a pool lease or owner reaches its end boundary.
pub enum PoolEndStatus {
    /// Cleanup settled without a retained failure.
    Clean,
    /// The operation completed with a failure.
    Failed,
}
/// Typed state used by pool.
///
/// # Type parameters
/// - `T`: Value or item type. Bound or type: `Send + Sync + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct State<T: Send + Sync + 'static, E: Send + 'static> {
    /// Whether admission has been closed independently of accepted work still settling.
    closed: bool,
    /// Physical resource count including active, idle, and still-retained retiring entries.
    resources: usize,
    /// Selected retention or physical-admission policy for this owner.
    capacity: PoolCapacity,
    /// FIFO entries available for reuse by the next admitted acquisition.
    idle: IdleQueue<EntryRef<T, E>>,
    /// Detached idle entries owned by canonical shutdown until their disposal settles.
    shutdown_queue: Option<IdleQueue<EntryRef<T, E>>>,
    /// Retained loss/cleanup diagnostic records awaiting their designated observation.
    diagnostics: Option<WorkList<PoolDiagnostic>>,
    /// Independent reserved accumulator for pool shutdown cleanup failures.
    shutdown_cleanup: CleanupReservation<E>,
    /// Canonical shutdown state or independently held shutdown storage for this owner.
    shutdown: Shutdown<E>,
    /// Registry owners retaining accepted population work through task settlement and observation.
    population: WorkList<PopulationJob<E>>,
}
impl<T: Send + Sync + 'static, E: Send + 'static> State<T, E> {
    /// Validates the requested idle population target against the pool's selected resource bound.
    const fn population_target(&self, target: usize) -> Result<usize, LibraryDefect> {
        match self.capacity {
            PoolCapacity::Unbounded => Ok(target),
            PoolCapacity::Bounded(limit) if target <= limit.get() => Ok(target),
            PoolCapacity::Bounded(_) => Err(LibraryDefect::PoolCapacityExceeded),
        }
    }
}
/// Variants of shutdown used by pool.
///
/// # Type parameters
/// - `E`: Domain-error type.
enum Shutdown<E> {
    /// New operations may still be admitted and no canonical shutdown has claimed execution.
    Open,
    /// Canonical shutdown/return is running and concurrent callers must join its settlement.
    Closing,
    /// Canonical shutdown/return settled; optional retained outcome is available to its designated consumer.
    Closed(
        /** Complete retained outcome preserving primary and cleanup failure channels. */
        Option<Exit<(), E>>,
    ),
}
/// Typed inner used by pool.
///
/// # Type parameters
/// - `T`: Value or item type. Bound or type: `Send + Sync + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct Inner<T: Send + Sync + 'static, E: Send + 'static> {
    /// Mutex-protected lifecycle state shared by publication and observation.
    state: Mutex<State<T, E>>,
    /// Notification source used after lifecycle or capacity predicates change.
    changed: PoolSignal,
    /// Notification source dedicated to canonical shutdown status changes.
    shutdown_changed: PoolSignal,
    /// Private FIFO gate serializing resource selection and bounded creation admission.
    acquiring: AcquisitionGate<E>,
    /// Optional caller-funded resource, lease, population, cancellation, and transition storage.
    prepared_storage: Option<PreparedStorage<T, E>>,
    /// Retained cancellation authority governing the admitted producer or resource operation.
    cancellation: LoaderCancellation,
    /// Optional idle resource lifetime checked against the last-return timestamp.
    ttl: Option<Duration>,
    /// Environment-selected monotonic clock used for expiry and resource-return timestamps.
    now: Arc<dyn Fn() -> Duration + Send + Sync>,
    /// Application callback that creates a resource using the admitted execution controls.
    create: Create<T, E>,
    /// Application callback deciding whether an idle entry remains reusable.
    validate: Validate<T, E>,
    /// Application callback consuming an invalid or retired resource exactly once.
    dispose: Dispose<T, E>,
    /// Explicitly selected task-provider submission callback for population workers.
    spawn: Arc<dyn Fn(crate::ScheduledTask) -> Result<(), Defect> + Send + Sync>,
}
/// A scoped collection of reusable resources with explicit capacity and disposal.
///
/// # Type parameters
/// - `T`: Value or item type. Bound or type: `Send + Sync + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
pub struct Pool<T: Send + Sync + 'static, E: Send + 'static> {
    /// Shared canonical owner or control state retained by this public handle.
    inner: Arc<Inner<T, E>>,
}

/// Fixed snapshot of strong idle-entry references for inspection outside the pool gate.
type IdleSnapshot<T, E> = FixedVector<'static, EntryRef<T, E>>;

/// FIFO idle-entry storage backed by ordinary growth or a fixed prepared queue.
enum IdleQueue<T> {
    /// Ordinary ownership/storage preserving its existing allocation and lifecycle semantics.
    Ordinary(/** FIFO idle-entry queue using the selected physical storage backend. */ VecDeque<T>),
    /// Counted caller-provisioned storage retaining the same physical generation through its final owner.
    Prepared(
        /** FIFO idle-entry queue using the selected physical storage backend. */
        crate::internal::waiting::PreparedWaiting<T>,
    ),
}

impl<T> IdleQueue<T> {
    /// Wraps caller-provisioned queue or counted control storage in its prepared retirement adapter.
    fn prepared(
        policy_memory: &PreparedMemory<'static>,
        region: RegionId,
        limit: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        crate::internal::waiting::PreparedWaiting::prepare(policy_memory, region, limit.get())
            .map(Self::Prepared)
    }
    /// Borrows queue entries in FIFO order without moving or retaining their owners.
    fn iter(&self) -> impl Iterator<Item = &T> {
        let (ordinary, prepared) = match self {
            Self::Ordinary(queue) => (Some(queue), None),
            Self::Prepared(queue) => (None, Some(queue)),
        };
        ordinary.into_iter().flatten().chain(
            prepared
                .into_iter()
                .flat_map(super::internal::waiting::PreparedWaiting::iter),
        )
    }
    /// Returns the number of retained queue entries.
    fn len(&self) -> usize {
        match self {
            Self::Ordinary(q) => q.len(),
            Self::Prepared(q) => q.len(),
        }
    }
    /// Removes the oldest idle entry for the next admitted acquisition.
    fn pop_front(&mut self) -> Option<T> {
        match self {
            Self::Ordinary(q) => q.pop_front(),
            Self::Prepared(q) => q.pop_front(),
        }
    }
    /// Appends a returned entry in FIFO order; prepared insertion uses its already-owned resource slot allowance.
    fn push_back(&mut self, entry: T) {
        match self {
            Self::Ordinary(q) => q.push_back(entry),
            // Each entry retains one resource slot. The prepared pool refuses
            // capacity changes above its queue width, including during close.
            Self::Prepared(q) => {
                q.push_reserved(entry);
            }
        }
    }
}

/// Gate, queues, notifications, diagnostic storage, and cleanup controls admitted before pool installation.
struct PoolControls<T: Send + Sync + 'static, E: Send + 'static> {
    /// FIFO acquisition admission authority selected for the pool.
    gate: AcquisitionGate<E>,
    /// Notification source used after lifecycle or capacity predicates change.
    changed: PoolSignal,
    /// Notification source dedicated to canonical shutdown status changes.
    shutdown_changed: PoolSignal,
    /// FIFO entries available for reuse by the next admitted acquisition.
    idle: IdleQueue<EntryRef<T, E>>,
    /// Canonical shutdown state or independently held shutdown storage for this owner.
    shutdown: IdleQueue<EntryRef<T, E>>,
    /// Registry owners retaining accepted population work through task settlement and observation.
    population: WorkList<PopulationJob<E>>,
    /// Optional caller-funded resource, lease, population, cancellation, and transition storage.
    prepared_storage: Option<PreparedStorage<T, E>>,
    /// Retained loss/cleanup diagnostic records awaiting their designated observation.
    diagnostics: WorkList<PoolDiagnostic>,
    /// Independent reserved accumulator for pool shutdown cleanup failures.
    shutdown_cleanup: CleanupReservation<E>,
}

/// Ordinary event or prepared observer source with an independent required-cleanup waker.
enum PoolSignal {
    /// Ordinary ownership/storage preserving its existing allocation and lifecycle semantics.
    Ordinary(/** Ordinary notification event retaining its existing listener behavior. */ Event),
    /// Counted caller-provisioned storage retaining the same physical generation through its final owner.
    Prepared {
        /// Pre-provisioned notification observers or physical observation permits.
        observers: prepared_notification::Event,
        /// Dedicated cleanup-driver waker independent of optional public observer permits.
        required: AtomicWaker,
    },
}

impl PoolSignal {
    /// Constructs the ordinary storage adapter without claiming prepared backing.
    const fn ordinary() -> Self {
        Self::Ordinary(Event::new())
    }

    /// Provisions selected physical notification or queue storage before resource admission.
    fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        observers: usize,
    ) -> Result<Self, MemoryError> {
        Ok(Self::Prepared {
            observers: prepared_notification::Event::prepare(memory, region, observers)?,
            required: AtomicWaker::new(),
        })
    }

    /// Reserves a prepared notification observer when required; ordinary events defer listening until wait.
    fn observer(&self) -> Result<Option<prepared_notification::Registration>, MemoryError> {
        match self {
            Self::Ordinary(_) => Ok(None),
            Self::Prepared { observers, .. } => observers.listen().map(Some),
        }
    }

    /// Checks readiness before reserving observation, then waits with the selected registered-notification protocol.
    async fn wait_observer(&self, ready: impl Fn() -> bool + Sync) -> Result<(), MemoryError> {
        if !ready() {
            let observer = self.observer()?;
            self.wait_registered(observer.as_ref(), ready).await?;
        }
        Ok(())
    }

    /// Registers an event listener before checking readiness, avoiding a lost wake between the check and wait.
    async fn wait_ordinary(changed: &Event, ready: impl Fn() -> bool + Sync) {
        loop {
            let listener = changed.listen();
            if ready() {
                return;
            }
            listener.await;
        }
    }

    /// Resets the pre-admitted listener before each predicate check; prepared waiting refuses an absent registration.
    async fn wait_registered(
        &self,
        observer: Option<&prepared_notification::Registration>,
        ready: impl Fn() -> bool + Sync,
    ) -> Result<(), MemoryError> {
        match self {
            Self::Ordinary(changed) => {
                Self::wait_ordinary(changed, ready).await;
                Ok(())
            }
            Self::Prepared { .. } => {
                let listener = observer.ok_or(MemoryError::ConstructionUnbound)?;
                loop {
                    listener.reset();
                    if ready() {
                        return Ok(());
                    }
                    poll_fn(|cx| listener.poll(cx)).await;
                }
            }
        }
    }

    /// Waits with the designated cleanup-driver wake slot independently of optional observer capacity.
    async fn wait_required(&self, ready: impl Fn() -> bool + Sync) {
        self.wait_required_with(None, ready).await;
    }

    /// Registers the designated or alternate cleanup waker before checking readiness and retires it on completion/drop.
    async fn wait_required_with(
        &self,
        alternate: Option<&AtomicWaker>,
        ready: impl Fn() -> bool + Sync,
    ) {
        match self {
            Self::Ordinary(changed) => Self::wait_ordinary(changed, ready).await,
            Self::Prepared { required, .. } => {
                // The designated cleanup driver is the only borrower of its waker.
                let required = alternate.unwrap_or(required);
                let cleanup = std::mem::DropGuard::new(required, |waker| {
                    crate::defect::drop_observer_waker(waker.take());
                });
                poll_fn(|cx| {
                    cleanup.register(cx.waker());
                    if ready() {
                        Poll::Ready(())
                    } else {
                        Poll::Pending
                    }
                })
                .await;
            }
        }
    }

    /// Notifies observers after predicate changes while ensuring the designated cleanup waker is also awakened.
    fn notify(&self) {
        match self {
            Self::Ordinary(changed) => notify_all(changed),
            Self::Prepared {
                observers,
                required,
            } => {
                let _wake_required = std::mem::DropGuard::new(required, AtomicWaker::wake);
                observers.notify_all();
            }
        }
    }
}

/// Retained resource-loss reason paired with its pre-admitted record permit.
struct PoolDiagnostic {
    /// Library defect explaining the retained resource or owner loss.
    reason: LibraryDefect,
    // A lost resource retains its preadmitted record until shutdown observes it.
    /// Physical diagnostic permit retained until shutdown acknowledges the recorded loss.
    _reservation: Option<crate::memory::SlotLease<'static, ()>>,
}

/// Counts resource and waiter cancellation nodes/listeners with checked arithmetic before preparation.
fn cancellation_demand(
    capacity: NonZeroUsize,
    waiters: usize,
) -> Result<(usize, usize), MemoryError> {
    let listeners = waiters
        .checked_add(1)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let nodes = capacity
        .get()
        .checked_add(listeners)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok((nodes, listeners))
}

/// Counts bounded resource-loss, closed-lease abandonment, and scope-owner-loss record capacity.
fn diagnostic_capacity(resources: NonZeroUsize) -> Result<usize, MemoryError> {
    // At most one retained resource loss per permit, one abandonment per live
    // lease after the pool closes, and one abandonment of the owning scope.
    resources
        .get()
        .checked_mul(2)
        .and_then(|n| n.checked_add(1))
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Provisioned fixed-vector rows used by concurrent population calls.
type PopulationRows<T> = SlotPool<'static, FixedVector<'static, T>>;
/// Complete undispatched population admission whose drop rolls back physical resource ownership.
struct PendingPopulation<T: Send + Sync + 'static, E: Send + 'static> {
    /// Counted population control retained through dispatch, completion, and observation.
    job: PopulationJob<E>,
    /// Pre-held population registry owner installed when dispatch admission commits.
    registry_job: Option<PopulationJob<E>>,
    /// Pre-held control owner transferred into the scheduled worker task.
    worker_job: Option<PopulationJob<E>>,
    /// Uninstalled resource slot whose physical/count ownership predates resource creation.
    slot: Option<Slot<T, E>>,
    /// Pre-admitted cleanup failure storage retained across the protected operation.
    cleanup: CleanupReservation<E>,
    /// Retained cancellation authority governing the admitted producer or resource operation.
    cancellation: Cancellation,
    /// Pre-admitted parallel-context origin reserved before scheduling population work.
    origin: Option<ParallelContextReservation>,
    /// Pending-future and completion-notice frame reservations for a population task.
    task: Option<PopulationTaskFrames<E>>,
    /// Whether the pending population record was accepted into the registry.
    committed: bool,
}
impl<T: Send + Sync + 'static, E: Send + 'static> Drop for PendingPopulation<T, E> {
    /// Returns an undispatched resource slot; a committed abandoned dispatch publishes the existing task-dropped defect.
    fn drop(&mut self) {
        if let Some(slot) = self.slot.take() {
            let job = &self.job;
            let _settle = std::mem::DropGuard::new(self.committed, |committed| {
                if committed {
                    job.finish_dispatch(Some(Defect::from(LibraryDefect::ScheduledTaskDropped)));
                }
            });
            drop(slot);
        }
    }
}

/// Exact pending worker and completion-notice frame promises held before task construction.
struct PopulationTaskFrames<E: Send + 'static> {
    /// Exact future storage held before the population worker future is constructed.
    future: FrameVacancy<'static>,
    /// Pre-admitted one-shot completion notification retaining the population job owner.
    notice: ReservedOnceReservation<PopulationJob<E>, PreparedTaskCompletion, ()>,
}

/// Accepted resource-creation job retaining slot, cleanup, cancellation, and pool ownership.
struct PopulationWorker<T: Send + Sync + 'static, E: Send + 'static> {
    /// Retained pool identity used to return, dispose, or account for the resource.
    pool: Pool<T, E>,
    /// Counted population control retained through dispatch, completion, and observation.
    job: PopulationJob<E>,
    /// Uninstalled resource slot whose physical/count ownership predates resource creation.
    slot: Slot<T, E>,
    /// Pre-admitted cleanup failure storage retained across the protected operation.
    cleanup: CleanupReservation<E>,
    /// Execution authority retained through callback execution and terminal publication.
    context: Context,
    /// Independent operation cancellation/context owner retained through creation and disposal.
    operation: Cancellation,
}

impl<T: Send + Sync + 'static, E: Send + 'static> PopulationWorker<T, E> {
    /// Derives the concrete future layout from its constructor type without invoking that constructor.
    fn future_layout() -> std::alloc::Layout {
        /// Returns the concrete future type's layout without invoking its constructor.
        fn layout<I, J, F: Future<Output = ()>>(_: fn(I, J) -> F) -> std::alloc::Layout {
            std::alloc::Layout::new::<F>()
        }
        layout(Self::run_prepared)
    }

    /// Executes the retained admitted loader or population operation with its selected controls.
    async fn run(self) -> Exit<(), E> {
        let Self {
            pool,
            slot,
            cleanup,
            context,
            operation,
            ..
        } = self;
        let work = async {
            let mut slot = match slot.admit(&context) {
                Ok(slot) => slot,
                Err(error) => {
                    return Pool::<T, E>::retain_cleanup(pool.context_failure(error), cleanup);
                }
            };
            let created = pool
                .create_value(&context, slot.slot.evaluation.take())
                .await;
            match created.into_failure() {
                Ok(value) => {
                    pool.return_entry(slot.install(value), context.cancelled(), context, cleanup)
                        .await
                }
                Err(failure) => {
                    drop(slot);
                    Pool::<T, E>::retain_cleanup(failure, cleanup)
                }
            }
        };
        let outcome = AssertUnwindSafe(work)
            .catch_unwind()
            .await
            .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
        operation.unlink();
        outcome
    }

    /// Runs the admitted worker and stores its raw outcome for the prepared completion notice.
    async fn run_prepared(self, job: PopulationJob<E>) {
        let outcome = self.run().await;
        *job.produced
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(outcome);
    }

    /// Builds a scheduled population task from retained job owners, using selected prepared frames or the ordinary task lane.
    fn task(
        self,
        frames: Option<PopulationTaskFrames<E>>,
    ) -> Result<crate::ScheduledTask, MemoryError> {
        let job = self.job.try_clone()?;
        let completion = self.job.try_clone()?;
        if let Some(frames) = frames {
            let work = self.run_prepared(completion);
            let future = frames.future.typed(&work)?;
            Ok(crate::ScheduledTask::prepared(
                PreparedUnitFuture::initialize(future, work),
                frames
                    .notice
                    .initialize(job, |job, event| job.complete_prepared(event)),
            ))
        } else {
            let lost = completion;
            Ok(crate::ScheduledTask::new(
                move |settlement| {
                    Box::pin(async move {
                        let completed = self.run().await;
                        settlement.release();
                        job.publish(completed);
                    })
                },
                move |event| match event {
                    crate::execution::TaskEvent::Started => {}
                    crate::execution::TaskEvent::Lost(defect) => {
                        lost.publish(Exit::Die(defect));
                    }
                },
            ))
        }
    }
}

/// Computes one maximum size/alignment covering the concrete creation and validation terminal payloads.
fn evaluation_layout<A: Send + 'static, B: Send + 'static, E: Send + 'static>()
-> Result<std::alloc::Layout, MemoryError> {
    let (output_a, finish_a) = PreparedNestedReservation::<A, E>::layouts();
    let (output_b, finish_b) = PreparedNestedReservation::<B, E>::layouts();
    let layout = [output_a, finish_a, output_b, finish_b];
    let size = layout
        .iter()
        .map(std::alloc::Layout::size)
        .max()
        .unwrap_or(0);
    let alignment = layout
        .iter()
        .map(std::alloc::Layout::align)
        .max()
        .unwrap_or(1);
    std::alloc::Layout::from_size_align(size, alignment).map_err(|_| MemoryError::InvalidLayout)
}

/// Combines concrete population-future and completion-notice layouts into the required frame bound.
fn population_task_layout<T: Send + Sync + 'static, E: Send + 'static>()
-> Result<std::alloc::Layout, MemoryError> {
    let future = PopulationWorker::<T, E>::future_layout();
    let notice = ReservedOnce::<PreparedTaskCompletion, ()>::layout::<PopulationJob<E>>();
    std::alloc::Layout::from_size_align(
        future.size().max(notice.size()),
        future.align().max(notice.align()),
    )
    .map_err(|_| MemoryError::InvalidLayout)
}

/// Observer registration and retained job identity ordered to prevent premature control reuse.
struct PopulationObservation<E: Send + 'static> {
    // Return the observer before its last job handle can recycle the control.
    /// Pre-held observer returned before the last population job owner can recycle its control.
    listener: Option<prepared_notification::Registration>,
    /// Counted population control retained through dispatch, completion, and observation.
    job: PopulationJob<E>,
}
impl<E: Send + 'static> PopulationObservation<E> {
    /// Initializes the selected ownership or state adapter from its supplied inputs.
    fn new(job: PopulationJob<E>) -> Result<Self, MemoryError> {
        Ok(Self {
            listener: job.changed.observer()?,
            job,
        })
    }

    /// Awaits the retained population job using its already-admitted observer registration.
    async fn wait(&self) -> Result<(), MemoryError> {
        self.job
            .changed
            .wait_registered(self.listener.as_ref(), || self.job.settled())
            .await
    }
}

/// Counted checked-out population control generation.
type PopulationSlot<E> = SharedSlot<'static, Population<E>>;
/// Prepared population owner with explicit payload-before-control retirement.
type RetiringPopulation<E> = std::mem::DropGuard<PopulationSlot<E>, fn(PopulationSlot<E>)>;

/// On the final owner, destroys raw produced output and submission state before returning the physical control cell.
fn retire_population<E: Send + 'static>(job: PopulationSlot<E>) {
    if let Some(mut cell) = job.into_last() {
        let produced = cell
            .produced
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let state = cell
            .state
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let state = std::mem::replace(state, PopulationState::Submitting(None));
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| drop(produced));
        failures.capture(|| drop(state));
        failures.capture(|| drop(cell));
        failures.finish();
    }
}

/// Ordinary population control with an explicit registry-ordered retirement link.
struct OrdinaryPopulation<E> {
    /// Stored payload or retained ownership accessed through this storage adapter.
    value: Population<E>,
    // Only the registry owner writes this link, once it is detached under the gate.
    /// Registry-owned intrusive retirement link written only after detachment under the gate.
    retired_next: Mutex<Option<Arc<Self>>>,
}

impl<E> OrdinaryPopulation<E> {
    /// Initializes the selected ownership or state adapter from its supplied inputs.
    const fn new(changed: PoolSignal) -> Self {
        Self {
            value: Population::new(changed),
            retired_next: Mutex::new(None),
        }
    }
}

impl<E> std::ops::Deref for OrdinaryPopulation<E> {
    /// Borrowed retained payload or canonical state exposed by this storage adapter.
    type Target = Population<E>;

    /// Borrows the payload or canonical state retained by this storage owner without changing generation identity.
    fn deref(&self) -> &Self::Target {
        &self.value
    }
}

/// Restores registry order, then drops detached job owners iteratively so one unwind cannot recursively retire the tail.
fn retire_ordinary_population<E>(mut detached: Option<Arc<OrdinaryPopulation<E>>>) {
    // Detachment prepends owners; restore the registry's original retirement order.
    let mut ordered = None;
    while let Some(job) = detached {
        let mut link = job
            .retired_next
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        detached = link.take();
        *link = ordered.take();
        drop(link);
        ordered = Some(job);
    }
    let mut failures = crate::defect::CleanupUnwinds::new();
    while let Some(job) = ordered {
        // No tail can retire recursively if this owner's destructor unwinds.
        ordered = job
            .retired_next
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        failures.capture(|| drop(job));
    }
    failures.finish();
}

/// Ordinary or counted-prepared population ownership using the same acceptance protocol.
enum PopulationJob<E: Send + 'static> {
    /// Ordinary ownership/storage preserving its existing allocation and lifecycle semantics.
    Ordinary(
        /** Population control ownership retained through acceptance, settlement, and observation. */
         Arc<OrdinaryPopulation<E>>,
    ),
    /// Counted caller-provisioned storage retaining the same physical generation through its final owner.
    Prepared(
        /** Population control ownership retained through acceptance, settlement, and observation. */
         RetiringPopulation<E>,
    ),
}

impl<E: Send + 'static> PopulationJob<E> {
    /// Wraps caller-provisioned queue or counted control storage in its prepared retirement adapter.
    fn prepared(job: PopulationSlot<E>) -> Self {
        Self::Prepared(std::mem::DropGuard::new(job, retire_population::<E>))
    }
    /// Fallibly retains the same backing and generation without duplicating the application payload.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(job) => Ok(Self::Ordinary(Arc::clone(job))),
            Self::Prepared(job) => job.try_clone().map(Self::prepared),
        }
    }
}

impl<E: Send + 'static> std::ops::Deref for PopulationJob<E> {
    /// Borrowed retained payload or canonical state exposed by this storage adapter.
    type Target = Population<E>;
    /// Borrows the payload or canonical state retained by this storage owner without changing generation identity.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(job) => job,
            Self::Prepared(job) => job,
        }
    }
}

/// Provisioned resource, lease, population, cancellation, diagnostic, and execution working sets.
struct PreparedStorage<T: Send + Sync + 'static, E: Send + 'static> {
    /// Physical resource count including active, idle, and still-retained retiring entries.
    resources: SlotPool<'static, Entry<T, E>>,
    /// Provisioned physical lease-control generations retained by callers and scope finalizers.
    leases: SlotPool<'static, LeaseInner<T, E>>,
    /// Physical permits bounding retained diagnostic records before work is admitted.
    diagnostic_permits: SlotPool<'static, ()>,
    /// Provisioned population control cells retained through dispatch and settlement.
    controls: SlotPool<'static, Population<E>>,
    /// Provisioned rows holding selected population-job owners during observation.
    references: PopulationRows<PopulationJob<E>>,
    /// Provisioned rows retaining per-job observer registrations.
    observations: PopulationRows<PopulationObservation<E>>,
    /// Provisioned rows holding complete pending population admissions before dispatch.
    jobs: PopulationRows<PendingPopulation<T, E>>,
    /// Pre-admitted cleanup failure storage retained across the protected operation.
    cleanup: PreparedCleanupConfig<E>,
    /// Retained cancellation authority governing the admitted producer or resource operation.
    cancellation: PreparedCancellationBank,
    /// Frame pool for concrete parallel execution origins.
    origins: FramePool<'static>,
    /// Frame pool for concrete population futures and completion notices.
    population_frames: FramePool<'static>,
    /// Frame pool for creation and validation nested-evaluation controls.
    evaluation_frames: FramePool<'static>,
    /// Separate frame pool retained for native disposal evaluation.
    disposal_frames: FramePool<'static>,
    /// Explicit mapper from physical storage/control refusal to the application error channel.
    on_error: Arc<dyn Fn(PreparedSemaphoreError) -> E + Send + Sync>,
}

/// Provisions fixed-width typed rows for concurrent population admission and observation.
fn population_tables<T: Send + 'static>(
    memory: &PreparedMemory<'static>,
    region: RegionId,
    count: usize,
    width: usize,
) -> Result<PopulationRows<T>, MemoryError> {
    memory.slots(region, count, |_| {
        FixedVector::prepare(memory.allocator(region)?, width)
    })
}

/// Counts physical row metadata and payloads with checked layout and multiplication.
fn population_table_bytes<T>(count: usize, width: usize) -> Result<Bytes, MemoryError> {
    let values = std::alloc::Layout::array::<T>(width).map_err(|_| MemoryError::InvalidLayout)?;
    SlotPool::<FixedVector<'_, T>>::storage_bytes(count)?
        .checked_add(Bytes::new(values.size()).checked_mul(count)?)
}

/// Reserve idle-entry queues and a private FIFO acquisition gate for each scoped pool.
pub struct PreparedPoolStorage<E> {
    /// Maximum resource count and physical capacity of each idle-entry queue.
    pub capacity: NonZeroUsize,
    /// Startup memory used by the acquisition gate.
    pub memory: Arc<PreparedMemory<'static>>,
    /// Region that holds the idle queues, gate and queued waiter records.
    pub region: RegionId,
    /// Queued acquisition requests and, independently, observers per lease or shutdown.
    pub waiters: usize,
    /// Lease controls held by callers and their scope finalizers, including ended leases.
    pub lease_controls: NonZeroUsize,
    /// Simultaneous `ensure_size` operations with their own observation, retirement and dispatch lists.
    pub population_calls: NonZeroUsize,
    /// Failure buffers for active acquisitions, population work and retained outcomes.
    /// Acquisitions reserve two, and population reserves two plus one per new resource.
    pub cleanup_outcomes: NonZeroUsize,
    /// Secondary cleanup entries per outcome, with a separate overflow record.
    pub cleanup_entries: usize,
    /// Map preparation and admission failures into the pool's error type.
    pub on_error: Arc<dyn Fn(PreparedSemaphoreError) -> E + Send + Sync>,
}

/// Private FIFO admission gate over ordinary or prepared waiting storage.
enum AcquisitionGate<E> {
    /// Ordinary ownership/storage preserving its existing allocation and lifecycle semantics.
    Ordinary(/** Ordinary FIFO gate retaining its existing admission behavior. */ Gate),
    /// Counted caller-provisioned storage retaining the same physical generation through its final owner.
    Prepared(
        /// Caller-provisioned FIFO acquisition gate.
        PreparedGate,
        /// Maximum physical resource capacity enforced by this gate policy.
        NonZeroUsize,
        /// Maps gate admission refusal into the application error channel.
        Arc<dyn Fn(PreparedSemaphoreError) -> E + Send + Sync>,
    ),
}

/// Owned ordinary or prepared FIFO gate permit held across lease selection.
type AcquisitionPermit = Either<crate::internal::gate::Permit, PreparedSemaphorePermit>;

impl<E> AcquisitionGate<E> {
    /// Acquires the selected FIFO gate permit while preserving cancellation and explicit admission refusal channels.
    async fn enter(&self, cancellation: Cancellation) -> Exit<AcquisitionPermit, E> {
        match self {
            Self::Ordinary(gate) => match gate.enter(cancellation).await {
                Ok(permit) => Exit::Success(Either::Left(permit)),
                Err(GateError::Interrupted) => Exit::Interrupted,
                Err(GateError::Closed) => Exit::Die(Defect::from(LibraryDefect::PoolClosed)),
                Err(GateError::Memory(error)) => Exit::Die(Defect::from(error)),
            },
            Self::Prepared(gate, _, on_error) => {
                if cancellation.is_requested() {
                    return Exit::Interrupted;
                }
                let acquire = match gate.enter() {
                    Ok(acquire) => acquire,
                    Err(PreparedSemaphoreError::Semaphore(SemaphoreError::Closed)) => {
                        return Exit::Die(Defect::from(LibraryDefect::PoolClosed));
                    }
                    Err(error) => return Exit::Fail(on_error(error)),
                };
                let cancelled = match cancellation.try_cancelled() {
                    Ok(cancelled) => cancelled,
                    Err(error) => {
                        drop(acquire);
                        return Exit::Fail(on_error(PreparedSemaphoreError::Memory(error)));
                    }
                };
                match select(acquire, std::pin::pin!(cancelled)).await {
                    Either::Left((Ok(permit), _)) => Exit::Success(Either::Right(permit)),
                    Either::Left((Err(SemaphoreError::Closed), _)) => {
                        Exit::Die(Defect::from(LibraryDefect::PoolClosed))
                    }
                    Either::Left((Err(error), _)) => {
                        Exit::Fail(on_error(PreparedSemaphoreError::Semaphore(error)))
                    }
                    Either::Right(_) => Exit::Interrupted,
                }
            }
        }
    }

    /// Closes the selected acquisition gate so new entrants cannot pass while admitted work retains its permit.
    fn close(&self) {
        match self {
            Self::Ordinary(gate) => gate.close(),
            Self::Prepared(gate, _, _) => {
                let _ = gate.close_now();
            }
        }
    }
}

/// Startup storage for simultaneous inspections of a pool's idle entries.
pub struct PreparedPoolSnapshots<T: Send + Sync + 'static, E: Send + 'static> {
    /// Provisioned physical index/snapshot rows checked out for independent observations.
    slots: SlotPool<'static, IdleSnapshot<T, E>>,
}

impl<T: Send + Sync + 'static, E: Send + 'static> PreparedPoolSnapshots<T, E> {
    /// Return slot storage plus idle entry references for sizing the selected region.
    /// Region alignment padding depends on preceding allocations.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout when the selected snapshot
    /// and entry-reference capacities cannot be represented.
    pub fn storage_bytes(
        simultaneous: NonZeroUsize,
        entries_per_snapshot: NonZeroUsize,
    ) -> Result<Bytes, MemoryError> {
        let entries = std::alloc::Layout::array::<EntryRef<T, E>>(entries_per_snapshot.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<IdleSnapshot<T, E>>::storage_bytes(simultaneous.get())?
            .checked_add(Bytes::new(entries.size()).checked_mul(simultaneous.get())?)
    }

    /// Reserve one entry-reference table per concurrent inspection in the selected region.
    ///
    /// # Errors
    ///
    /// Propagates selected-region allocation, layout and snapshot-pool failures.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        simultaneous: NonZeroUsize,
        entries_per_snapshot: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(simultaneous, entries_per_snapshot)?;
        let slots = memory.slots(region, simultaneous.get(), |_| {
            FixedVector::prepare(memory.allocator(region)?, entries_per_snapshot.get())
        })?;
        Ok(Self { slots })
    }
}
impl<T: Send + Sync + 'static, E: Send + 'static> Clone for Pool<T, E> {
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        Self {
            inner: Arc::clone(&self.inner),
        }
    }
}
/// Typed slot used by pool.
///
/// # Type parameters
/// - `T`: Value or item type. Bound or type: `Send + Sync + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct Slot<T: Send + Sync + 'static, E: Send + 'static> {
    /// Retained entry identity whose generation cannot be recycled while this owner exists.
    entry: Option<SlotLease<'static, Entry<T, E>>>,
    /// Optional pre-admitted nested evaluation controls for creation, validation, or disposal.
    evaluation: Evaluation<T, E>,
    /// Exactly-once disposal context and terminal controls held before the resource exists.
    disposal: Evaluation<(), E>,
    /// Count/refund and diagnostic authority retained until physical resource retirement.
    ownership: ResourceOwnership<T, E>,
}

/// Exactly-once disposal owns its isolation and terminal controls before T exists.
struct Disposal<E: Send + 'static> {
    /// Execution authority retained through callback execution and terminal publication.
    context: Context,
    /// Independent operation cancellation/context owner retained through creation and disposal.
    operation: Context,
    /// Optional pre-admitted nested evaluation controls for creation, validation, or disposal.
    evaluation: Evaluation<(), E>,
}

/// Physical resource slot plus isolated execution and disposal context admitted before creation.
struct AdmittedSlot<T: Send + Sync + 'static, E: Send + 'static> {
    /// Uninstalled resource slot whose physical/count ownership predates resource creation.
    slot: Slot<T, E>,
    /// Execution authority retained through callback execution and terminal publication.
    context: Context,
    /// Independent operation cancellation/context owner retained through creation and disposal.
    operation: Context,
}

/// Resource-count refund and diagnostic authority retained until physical entry retirement.
struct ResourceOwnership<T: Send + Sync + 'static, E: Send + 'static> {
    /// Retained pool identity used to return, dispose, or account for the resource.
    pool: Weak<Inner<T, E>>,
    /// Pre-held diagnostic permit retained until loss is recorded or observation retires it.
    diagnostic: Option<SlotLease<'static, ()>>,
}

impl<T: Send + Sync + 'static, E: Send + 'static> Slot<T, E> {
    /// Constructs the ordinary storage adapter without claiming prepared backing.
    const fn ordinary() -> Self {
        Self {
            entry: None,
            evaluation: None,
            disposal: None,
            ownership: ResourceOwnership {
                pool: Weak::new(),
                diagnostic: None,
            },
        }
    }

    /// Checks out physical operation ownership before payload construction or business dispatch.
    fn reserve(storage: &PreparedStorage<T, E>) -> Result<Self, MemoryError> {
        Ok(Self {
            entry: Some(storage.resources.checkout()?),
            evaluation: Some(PreparedNestedReservation::reserve(
                &storage.evaluation_frames,
            )?),
            disposal: Some(PreparedNestedReservation::reserve(
                &storage.disposal_frames,
            )?),
            ownership: ResourceOwnership {
                pool: Weak::new(),
                diagnostic: Some(storage.diagnostic_permits.checkout()?),
            },
        })
    }

    /// Acquires isolated execution/disposal contexts and missing terminal storage before resource creation enters user code.
    fn admit(mut self, context: &Context) -> Result<AdmittedSlot<T, E>, MemoryError> {
        // One isolated cancellation owner + origin are charged to the creating
        // execution authority and retained for this entry's entire lifetime.
        // Failure drops the uninstalled slot/count; no custom create has run.
        let context = context.try_protected_context()?;
        let operation = context.try_capture()?;
        // An ordinary pool may also run under selected frame authority. In that
        // case hold its terminal controls now instead of checking out at disposal.
        if self.disposal.is_none()
            && let Some(frames) = context.frames()
        {
            self.disposal = Some(PreparedNestedReservation::reserve(frames)?);
        }
        Ok(AdmittedSlot {
            slot: self,
            context,
            operation,
        })
    }
}

impl<T: Send + Sync + 'static, E: Send + 'static> AdmittedSlot<T, E> {
    /// Installs the newly created value and its already-admitted exactly-once disposal controls into the selected resource generation.
    fn install(self, value: T) -> EntryRef<T, E> {
        let Self {
            slot,
            context,
            operation,
        } = self;
        let Slot {
            entry,
            evaluation,
            disposal,
            ownership,
        } = slot;
        drop(evaluation);
        let disposal = Disposal {
            context,
            operation,
            evaluation: disposal,
        };
        match entry {
            Some(mut entry) => {
                *entry
                    .data
                    .value
                    .get_mut()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(value);
                *entry
                    .data
                    .returned
                    .get_mut()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = Duration::ZERO;
                *entry
                    .disposal
                    .get_mut()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(disposal);
                entry.ownership = Some(ownership);
                EntryRef::prepared(entry.share())
            }
            None => EntryRef::Ordinary(Arc::new(Entry {
                data: ResourceData {
                    value: RwLock::new(Some(value)),
                    returned: Mutex::new(Duration::ZERO),
                },
                disposal: Mutex::new(Some(disposal)),
                ownership: Some(ownership),
            })),
        }
    }
}

impl<T: Send + Sync + 'static, E: Send + 'static> Drop for ResourceOwnership<T, E> {
    /// Returns the diagnostic permit, refunds the resource count if the pool still exists, and notifies capacity waiters.
    fn drop(&mut self) {
        drop(self.diagnostic.take());
        if let Some(pool) = self.pool.upgrade() {
            pool.state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .resources -= NonZeroUsize::MIN.get();
            pool.changed.notify();
        }
    }
}

/// Guarded optional resource and idle timestamp shared by validation and lease inspection.
struct ResourceData<T> {
    /// Stored payload or retained ownership accessed through this storage adapter.
    value: RwLock<Option<T>>,
    /// Monotonic timestamp recorded when the resource becomes idle.
    returned: Mutex<Duration>,
}

/// Physical resource generation retaining its value, exactly-once disposal, and count authority.
struct Entry<T: Send + Sync + 'static, E: Send + 'static> {
    /// Guarded resource value and last-return timestamp exposed to validation and lease access.
    data: ResourceData<T>,
    /// Exactly-once disposal context and terminal controls held before the resource exists.
    disposal: Mutex<Option<Disposal<E>>>,
    /// Count/refund and diagnostic authority retained until physical resource retirement.
    ownership: Option<ResourceOwnership<T, E>>,
}

impl<T: Send + Sync + 'static, E: Send + 'static> Entry<T, E> {
    /// Initializes a resource cell with no value, disposal authority, or resource-count ownership.
    const fn empty() -> Self {
        Self {
            data: ResourceData {
                value: RwLock::new(None),
                returned: Mutex::new(Duration::ZERO),
            },
            disposal: Mutex::new(None),
            ownership: None,
        }
    }

    /// Takes value and count ownership from the entry, recording resource loss before returning them for ordered destruction.
    fn remove(&mut self) -> (Option<T>, Option<ResourceOwnership<T, E>>) {
        drop(
            self.disposal
                .get_mut()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take(),
        );
        let value = self
            .data
            .value
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let mut ownership = self.ownership.take();
        if value.is_some()
            && let Some(ownership) = &mut ownership
            && let Some(pool) = ownership.pool.upgrade()
        {
            let mut state = pool
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if let Some(diagnostics) = &mut state.diagnostics {
                diagnostics.push_reserved(PoolDiagnostic {
                    reason: LibraryDefect::PoolResourceDropped,
                    _reservation: ownership.diagnostic.take(),
                });
            }
        }
        (value, ownership)
    }
}

impl<T: Send + Sync + 'static, E: Send + 'static> Drop for Entry<T, E> {
    /// Removes payload and disposal state before destroying the value and finally refunding resource ownership.
    fn drop(&mut self) {
        // Prepared cells are emptied before they are returned to their bank.
        let (value, ownership) = self.remove();
        drop(value);
        drop(ownership);
    }
}

/// Counted prepared resource-entry generation retained through disposal and observation.
type EntrySlot<T, E> = SharedSlot<'static, Entry<T, E>>;
/// Prepared entry owner returning its physical cell before refunding resource count.
type RetiringEntry<T, E> = std::mem::DropGuard<EntrySlot<T, E>, fn(EntrySlot<T, E>)>;

/// On the last prepared owner, removes the payload and returns the physical cell before refunding its resource count, including unwind.
fn retire_entry<T: Send + Sync + 'static, E: Send + 'static>(entry: EntrySlot<T, E>) {
    if let Some(mut cell) = entry.into_last() {
        let (value, ownership) = cell.remove();
        // Tuple order also returns the physical cell before the count on unwind.
        let retired = (cell, ownership);
        drop(value);
        drop(retired);
    }
}

/// Ordinary or prepared strong entry identity whose last release performs ordered retirement.
enum EntryRef<T: Send + Sync + 'static, E: Send + 'static> {
    /// Ordinary ownership/storage preserving its existing allocation and lifecycle semantics.
    Ordinary(
        /** Strong entry owner preventing reuse of this physical generation. */ Arc<Entry<T, E>>,
    ),
    /// Counted caller-provisioned storage retaining the same physical generation through its final owner.
    Prepared(
        /** Strong entry owner preventing reuse of this physical generation. */ RetiringEntry<T, E>,
    ),
}

impl<T: Send + Sync + 'static, E: Send + 'static> EntryRef<T, E> {
    /// Wraps caller-provisioned queue or counted control storage in its prepared retirement adapter.
    fn prepared(entry: EntrySlot<T, E>) -> Self {
        Self::Prepared(std::mem::DropGuard::new(entry, retire_entry::<T, E>))
    }
    /// Atomically takes the entry's exactly-once disposal controls so competing retirement paths cannot invoke them twice.
    fn take_disposal(&self) -> Option<Disposal<E>> {
        let entry: &Entry<T, E> = match self {
            Self::Ordinary(entry) => entry,
            Self::Prepared(entry) => entry,
        };
        entry
            .disposal
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
    /// Fallibly retains the same backing and generation without duplicating the application payload.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(entry) => Ok(Self::Ordinary(Arc::clone(entry))),
            Self::Prepared(entry) => entry.try_clone().map(Self::prepared),
        }
    }
}

impl<T: Send + Sync + 'static, E: Send + 'static> std::ops::Deref for EntryRef<T, E> {
    /// Borrowed retained payload or canonical state exposed by this storage adapter.
    type Target = ResourceData<T>;
    /// Borrows the payload or canonical state retained by this storage owner without changing generation identity.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(entry) => &entry.data,
            Self::Prepared(entry) => &entry.data,
        }
    }
}
/// Typed lease state used by pool.
///
/// # Type parameters
/// - `T`: Value or item type. Bound or type: `Send + Sync + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct LeaseState<T: Send + Sync + 'static, E: Send + 'static> {
    /// Retained entry identity whose generation cannot be recycled while this owner exists.
    entry: Option<(EntryRef<T, E>, CleanupReservation<E>)>,
    /// Open, closing, or closed state governing one-shot lease return and cleanup observation.
    phase: LeasePhase<E>,
}
/// Variants of lease phase used by pool.
///
/// # Type parameters
/// - `E`: Domain-error type.
enum LeasePhase<E> {
    /// New operations may still be admitted and no canonical shutdown has claimed execution.
    Open,
    /// Canonical shutdown/return is running and concurrent callers must join its settlement.
    Closing,
    /// Canonical shutdown/return settled; optional retained outcome is available to its designated consumer.
    Closed(
        /** Complete retained outcome preserving primary and cleanup failure channels. */
        Option<Exit<(), E>>,
    ),
}
/// Typed lease inner used by pool.
///
/// # Type parameters
/// - `T`: Value or item type. Bound or type: `Send + Sync + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct LeaseInner<T: Send + Sync + 'static, E: Send + 'static> {
    /// Mutex-protected lifecycle state shared by publication and observation.
    state: Mutex<LeaseState<T, E>>,
    /// Notification source used after lifecycle or capacity predicates change.
    changed: PoolSignal,
    /// Dedicated waker for acquisition interrupted while a lease is being finalized.
    interrupted: AtomicWaker,
}
impl<T: Send + Sync + 'static, E: Send + 'static> LeaseInner<T, E> {
    /// Initializes the selected ownership or state adapter from its supplied inputs.
    const fn new(state: LeaseState<T, E>, changed: PoolSignal) -> Self {
        Self {
            state: Mutex::new(state),
            changed,
            interrupted: AtomicWaker::new(),
        }
    }

    /// Notifies observers after predicate changes while ensuring the designated cleanup waker is also awakened.
    fn notify(&self) {
        let _wake_interrupted = std::mem::DropGuard::new(&self.interrupted, AtomicWaker::wake);
        self.changed.notify();
    }
}

impl<T: Send + Sync + 'static, E: Send + 'static> LeaseState<T, E> {
    /// Creates a closed lease state with no resource entry or retained cleanup outcome.
    const fn ended() -> Self {
        Self {
            entry: None,
            phase: LeasePhase::Closed(None),
        }
    }
}

/// Selects public observation, scoped cleanup, or interrupted-acquisition acknowledgment.
enum LeaseWait {
    /// Public close-status observation that does not consume scope-finalizer authority.
    Observer,
    /// Canonical scope cleanup wait retaining lease-return ownership.
    Scope,
    /// Wait required to finish cleanup after acquisition is interrupted.
    InterruptedAcquisition,
}

/// Primary, scope-finalizer, and abandonment control owners pre-held for one lease generation.
struct LeaseReservation<T: Send + Sync + 'static, E: Send + 'static> {
    /// Primary lease-control owner or original outcome retained through cleanup.
    primary: LeaseControl<T, E>,
    /// Pre-held lease owner transferred to the containing scope's release registration.
    finalizer: LeaseControl<T, E>,
    /// Independent pre-held lease owner used for synchronous owner-loss invalidation.
    abandonment: LeaseControl<T, E>,
}

/// Selected resource and complete lease/cleanup ownership before publication to the caller.
struct LeaseClaim<T: Send + Sync + 'static, E: Send + 'static> {
    /// Retained entry identity whose generation cannot be recycled while this owner exists.
    entry: EntryRef<T, E>,
    /// Primary, finalizer, and abandonment lease owners admitted as one bundle.
    control: LeaseReservation<T, E>,
    /// Pre-admitted cleanup failure storage retained across the protected operation.
    cleanup: [CleanupReservation<E>; 2],
}

/// Counted prepared lease-control generation retained until the final observer leaves.
type LeaseSlot<T, E> = SharedSlot<'static, LeaseInner<T, E>>;
/// Prepared lease owner clearing ended generation state before returning its cell.
type RetiringLease<T, E> = std::mem::DropGuard<LeaseSlot<T, E>, fn(LeaseSlot<T, E>)>;

/// On the last prepared owner, replaces retained lease state with ended state before returning the control generation.
fn retire_lease<T: Send + Sync + 'static, E: Send + 'static>(lease: LeaseSlot<T, E>) {
    if let Some(mut cell) = lease.into_last() {
        let state = cell
            .state
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        drop(std::mem::replace(state, LeaseState::ended()));
    }
}

/// Ordinary or prepared strong lease identity, retaining an ended generation until its last observer.
enum LeaseControl<T: Send + Sync + 'static, E: Send + 'static> {
    /// Ordinary ownership/storage preserving its existing allocation and lifecycle semantics.
    Ordinary(
        /** Strong lease-control owner retaining this generation after it ends. */
        Arc<LeaseInner<T, E>>,
    ),
    /// Counted caller-provisioned storage retaining the same physical generation through its final owner.
    Prepared(
        /** Strong lease-control owner retaining this generation after it ends. */
        RetiringLease<T, E>,
    ),
}
impl<T: Send + Sync + 'static, E: Send + 'static> LeaseControl<T, E> {
    /// Wraps caller-provisioned queue or counted control storage in its prepared retirement adapter.
    fn prepared(lease: LeaseSlot<T, E>) -> Self {
        Self::Prepared(std::mem::DropGuard::new(lease, retire_lease::<T, E>))
    }
    /// Fallibly retains the same backing and generation without duplicating the application payload.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(lease) => Ok(Self::Ordinary(Arc::clone(lease))),
            Self::Prepared(lease) => lease.try_clone().map(Self::prepared),
        }
    }
}

impl<T: Send + Sync + 'static, E: Send + 'static> std::ops::Deref for LeaseControl<T, E> {
    /// Borrowed retained payload or canonical state exposed by this storage adapter.
    type Target = LeaseInner<T, E>;
    /// Borrows the payload or canonical state retained by this storage owner without changing generation identity.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(lease) => lease,
            Self::Prepared(lease) => lease,
        }
    }
}

/// An invalidatable borrowed view of one resource owned by a pool.
///
/// # Type parameters
/// - `T`: Value or item type. Bound or type: `Send + Sync + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
pub struct PoolLease<T: Send + Sync + 'static, E: Send + 'static> {
    /// Shared canonical owner or control state retained by this public handle.
    inner: LeaseControl<T, E>,
    /// Retained pool identity used to return, dispose, or account for the resource.
    pool: Pool<T, E>,
}
impl<T: Send + Sync + 'static, E: Send + 'static> PoolLease<T, E> {
    /// Retain the same live lease without changing its admission authority.
    ///
    /// # Errors
    ///
    /// Returns the checked lease-control ownership refusal. The existing lease
    /// remains admitted.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            inner: self.inner.try_clone()?,
            pool: self.pool.clone(),
        })
    }
    /// Borrow the contained value only for the duration of the supplied callback.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `A`: Application value type.
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `inspect` (`impl FnOnce(&T) -> A`): The inspect supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<A, Defect>`.
    ///
    /// # Errors
    ///
    /// Returns `PoolLeaseEnded` if the lease has ended or its value was removed,
    /// a memory defect if the entry cannot be retained, or a defect if `inspect` panics.
    /// The callback runs while the live value is borrowed under its read gate.
    pub fn with<A>(&self, inspect: impl FnOnce(&T) -> A) -> Result<A, Defect> {
        let entry = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .entry
            .as_ref()
            .map(|(entry, _)| entry.try_clone())
            .transpose()
            .map_err(Defect::from)?
            .ok_or_else(|| Defect::from(LibraryDefect::PoolLeaseEnded))?;
        let value = entry
            .value
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        value.as_ref().map_or_else(
            || Err(Defect::from(LibraryDefect::PoolLeaseEnded)),
            |value| catch_unwind(AssertUnwindSafe(|| inspect(value))).map_err(Defect::from_panic),
        )
    }
    ///
    /// # Returns
    /// Type: `()`.
    fn abandon(&self) {
        let entry = {
            let mut state = self
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if !matches!(state.phase, LeasePhase::Open) {
                return;
            }
            state.phase = LeasePhase::Closed(Some(Exit::Die(Defect::from(
                LibraryDefect::ScopeOwnerDropped,
            ))));
            state.entry.take()
        };
        let entry = entry.map(|(entry, cleanup)| {
            drop(cleanup);
            entry
        });
        // Retain ownership for an explicit recovery drain; Drop cannot
        // invoke and await the native disposer.
        self.pool.abandon_entry(entry);
        self.inner.notify();
    }
    ///
    /// # Returns
    /// Type: `PoolEndStatus`.
    /// Returns `PoolEndStatus`.
    fn status(&self) -> PoolEndStatus {
        let state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        match &state.phase {
            LeasePhase::Closed(Some(Exit::Success(())) | None) => PoolEndStatus::Clean,
            LeasePhase::Closed(Some(
                Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_),
            ))
            | LeasePhase::Open
            | LeasePhase::Closing => PoolEndStatus::Failed,
        }
    }
    ///
    /// # Parameters
    /// - `retire` (`bool`): The retire supplied to this operation.
    /// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
    ///
    /// # Returns
    /// Type: `()`.
    async fn end(
        &self,
        retire: bool,
        context: Context,
        wait: LeaseWait,
    ) -> Result<(), MemoryError> {
        let entry = {
            let mut state = self
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            match state.phase {
                LeasePhase::Open => {
                    state.phase = LeasePhase::Closing;
                    state.entry.take()
                }
                LeasePhase::Closing | LeasePhase::Closed(_) => None,
            }
        };
        if let Some((entry, cleanup)) = entry {
            let mut guard = LeaseDriver {
                lease: self,
                settled: false,
            };
            let outcome = self
                .pool
                .return_entry(entry, retire, context, cleanup)
                .await;
            self.inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .phase = LeasePhase::Closed(Some(outcome));
            guard.settled = true;
            self.inner.notify();
        } else {
            let settled = || {
                matches!(
                    self.inner
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .phase,
                    LeasePhase::Closed(_)
                )
            };
            match wait {
                LeaseWait::Observer => self.inner.changed.wait_observer(settled).await?,
                LeaseWait::Scope => self.inner.changed.wait_required(settled).await,
                LeaseWait::InterruptedAcquisition => {
                    self.inner
                        .changed
                        .wait_required_with(Some(&self.inner.interrupted), settled)
                        .await;
                }
            }
        }
        Ok(())
    }
    /// End this claim or lease and return its settlement status.
    ///
    /// # Type parameters
    /// - `T`: Value or item type. Bound: `Send + Sync + 'static`.
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Effect<PoolEndStatus, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn release<R: Send + Sync + 'static>(&self) -> Effect<PoolEndStatus, E, R> {
        self.end_effect(false)
    }
    /// Remove the leased resource from reuse and start its disposal path.
    ///
    /// # Type parameters
    /// - `T`: Value or item type. Bound: `Send + Sync + 'static`.
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Effect<PoolEndStatus, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn discard<R: Send + Sync + 'static>(&self) -> Effect<PoolEndStatus, E, R> {
        self.end_effect(true)
    }
    ///
    /// # Type parameters
    /// - `R`: Bounds: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `retire` (`bool`): The retire supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<PoolEndStatus, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn end_effect<R: Send + Sync + 'static>(&self, retire: bool) -> Effect<PoolEndStatus, E, R> {
        let pool = self.pool.clone();
        let lease = self.try_clone();
        effect_uninterruptible! { program: Effect::new(move |_, context, finish| {
            let lease = match lease.as_ref().map_err(|error| *error).and_then(Self::try_clone) {
                Ok(lease) => lease,
                Err(error) => return runtime::finish(finish, pool.context_failure(error)),
            };
            // effect_uninterruptible admitted this protected context before
            // invoking us; end may now detach the entry without another checkout.
            Step::suspended(Box::pin(async move {
                if let Err(error) = lease.end(retire, context, LeaseWait::Observer).await {
                    return runtime::finish(finish, lease.pool.context_failure(error));
                }
                runtime::finish(finish, Exit::Success(lease.status()))
            }))
        }), }
    }
    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
    ///
    /// # Returns
    /// Type: `Exit<(), E>`.
    /// Returns `Exit<(), E>`.
    async fn finalize(&self, context: Context, wait: LeaseWait) -> Exit<(), E> {
        if let Err(error) = self.end(false, context, wait).await {
            return self.pool.context_failure(error);
        }
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        match &mut state.phase {
            LeasePhase::Closed(outcome) => outcome.take().unwrap_or(Exit::Success(())),
            LeasePhase::Open | LeasePhase::Closing => {
                Exit::Die(Defect::from(LibraryDefect::PoolLeaseEnded))
            }
        }
    }
}
/// Typed lease driver used by pool.
///
/// # Type parameters
/// - `T`: Value or item type. Bound or type: `Send + Sync + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct LeaseDriver<'a, T: Send + Sync + 'static, E: Send + 'static> {
    /// Retained lease/control ownership or physical entry cell selected for this operation.
    lease: &'a PoolLease<T, E>,
    /// Whether this affine driver reached canonical settlement before being dropped.
    settled: bool,
}
impl<T: Send + Sync + 'static, E: Send + 'static> Drop for LeaseDriver<'_, T, E> {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if !self.settled {
            self.lease
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .phase = LeasePhase::Closed(Some(Exit::Die(Defect::from(
                LibraryDefect::PoolReleaseDriverDropped,
            ))));
            self.lease.inner.notify();
        }
    }
}
impl<T: Send + Sync + 'static, E: Send + 'static> Pool<T, E> {
    /// Create a `Pool` through the declared Effect and environment capabilities.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `HasClock + crate::HasTaskSpawner + Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `scope` (`Scope<E>`): Owner that joins child work and releases resources at close.
    /// - `capacity` (`PoolCapacity`): The caller-supplied capacity bound.
    /// - `idle_ttl` (`Option<Duration>`): The idle ttl supplied to this operation.
    /// - `create` (`Effect<T, E, R>`): The create supplied to this operation.
    /// - `validate` (`impl Fn(&T) -> Effect<bool, E, R> + Send + Sync + 'static`): The validate supplied to this operation.
    /// - `dispose` (`impl Fn(T) -> Effect<(), E, R> + Send + Sync + 'static`): The dispose supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<Self, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn make<R: HasClock + crate::HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<E>,
        capacity: PoolCapacity,
        idle_ttl: Option<Duration>,
        create: Effect<T, E, R>,
        validate: impl Fn(&T) -> Effect<bool, E, R> + Send + Sync + 'static,
        dispose: impl Fn(T) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Effect<Self, E, R> {
        Self::make_with_controls(scope, capacity, idle_ttl, create, validate, dispose, || {
            Ok(PoolControls {
                gate: AcquisitionGate::Ordinary(Gate::new()),
                changed: PoolSignal::ordinary(),
                shutdown_changed: PoolSignal::ordinary(),
                idle: IdleQueue::Ordinary(VecDeque::new()),
                shutdown: IdleQueue::Ordinary(VecDeque::new()),
                population: WorkList::default(),
                prepared_storage: None,
                diagnostics: WorkList::default(),
                shutdown_cleanup: None,
            })
        })
    }

    /// Region payload for idle and shutdown queues, the acquisition gate, population
    /// controls and the requested number of concurrent population workspaces.
    /// Includes the independently reserved shutdown outcome. Region allocator
    /// Entry records include their retained disposal Context at their actual layout.
    /// Before each create, the creating execution additionally admits one isolated
    /// cancellation owner and protected origin, held until that entry is disposed.
    /// Selected execution frames remain the authority for those live controls.
    /// headers, padding and the pool's startup Arc are additional.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout for unrepresentable queue,
    /// control, cancellation or cleanup capacities.
    pub fn prepared_storage_bytes(
        capacity: NonZeroUsize,
        waiters: usize,
        population_calls: NonZeroUsize,
        lease_controls: NonZeroUsize,
        cleanup_outcomes: NonZeroUsize,
        cleanup_entries: usize,
    ) -> Result<Bytes, MemoryError> {
        let (cancellation_nodes, cancellation_listeners) = cancellation_demand(capacity, waiters)?;
        let queue = crate::internal::waiting::PreparedWaiting::<EntryRef<T, E>>::payload_bytes(
            capacity.get(),
        )?;
        let references = population_calls
            .get()
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        // Shutdown always has its own buffer and frame, even when work outcomes are retained.
        let shutdown_cleanup =
            PreparedCleanupPool::<E>::storage_bytes(1, cleanup_entries)?.checked_add(
                FramePool::storage_bytes(1, PreparedCleanupPool::<E>::frame_layout())?,
            )?;
        let work_cleanup =
            PreparedCleanupPool::<E>::storage_bytes(cleanup_outcomes.get(), cleanup_entries)?
                .checked_add(FramePool::storage_bytes(
                    cleanup_outcomes.get(),
                    PreparedCleanupPool::<E>::frame_layout(),
                )?)?;
        let evaluation_count = capacity
            .get()
            .checked_mul(2)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        queue
            .checked_mul(2)?
            .checked_add(shutdown_cleanup)?
            .checked_add(work_cleanup)?
            .checked_add(PreparedCancellationBank::storage_bytes(
                cancellation_nodes,
                cancellation_listeners,
            )?)?
            .checked_add(FramePool::storage_bytes(
                cancellation_nodes,
                ParallelContextReservation::layout(),
            )?)?
            .checked_add(FramePool::storage_bytes(
                capacity
                    .get()
                    .checked_mul(2)
                    .ok_or(MemoryError::ArithmeticOverflow)?,
                population_task_layout::<T, E>()?,
            )?)?
            .checked_add(FramePool::storage_bytes(
                evaluation_count,
                evaluation_layout::<T, bool, E>()?,
            )?)?
            .checked_add(FramePool::storage_bytes(
                evaluation_count,
                evaluation_layout::<(), (), E>()?,
            )?)?
            .checked_add(SlotPool::<Population<E>>::storage_bytes(capacity.get())?)?
            .checked_add(SlotPool::<Entry<T, E>>::storage_bytes(capacity.get())?)?
            .checked_add(SlotPool::<LeaseInner<T, E>>::storage_bytes(
                lease_controls.get(),
            )?)?
            .checked_add(
                prepared_notification::Event::storage_bytes(waiters)?
                    .checked_mul(lease_controls.get())?,
            )?
            .checked_add(SlotPool::<()>::storage_bytes(capacity.get())?)?
            .checked_add(population_table_bytes::<PoolDiagnostic>(
                1,
                diagnostic_capacity(capacity)?,
            )?)?
            .checked_add(
                prepared_notification::Event::storage_bytes(population_calls.get())?
                    .checked_mul(capacity.get())?,
            )?
            .checked_add(PreparedGate::storage_bytes(waiters)?)?
            .checked_add(prepared_notification::Event::storage_bytes(1)?)?
            .checked_add(prepared_notification::Event::storage_bytes(waiters)?)?
            .checked_add(population_table_bytes::<PopulationJob<E>>(
                references,
                capacity.get(),
            )?)?
            .checked_add(population_table_bytes::<PopulationObservation<E>>(
                population_calls.get(),
                capacity.get(),
            )?)?
            .checked_add(population_table_bytes::<PendingPopulation<T, E>>(
                population_calls.get(),
                capacity.get(),
            )?)
    }

    /// Provisions failure buffers and concrete frames for pool acquisition, disposal, and shutdown cleanup.
    fn prepare_cleanup(
        policy: &PreparedPoolStorage<E>,
        count: usize,
    ) -> Result<PreparedCleanupConfig<E>, MemoryError> {
        Ok(PreparedCleanupConfig::new(
            PreparedCleanupPool::prepare(
                &policy.memory,
                policy.region,
                count,
                policy.cleanup_entries,
            )?,
            policy.memory.frames(
                policy.region,
                count,
                PreparedCleanupPool::<E>::frame_layout(),
            )?,
        ))
    }

    /// Rejects selected pool policies that exceed or cannot honor the provisioned physical capacity.
    fn validate_prepared_policy(policy: &PreparedPoolStorage<E>) -> Result<(), MemoryError> {
        Self::prepared_storage_bytes(
            policy.capacity,
            policy.waiters,
            policy.population_calls,
            policy.lease_controls,
            policy.cleanup_outcomes,
            policy.cleanup_entries,
        )
        .map(|_| ())
    }

    /// Provisions bounded retained loss records and their separate physical permits.
    fn prepare_diagnostic_table(
        policy: &PreparedPoolStorage<E>,
    ) -> Result<PopulationRows<PoolDiagnostic>, MemoryError> {
        population_tables(
            &policy.memory,
            policy.region,
            1,
            diagnostic_capacity(policy.capacity)?,
        )
    }

    /// Provisions population control generations before any worker task can be accepted.
    fn prepare_population_controls(
        policy: &PreparedPoolStorage<E>,
        calls: usize,
    ) -> Result<SlotPool<'static, Population<E>>, MemoryError> {
        policy
            .memory
            .slots(policy.region, policy.capacity.get(), |_| {
                Ok(Population::new(PoolSignal::prepare(
                    &policy.memory,
                    policy.region,
                    calls,
                )?))
            })
    }

    /// Provisions lease-control generations including ended leases still retained by observers.
    fn prepare_lease_controls(
        policy: &PreparedPoolStorage<E>,
    ) -> Result<SlotPool<'static, LeaseInner<T, E>>, MemoryError> {
        policy
            .memory
            .slots(policy.region, policy.lease_controls.get(), |_| {
                Ok(LeaseInner::new(
                    LeaseState::ended(),
                    PoolSignal::prepare(&policy.memory, policy.region, policy.waiters)?,
                ))
            })
    }

    /// Provisions resource and waiter cancellation backing from the concrete selected demand.
    fn prepare_pool_cancellation(
        policy: &PreparedPoolStorage<E>,
    ) -> Result<(PreparedCancellationBank, usize), MemoryError> {
        let (nodes, listeners) = cancellation_demand(policy.capacity, policy.waiters)?;
        let cancellation =
            PreparedCancellationBank::prepare(&policy.memory, policy.region, nodes, listeners)?;
        Ok((cancellation, nodes))
    }

    /// Provisions concrete parallel execution origins before population task dispatch.
    fn prepare_parallel_origins(
        policy: &PreparedPoolStorage<E>,
        nodes: usize,
    ) -> Result<FramePool<'static>, MemoryError> {
        policy
            .memory
            .frames(policy.region, nodes, ParallelContextReservation::layout())
    }

    /// Provisions exact worker-future and completion-notice frames before population callbacks run.
    fn prepare_population_frames(
        policy: &PreparedPoolStorage<E>,
    ) -> Result<FramePool<'static>, MemoryError> {
        let count = policy
            .capacity
            .get()
            .checked_mul(2)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        policy
            .memory
            .frames(policy.region, count, population_task_layout::<T, E>()?)
    }

    /// Provisions concrete creation/validation terminal frames before acquisition.
    fn prepare_evaluation_frames<A: Send + 'static, B: Send + 'static>(
        policy: &PreparedPoolStorage<E>,
        count: usize,
    ) -> Result<FramePool<'static>, MemoryError> {
        policy
            .memory
            .frames(policy.region, count, evaluation_layout::<A, B, E>()?)
    }

    /// Provision queues, FIFO waiters and population controls before registering the pool.
    pub fn make_with_prepared_storage<
        R: HasClock + crate::HasTaskSpawner + Send + Sync + 'static,
    >(
        scope: Scope<E>,
        policy: PreparedPoolStorage<E>,
        idle_ttl: Option<Duration>,
        create: Effect<T, E, R>,
        validate: impl Fn(&T) -> Effect<bool, E, R> + Send + Sync + 'static,
        dispose: impl Fn(T) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Effect<Self, E, R> {
        Self::make_with_controls(
            scope,
            PoolCapacity::Bounded(policy.capacity),
            idle_ttl,
            create,
            validate,
            dispose,
            move || {
                let map = |error| (policy.on_error)(PreparedSemaphoreError::Memory(error));
                Self::validate_prepared_policy(&policy).map_err(map)?;
                let queue = || {
                    IdleQueue::prepared(&policy.memory, policy.region, policy.capacity).map_err(map)
                };
                let idle = queue()?;
                let shutdown = queue()?;
                let calls = policy.population_calls.get();
                let count = calls
                    .checked_add(1)
                    .ok_or_else(|| map(MemoryError::ArithmeticOverflow))?;
                let references =
                    population_tables(&policy.memory, policy.region, count, policy.capacity.get())
                        .map_err(map)?;
                let observations =
                    population_tables(&policy.memory, policy.region, calls, policy.capacity.get())
                        .map_err(map)?;
                let jobs =
                    population_tables(&policy.memory, policy.region, calls, policy.capacity.get())
                        .map_err(map)?;
                let population = WorkList::checkout(&references).map_err(map)?;
                let controls = Self::prepare_population_controls(&policy, calls).map_err(map)?;
                let gate = PreparedGate::prepare(&policy.memory, policy.region, policy.waiters)
                    .map_err(|error| (policy.on_error)(error))?;
                let diagnostic_tables = Self::prepare_diagnostic_table(&policy).map_err(map)?;
                let shutdown_cleanup = Self::prepare_cleanup(&policy, 1)
                    .and_then(|config| config.reserve_failures())
                    .map_err(map)?;
                let cleanup =
                    Self::prepare_cleanup(&policy, policy.cleanup_outcomes.get()).map_err(map)?;
                let (cancellation, cancellation_nodes) =
                    Self::prepare_pool_cancellation(&policy).map_err(map)?;
                let evaluation_count = policy
                    .capacity
                    .get()
                    .checked_mul(2)
                    .ok_or_else(|| map(MemoryError::ArithmeticOverflow))?;
                Ok(PoolControls {
                    gate: AcquisitionGate::Prepared(
                        gate,
                        policy.capacity,
                        Arc::clone(&policy.on_error),
                    ),
                    changed: PoolSignal::prepare(&policy.memory, policy.region, 1).map_err(map)?,
                    shutdown_changed: PoolSignal::prepare(
                        &policy.memory,
                        policy.region,
                        policy.waiters,
                    )
                    .map_err(map)?,
                    idle,
                    shutdown,
                    population,
                    diagnostics: WorkList::checkout(&diagnostic_tables).map_err(map)?,
                    shutdown_cleanup: Some(shutdown_cleanup),
                    prepared_storage: Some(PreparedStorage {
                        leases: Self::prepare_lease_controls(&policy).map_err(map)?,
                        diagnostic_permits: policy
                            .memory
                            .slots(policy.region, policy.capacity.get(), |_| Ok(()))
                            .map_err(map)?,
                        resources: policy
                            .memory
                            .slots(policy.region, policy.capacity.get(), |_| Ok(Entry::empty()))
                            .map_err(map)?,
                        controls,
                        references,
                        observations,
                        jobs,
                        cleanup,
                        cancellation,
                        origins: Self::prepare_parallel_origins(&policy, cancellation_nodes)
                            .map_err(map)?,
                        population_frames: Self::prepare_population_frames(&policy).map_err(map)?,
                        evaluation_frames: Self::prepare_evaluation_frames::<T, bool>(
                            &policy,
                            evaluation_count,
                        )
                        .map_err(map)?,
                        disposal_frames: Self::prepare_evaluation_frames::<(), ()>(
                            &policy,
                            evaluation_count,
                        )
                        .map_err(map)?,
                        on_error: Arc::clone(&policy.on_error),
                    }),
                })
            },
        )
    }

    /// Reserves concrete future and one-shot completion-notice frames before building the worker task.
    fn reserve_population_task(&self) -> Result<Option<PopulationTaskFrames<E>>, MemoryError> {
        self.inner
            .prepared_storage
            .as_ref()
            .map(|storage| {
                Ok(PopulationTaskFrames {
                    future: storage
                        .population_frames
                        .reserve_layout(PopulationWorker::<T, E>::future_layout())?,
                    notice: ReservedOnce::reserve(&storage.population_frames)?,
                })
            })
            .transpose()
    }

    /// Reserves a concrete parallel-context origin when prepared storage is selected.
    fn reserve_parallel(&self) -> Result<Option<ParallelContextReservation>, MemoryError> {
        self.inner
            .prepared_storage
            .as_ref()
            .map(|storage| ParallelContextReservation::reserve(&storage.origins))
            .transpose()
    }

    /// Creates the selected independent population execution context using the retained cancellation and pre-admitted origin.
    fn parallel_context(
        context: &Context,
        cancellation: Cancellation,
        origin: Option<ParallelContextReservation>,
    ) -> Result<Context, MemoryError> {
        match origin {
            Some(origin) => context.parallel_prepared(cancellation, origin),
            None => context.parallel(cancellation),
        }
    }

    /// Reserves owned cancellation observation before acquisition can begin waiting.
    fn cancellation_wait(
        cancellation: &Cancellation,
    ) -> Result<impl Future<Output = ()> + '_ + use<'_, T, E>, MemoryError> {
        cancellation.try_cancelled()
    }

    /// Reserves independent cleanup-failure ownership before lookup, acquisition, or maintenance enters work.
    fn reserve_cleanup(&self) -> Result<CleanupReservation<E>, MemoryError> {
        self.inner
            .prepared_storage
            .as_ref()
            .map_or(Ok(None), |storage| {
                storage.cleanup.reserve_failures().map(Some)
            })
    }

    /// Appends cleanup through reserved failure storage when supplied, preserving the original primary result.
    fn append_cleanup<A>(
        primary: Exit<A, E>,
        cleanup: Exit<(), E>,
        reserve: CleanupReservation<E>,
    ) -> Exit<A, E> {
        if matches!(cleanup, Exit::Success(())) {
            primary
        } else {
            PoolCleanup::new(primary, reserve).append(cleanup).finish()
        }
    }

    /// Attaches an admitted cleanup buffer to the returned operation outcome without running disposal.
    fn retain_cleanup<A>(outcome: Exit<A, E>, reserve: CleanupReservation<E>) -> Exit<A, E> {
        if matches!(outcome, Exit::FinalizationFailed(_)) {
            PoolCleanup::new(outcome, reserve).finish()
        } else {
            outcome
        }
    }

    /// Maps execution-context admission refusal through the pool's selected error/defect authority.
    fn context_failure<A>(&self, error: MemoryError) -> Exit<A, E> {
        self.inner.prepared_storage.as_ref().map_or_else(
            || runtime::frame_capacity_failure(None, error),
            |storage| Exit::Fail((storage.on_error)(PreparedSemaphoreError::Memory(error))),
        )
    }

    /// Maps pre-business control reservation failure without invoking a resource callback.
    fn controls_failure<A>(
        controls: &PoolControls<T, E>,
        scope: &Scope<E>,
        error: MemoryError,
    ) -> Exit<A, E> {
        controls.prepared_storage.as_ref().map_or_else(
            || runtime::frame_capacity_failure(scope.authority().map(|(_, mapper)| mapper), error),
            |storage| Exit::Fail((storage.on_error)(PreparedSemaphoreError::Memory(error))),
        )
    }

    /// Reserves creation and exactly-once disposal ownership before invoking the resource factory.
    fn create_resource<R: Send + Sync + 'static>(
        create: &Effect<T, E, R>,
        create_env: &Arc<R>,
        context: &Context,
        finish: Finish<T, E>,
    ) -> Step {
        let execution = match context.try_capture() {
            Ok(context) => context,
            Err(error) => {
                return runtime::finish(
                    finish,
                    runtime::frame_capacity_failure(create.capacity_mapper(), error),
                );
            }
        };
        create
            .clone()
            .execute(create_env.clone(), execution, finish)
    }

    /// Executes the selected validator with admitted controls and preserves expected errors and defects.
    fn validate_resource<R: Send + Sync + 'static, F>(
        validate: &F,
        validate_env: &Arc<R>,
        entry: &EntryRef<T, E>,
        context: &Context,
        finish: Finish<bool, E>,
    ) -> Step
    where
        F: Fn(&T) -> Effect<bool, E, R> + Send + Sync + 'static,
    {
        let execution = match context.try_capture() {
            Ok(context) => context,
            Err(error) => {
                return runtime::finish(finish, Exit::Die(Defect::from(error)));
            }
        };
        let program = {
            let value = entry
                .value
                .read()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            match value.as_ref() {
                Some(value) => validate(value),
                None => {
                    return runtime::finish(
                        finish,
                        Exit::Die(Defect::from(LibraryDefect::PoolLeaseEnded)),
                    );
                }
            }
        };
        program.execute(validate_env.clone(), execution, finish)
    }

    /// Links pool control cancellation to the admitted execution while retaining actual cancellation backing.
    fn bind_control_cancellation(
        controls: &PoolControls<T, E>,
        context: &Context,
    ) -> Result<LoaderCancellation, MemoryError> {
        controls.prepared_storage.as_ref().map_or_else(
            || LoaderCancellation::ordinary(&context.cancellation),
            |storage| storage.cancellation.bind(&context.cancellation),
        )
    }

    /// Maps cancellation-control admission refusal without starting resource creation.
    fn control_cancellation_failure<A>(
        controls: &PoolControls<T, E>,
        error: MemoryError,
    ) -> Exit<A, E> {
        controls.prepared_storage.as_ref().map_or_else(
            || runtime::frame_capacity_failure(None, error),
            |storage| Exit::Fail((storage.on_error)(PreparedSemaphoreError::Memory(error))),
        )
    }

    /// Installs the pool from pre-admitted gate, queue, notification, cleanup, and population controls.
    fn make_with_controls<R: HasClock + crate::HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<E>,
        capacity: PoolCapacity,
        idle_ttl: Option<Duration>,
        create: Effect<T, E, R>,
        validate: impl Fn(&T) -> Effect<bool, E, R> + Send + Sync + 'static,
        dispose: impl Fn(T) -> Effect<(), E, R> + Send + Sync + 'static,
        prepare_controls: impl Fn() -> Result<PoolControls<T, E>, E> + Send + Sync + 'static,
    ) -> Effect<Self, E, R> {
        let validate = Arc::new(validate);
        let dispose = Arc::new(dispose);
        Effect::new(move |env: Arc<R>, context, finish| {
            let rejection_tail = match scope.reserve_registration_cleanup() {
                Ok(tail) => tail,
                Err(error) => {
                    let mapper = scope.authority().map(|(_, mapper)| mapper);
                    return runtime::finish(finish, runtime::frame_capacity_failure(mapper, error));
                }
            };
            let controls = match prepare_controls() {
                Ok(controls) => controls,
                Err(error) => return runtime::finish(finish, Exit::Fail(error)),
            };
            let close_context = match context.try_protected_context() {
                Ok(context) => context,
                Err(error) => {
                    let failure = Self::controls_failure(&controls, &scope, error);
                    return runtime::finish(finish, failure);
                }
            };
            let cancellation = match Self::bind_control_cancellation(&controls, &context) {
                Ok(cancellation) => cancellation,
                Err(error) => {
                    return runtime::finish(
                        finish,
                        Self::control_cancellation_failure(&controls, error),
                    );
                }
            };
            let create_env = Arc::clone(&env);
            let validate_env = Arc::clone(&env);
            let dispose_env = Arc::clone(&env);
            let spawn_env = Arc::clone(&env);
            let now_env = env;
            let create = create.clone();
            let validate = Arc::clone(&validate);
            let dispose = Arc::clone(&dispose);
            let pool = Self {
                inner: Arc::new(Inner {
                    state: Mutex::new(State {
                        closed: false,
                        resources: usize::default(),
                        capacity,
                        idle: controls.idle,
                        shutdown_queue: Some(controls.shutdown),
                        diagnostics: Some(controls.diagnostics),
                        shutdown_cleanup: controls.shutdown_cleanup,
                        shutdown: Shutdown::Open,
                        population: controls.population,
                    }),
                    changed: controls.changed,
                    shutdown_changed: controls.shutdown_changed,
                    acquiring: controls.gate,
                    prepared_storage: controls.prepared_storage,
                    cancellation,
                    ttl: idle_ttl,
                    now: Arc::new(move || now_env.clock().now()),
                    spawn: Arc::new(move |task| {
                        use crate::TaskSpawner;
                        spawn_env.task_spawner().spawn(task)
                    }),
                    create: Arc::new(move |context, finish| {
                        Self::create_resource(&create, &create_env, context, finish)
                    }),
                    validate: Arc::new(move |entry, context, finish| {
                        Self::validate_resource(
                            validate.as_ref(),
                            &validate_env,
                            entry,
                            context,
                            finish,
                        )
                    }),
                    dispose: Arc::new(move |value, context, finish| {
                        dispose(value).execute(dispose_env.clone(), context, finish)
                    }),
                }),
            };
            let close = pool.clone();
            let abandoned = pool.clone();
            let finalizer = Registered::with_abandon(
                move |finish| {
                    Step::suspended(Box::pin(async move {
                        let cleanup = close.shutdown_owned(close_context).await;
                        runtime::finish(finish, cleanup)
                    }))
                },
                move || abandoned.abandon(),
            );
            scope.register_or_release(finalizer, pool, rejection_tail, finish)
        })
    }
    ///
    /// # Returns
    /// Type: `()`.
    fn abandon(&self) {
        self.abandon_entry(None);
    }
    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `entry` (`Option<EntryRef<T, E>>`): Stored record or event selected for this transition.
    ///
    /// # Returns
    /// Type: `()`.
    fn abandon_entry(&self, entry: Option<EntryRef<T, E>>) {
        {
            let mut state = self
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state.closed = true;
            if let Some(diagnostics) = &mut state.diagnostics {
                diagnostics.push_reserved(PoolDiagnostic {
                    reason: LibraryDefect::ScopeOwnerDropped,
                    _reservation: None,
                });
            }
            if let Some(entry) = entry {
                state.idle.push_back(entry);
            }
        }
        self.inner.acquiring.close();
        let _ = self.inner.cancellation.request();
        self.inner.changed.notify();
    }
    /// Evaluates the resource factory with its pre-held terminal storage and current execution context.
    async fn create_value(&self, context: &Context, reserve: Evaluation<T, E>) -> Exit<T, E> {
        let entry = |finish| (self.inner.create)(context, finish);
        match reserve {
            Some(reserve) => runtime::evaluate_raw_reserved(context, reserve, entry).await,
            None => runtime::evaluate_raw_with(context, entry).await,
        }
    }

    /// Runs a typed nested callback using reserved evaluation storage when selected, preserving its complete outcome.
    async fn evaluate<A: Send + 'static>(
        context: &Context,
        reserve: Evaluation<A, E>,
        entry: impl FnOnce(Finish<A, E>) -> Step,
    ) -> Exit<A, E> {
        match reserve {
            Some(reserve) => runtime::evaluate_context_reserved(context, reserve, entry).await,
            None => runtime::evaluate_context_with(context, entry).await,
        }
    }

    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `entry` (`EntryRef<T, E>`): Stored record or event selected for this transition.
    /// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
    ///
    /// # Returns
    /// Type: `Exit<(), E>`.
    /// Returns `Exit<(), E>`.
    async fn dispose_entry(&self, entry: EntryRef<T, E>, context: &Context) -> Exit<(), E> {
        let Some(mut disposal) = entry.take_disposal() else {
            return if entry
                .value
                .read()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .is_none()
            {
                Exit::Success(())
            } else {
                Exit::Die(Defect::from(LibraryDefect::MissingInterpreterOutcome))
            };
        };
        // Both contexts were admitted before create. Retarget the pair before
        // extracting T; refusal keeps the original isolated authorities and is
        // composed with the destructor's actual outcome below.
        let retarget = Context::update_cleanup_trace_pair_from(
            &mut disposal.context,
            &mut disposal.operation,
            context,
        );
        let operation = disposal.operation;
        let result = AssertUnwindSafe(async {
            Self::evaluate(&disposal.context, disposal.evaluation, |finish| {
                // The owning entry keeps T until evaluator admission succeeds.
                let value = entry
                    .value
                    .write()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take();
                match value {
                    Some(value) => (self.inner.dispose)(value, operation, finish),
                    None => runtime::finish(finish, Exit::Success(())),
                }
            })
            .await
        })
        .catch_unwind()
        .await
        .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
        drop(entry);
        match retarget {
            Ok(()) => result,
            Err(error) => {
                let refused = self.context_failure(error);
                outcome::append_cleanup(result, refused)
            }
        }
    }

    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `entry` (`EntryRef<T, E>`): Stored record or event selected for this transition.
    /// - `retire` (`bool`): The retire supplied to this operation.
    /// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
    ///
    /// # Returns
    /// Type: `Exit<(), E>`.
    /// Returns `Exit<(), E>`.
    async fn return_entry(
        &self,
        entry: EntryRef<T, E>,
        retire: bool,
        context: Context,
        reserve: CleanupReservation<E>,
    ) -> Exit<(), E> {
        let returned = catch_unwind(AssertUnwindSafe(|| (self.inner.now)()));
        if !retire && let Ok(returned_time) = returned.as_ref() {
            *entry
                .returned
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = *returned_time;
            let mut state = self
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let excess = match state.capacity {
                PoolCapacity::Unbounded => false,
                PoolCapacity::Bounded(limit) => state.resources > limit.get(),
            };
            if !state.closed && !excess {
                state.idle.push_back(entry);
                drop(state);
                self.inner.changed.notify();
                return Exit::Success(());
            }
        }
        let cleanup = self.dispose_entry(entry, &context).await;
        match returned {
            Ok(_) => Self::retain_cleanup(cleanup, reserve),
            Err(panic) => {
                Self::append_cleanup(Exit::Die(Defect::from_panic(panic)), cleanup, reserve)
            }
        }
    }
    /// Acquires one lease generation and its separate primary, scope-finalizer, and abandonment owners before publication.
    fn reserve_lease_control(&self) -> Result<LeaseReservation<T, E>, MemoryError> {
        let primary = match &self.inner.prepared_storage {
            Some(storage) => LeaseControl::prepared(storage.leases.checkout()?.share()),
            None => LeaseControl::Ordinary(Arc::new(LeaseInner::new(
                LeaseState::ended(),
                PoolSignal::ordinary(),
            ))),
        };
        Ok(LeaseReservation {
            finalizer: primary.try_clone()?,
            abandonment: primary.try_clone()?,
            primary,
        })
    }

    /// Reserves nested validation terminal controls before selecting or creating a lease.
    fn reserve_lease_validation(
        &self,
        idle_empty: bool,
    ) -> Result<Evaluation<bool, E>, MemoryError> {
        if idle_empty {
            Ok(None)
        } else {
            self.inner
                .prepared_storage
                .as_ref()
                .map(|storage| PreparedNestedReservation::reserve(&storage.evaluation_frames))
                .transpose()
        }
    }

    /// Claims FIFO idle ownership or a new physical resource slot under pool state, with lease and cleanup controls already admitted.
    fn select_lease(&self, turn: &mut Option<AcquisitionPermit>) -> LeaseSelectionFlow<T, E> {
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.closed {
            return std::ops::ControlFlow::Break(Exit::Die(Defect::from(
                LibraryDefect::PoolClosed,
            )));
        }
        let room = match state.capacity {
            PoolCapacity::Unbounded => true,
            PoolCapacity::Bounded(limit) => state.resources < limit.get(),
        };
        let selection = if state.idle.len() == 0 && !room {
            None
        } else {
            let control = match self.reserve_lease_control() {
                Ok(control) => control,
                Err(error) => {
                    drop(state);
                    drop(turn.take());
                    return std::ops::ControlFlow::Break(self.context_failure(error));
                }
            };
            let first_cleanup = match self.reserve_cleanup() {
                Ok(cleanup) => cleanup,
                Err(error) => {
                    drop(state);
                    drop(control);
                    drop(turn.take());
                    return std::ops::ControlFlow::Break(self.context_failure(error));
                }
            };
            let second_cleanup = match self.reserve_cleanup() {
                Ok(cleanup) => cleanup,
                Err(error) => {
                    drop(state);
                    drop(control);
                    drop(first_cleanup);
                    drop(turn.take());
                    return std::ops::ControlFlow::Break(self.context_failure(error));
                }
            };
            let cleanup = [first_cleanup, second_cleanup];
            let validation = self.reserve_lease_validation(state.idle.len() == 0);
            let validation = match validation {
                Ok(validation) => validation,
                Err(error) => {
                    drop(state);
                    drop(control);
                    drop(cleanup);
                    drop(turn.take());
                    return std::ops::ControlFlow::Break(self.context_failure(error));
                }
            };
            if let Some(entry) = state.idle.pop_front() {
                drop(state);
                Some((Ok((entry, validation)), control, cleanup))
            } else {
                let Some(count) = state.resources.checked_add(NonZeroUsize::MIN.get()) else {
                    drop(state);
                    drop(control);
                    drop(cleanup);
                    drop(turn.take());
                    return std::ops::ControlFlow::Break(Exit::Die(Defect::from(
                        LibraryDefect::PoolCountOverflow,
                    )));
                };
                let mut slot = match &self.inner.prepared_storage {
                    Some(storage) => match Slot::reserve(storage) {
                        Ok(slot) => slot,
                        Err(error) => {
                            drop(state);
                            drop(control);
                            drop(cleanup);
                            drop(turn.take());
                            return std::ops::ControlFlow::Break(Exit::Fail((storage.on_error)(
                                PreparedSemaphoreError::Memory(error),
                            )));
                        }
                    },
                    None => Slot::ordinary(),
                };
                state.resources = count;
                slot.ownership.pool = Arc::downgrade(&self.inner);
                drop(state);
                Some((Err(slot), control, cleanup))
            }
        };
        std::ops::ControlFlow::Continue(selection)
    }

    /// Creates a resource for the admitted slot before transferring it into the selected lease controls.
    async fn create_lease(
        &self,
        slot: Slot<T, E>,
        control: LeaseReservation<T, E>,
        cleanup: [CleanupReservation<E>; 2],
        context: &Context,
    ) -> Exit<LeaseClaim<T, E>, E> {
        let mut slot = match slot.admit(context) {
            Ok(slot) => slot,
            Err(error) => return self.context_failure(error),
        };
        let created = AssertUnwindSafe(self.create_value(context, slot.slot.evaluation.take()))
            .catch_unwind()
            .await
            .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
        match created.into_failure() {
            Ok(value) => Exit::Success(LeaseClaim {
                entry: slot.install(value),
                control,
                cleanup,
            }),
            Err(failure) => {
                drop(slot);
                failure
            }
        }
    }

    /// Checks expiry and user validation before publication; invalid entries are disposed with retained cleanup ownership.
    async fn validate_lease(
        &self,
        entry: EntryRef<T, E>,
        reservation: Evaluation<bool, E>,
        control: LeaseReservation<T, E>,
        cleanup_reserves: [CleanupReservation<E>; 2],
        context: &Context,
    ) -> std::ops::ControlFlow<Exit<LeaseClaim<T, E>, E>> {
        let validation = AssertUnwindSafe(async {
            let expired = self.inner.ttl.is_some_and(|ttl| {
                (self.inner.now)().saturating_sub(
                    *entry
                        .returned
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner),
                ) >= ttl
            });
            if expired {
                Exit::Success(false)
            } else {
                Self::evaluate(context, reservation, |finish| {
                    (self.inner.validate)(&entry, context, finish)
                })
                .await
            }
        })
        .catch_unwind()
        .await
        .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
        match validation {
            Exit::Success(true) => {
                return std::ops::ControlFlow::Break(Exit::Success(LeaseClaim {
                    entry,
                    control,
                    cleanup: cleanup_reserves,
                }));
            }
            Exit::Success(false) => {
                let cleanup = self.dispose_entry(entry, context).await;
                if let Err(failure) = cleanup.into_failure() {
                    return std::ops::ControlFlow::Break(failure);
                }
            }
            failure @ (Exit::Fail(_)
            | Exit::Die(_)
            | Exit::Interrupted
            | Exit::FinalizationFailed(_)) => {
                let cleanup = self.dispose_entry(entry, context).await;
                let [reserve, _] = cleanup_reserves;
                return std::ops::ControlFlow::Break(Self::append_cleanup(
                    failure.into_failure().err().unwrap_or(Exit::Interrupted),
                    cleanup,
                    reserve,
                ));
            }
        }
        std::ops::ControlFlow::Continue(())
    }

    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
    ///
    /// # Returns
    /// Type: `Exit<LeaseClaim<T, E>, E>`.
    async fn acquire_entry(&self, context: Context) -> Exit<LeaseClaim<T, E>, E> {
        if self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .closed
        {
            return Exit::Die(Defect::from(LibraryDefect::PoolClosed));
        }
        let mut turn = None;
        loop {
            if turn.is_none() {
                let cancellation = match context.cancellation.try_clone() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return self.context_failure(error),
                };
                turn = Some(
                    match self
                        .inner
                        .acquiring
                        .enter(cancellation)
                        .await
                        .into_failure()
                    {
                        Ok(permit) => permit,
                        Err(failure) => return failure,
                    },
                );
            }
            if context.cancelled() {
                return Exit::Interrupted;
            }
            let selection = match self.select_lease(&mut turn) {
                std::ops::ControlFlow::Continue(selection) => selection,
                std::ops::ControlFlow::Break(failure) => return failure,
            };
            match selection {
                Some((Err(slot), control, cleanup)) => {
                    drop(turn.take());
                    return self.create_lease(slot, control, cleanup, &context).await;
                }
                Some((Ok((entry, reservation)), control, cleanup_reserves)) => {
                    drop(turn.take());
                    if let std::ops::ControlFlow::Break(outcome) = self
                        .validate_lease(entry, reservation, control, cleanup_reserves, &context)
                        .await
                    {
                        return outcome;
                    }
                }
                None => {
                    // Only the FIFO permit holder waits for a returned resource.
                    let changed = self.inner.changed.wait_observer(|| {
                        let state = self
                            .inner
                            .state
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        state.closed
                            || state.idle.len() != 0
                            || match state.capacity {
                                PoolCapacity::Unbounded => true,
                                PoolCapacity::Bounded(limit) => state.resources < limit.get(),
                            }
                    });
                    let cancelled = match Self::cancellation_wait(&context.cancellation) {
                        Ok(cancelled) => cancelled,
                        Err(error) => {
                            drop(turn.take());
                            return self.context_failure(error);
                        }
                    };
                    match select(std::pin::pin!(changed), std::pin::pin!(cancelled)).await {
                        Either::Left((Ok(()), _)) => {}
                        Either::Left((Err(error), _)) => {
                            drop(turn.take());
                            return self.context_failure(error);
                        }
                        Either::Right(((), _)) => return Exit::Interrupted,
                    }
                }
            }
        }
    }
    /// Registers canonical lease return in the containing scope before publishing the lease; refusal preserves awaited cleanup.
    async fn complete_acquired_lease(
        self,
        claim: LeaseClaim<T, E>,
        scope: &Scope<E>,
        acquisition: (Context, Context, Cancellation),
        context: &Context,
        finish: Finish<PoolLease<T, E>, E>,
    ) -> Step {
        let pool = self;
        let (cleanup_context, interrupted_context, _operation) = acquisition;
        let LeaseClaim {
            entry,
            control,
            cleanup: [acquisition_cleanup, lease_cleanup],
        } = claim;
        let state = LeaseState {
            entry: Some((entry, lease_cleanup)),
            phase: LeasePhase::Open,
        };
        let LeaseReservation {
            primary,
            finalizer,
            abandonment,
        } = control;
        *primary
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = state;
        let owned = PoolLease {
            inner: finalizer,
            pool: pool.clone(),
        };
        let abandoned = PoolLease {
            inner: abandonment,
            pool: pool.clone(),
        };
        let lease = PoolLease {
            inner: primary,
            pool,
        };
        let finalizer = Registered::with_abandon(
            move |finish| {
                Step::suspended(Box::pin(async move {
                    let result = owned.finalize(cleanup_context, LeaseWait::Scope).await;
                    runtime::finish(finish, result)
                }))
            },
            move || abandoned.abandon(),
        );
        match scope.try_register(finalizer) {
            Err(finalizer) => finalizer.execute(runtime::continuation(move |cleanup| {
                runtime::finish(
                    finish,
                    Self::append_cleanup(
                        Exit::Die(Defect::from(LibraryDefect::ScopeRegistrationClosed)),
                        cleanup,
                        acquisition_cleanup,
                    ),
                )
            })),
            Ok(())
                if context.cancelled()
                    || lease
                        .pool
                        .inner
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .closed =>
            {
                let cleanup = lease
                    .finalize(interrupted_context, LeaseWait::InterruptedAcquisition)
                    .await;
                runtime::finish(
                    finish,
                    Self::append_cleanup(Exit::Interrupted, cleanup, acquisition_cleanup),
                )
            }
            Ok(()) => runtime::finish(finish, Exit::Success(lease)),
        }
    }

    /// Acquire a resource and register the matching release obligation.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `scope` (`Scope<E>`): Owner that joins child work and releases resources at close.
    ///
    /// # Returns
    /// Type: `Effect<PoolLease<T, E>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn acquire<R: Send + Sync + 'static>(
        &self,
        scope: Scope<E>,
    ) -> Effect<PoolLease<T, E>, E, R> {
        let pool = self.clone();
        Effect::new(move |_, context, finish| {
            let pool = pool.clone();
            let scope = match scope.try_clone() {
                Ok(scope) => scope,
                Err(error) => return runtime::finish(finish, pool.context_failure(error)),
            };
            Step::suspended(Box::pin(async move {
                if pool
                    .inner
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .closed
                {
                    return runtime::finish(
                        finish,
                        Exit::Die(Defect::from(LibraryDefect::PoolClosed)),
                    );
                }
                // Both completion paths own cleanup protection before a create
                // or idle-entry transfer can establish a live lease obligation.
                let cleanup_context = match context.try_protected_context() {
                    Ok(context) => context,
                    Err(error) => return runtime::finish(finish, pool.context_failure(error)),
                };
                let interrupted_context = match context.try_protected_context() {
                    Ok(context) => context,
                    Err(error) => return runtime::finish(finish, pool.context_failure(error)),
                };
                let cancelled = match Self::cancellation_wait(&context.cancellation) {
                    Ok(cancelled) => cancelled,
                    Err(error) => {
                        return runtime::finish(finish, pool.context_failure(error));
                    }
                };
                let operation = match pool.inner.cancellation.child() {
                    Ok(operation) => operation,
                    Err(error) => {
                        drop(cancelled);
                        return runtime::finish(finish, pool.context_failure(error));
                    }
                };
                let origin = match pool.reserve_parallel() {
                    Ok(origin) => origin,
                    Err(error) => {
                        drop(operation);
                        drop(cancelled);
                        return runtime::finish(finish, pool.context_failure(error));
                    }
                };
                let child = match operation
                    .try_clone()
                    .and_then(|operation| Self::parallel_context(&context, operation, origin))
                {
                    Ok(child) => child,
                    Err(error) => return runtime::finish(finish, pool.context_failure(error)),
                };
                let acquired = match select(
                    std::pin::pin!(pool.acquire_entry(child)),
                    std::pin::pin!(cancelled),
                )
                .await
                {
                    Either::Left((outcome, _)) => outcome,
                    Either::Right(((), remaining)) => {
                        let _ = operation.request();
                        remaining.await
                    }
                };
                operation.unlink();
                match acquired.into_failure() {
                    Err(failure) => runtime::finish(finish, failure),
                    Ok(claim) => {
                        pool.complete_acquired_lease(
                            claim,
                            &scope,
                            (cleanup_context, interrupted_context, operation),
                            &context,
                            finish,
                        )
                        .await
                    }
                }
            }))
        })
    }
    /// Change the pool’s permitted resource count under its ownership rules.
    ///
    /// # Type parameters
    /// - `T`: Value or item type. Bound: `Send + Sync + 'static`.
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `capacity` (`PoolCapacity`): The caller-supplied capacity bound.
    ///
    /// # Returns
    /// Type: `Effect<(), E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn set_capacity<R: Send + Sync + 'static>(
        &self,
        capacity: PoolCapacity,
    ) -> Effect<(), E, R> {
        let pool = self.clone();
        Effect::ready(move |_, _| {
            let mut state = pool
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.closed {
                return Exit::Die(Defect::from(LibraryDefect::PoolClosed));
            }
            if let AcquisitionGate::Prepared(_, limit, on_error) = &pool.inner.acquiring
                && !matches!(capacity, PoolCapacity::Bounded(size) if size <= *limit)
            {
                drop(state);
                return Exit::Fail(on_error(PreparedSemaphoreError::Semaphore(
                    SemaphoreError::CapacityExceeded,
                )));
            }
            state.capacity = capacity;
            drop(state);
            pool.inner.changed.notify();
            Exit::Success(())
        })
    }
    /// Check whether the pool has an idle resource available for reuse.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `predicate` (`impl Fn(&T) -> bool + Send + Sync + 'static`): The condition used to select or validate values.
    ///
    /// # Returns
    /// Type: `Effect<bool, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn exists_idle<R: Send + Sync + 'static>(
        &self,
        predicate: impl Fn(&T) -> bool + Send + Sync + 'static,
    ) -> Effect<bool, E, R> {
        let pool = self.clone();
        Effect::ready(move |_, context| {
            let idle = {
                let state = pool
                    .inner
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if state.closed {
                    return Exit::Die(Defect::from(LibraryDefect::PoolClosed));
                }
                match state
                    .idle
                    .iter()
                    .map(EntryRef::try_clone)
                    .collect::<Result<Vec<_>, _>>()
                {
                    Ok(idle) => idle,
                    Err(error) => return pool.context_failure(error),
                }
            };
            let found = Self::idle_matches(&idle, &predicate);
            if context.cancelled() {
                Exit::Interrupted
            } else {
                Exit::Success(found)
            }
        })
    }
    /// Inspect idle entries with startup-reserved snapshot storage. Refuse before
    /// invoking the predicate if the snapshot cannot hold the whole idle set.
    pub fn exists_idle_prepared<R: Send + Sync + 'static>(
        &self,
        snapshots: Arc<PreparedPoolSnapshots<T, E>>,
        predicate: impl Fn(&T) -> bool + Send + Sync + 'static,
        on_error: impl Fn(MemoryError) -> E + Send + Sync + 'static,
    ) -> Effect<bool, E, R> {
        let pool = self.clone();
        Effect::ready(move |_, context| {
            let slot = match snapshots.slots.checkout() {
                Ok(slot) => slot,
                Err(error) => return Exit::Fail(on_error(error)),
            };
            let mut idle = std::mem::DropGuard::new(slot, |mut slot| slot.clear());
            {
                let state = pool
                    .inner
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if state.closed {
                    return Exit::Die(Defect::from(LibraryDefect::PoolClosed));
                }
                if state.idle.len() > idle.capacity() {
                    drop(state);
                    drop(idle);
                    return Exit::Fail(on_error(MemoryError::NoSlot));
                }
                let copied = (|| {
                    for entry in state.idle.iter() {
                        idle.push_reserved(entry.try_clone()?);
                    }
                    Ok::<_, MemoryError>(())
                })();
                if let Err(error) = copied {
                    drop(state);
                    drop(idle);
                    return Exit::Fail(on_error(error));
                }
            }
            let found = Self::idle_matches(idle.as_slice(), &predicate);
            if context.cancelled() {
                Exit::Interrupted
            } else {
                Exit::Success(found)
            }
        })
    }

    /// Checks whether the observed idle-entry identity still matches the selected FIFO position.
    fn idle_matches(entries: &[EntryRef<T, E>], predicate: &impl Fn(&T) -> bool) -> bool {
        entries.iter().any(|entry| {
            entry
                .value
                .read()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .as_ref()
                .is_some_and(predicate)
        })
    }
    /// Submits each admitted population task and resolves its acceptance/refusal handshake without losing provisional completion.
    fn dispatch_population_jobs(
        &self,
        jobs: &mut WorkList<PendingPopulation<T, E>>,
        context: &Context,
    ) {
        for mut pending in jobs.drain() {
            let job = &pending.job;
            let Some(slot) = pending.slot.take() else {
                continue;
            };
            let cleanup = pending.cleanup.take();
            let operation = match pending.cancellation.try_clone() {
                Ok(operation) => operation,
                Err(error) => {
                    job.finish_dispatch(Some(Defect::from(error)));
                    continue;
                }
            };
            let child_context = match operation.try_clone().and_then(|operation| {
                Self::parallel_context(context, operation, pending.origin.take())
            }) {
                Ok(context) => context,
                Err(error) => {
                    job.finish_dispatch(Some(Defect::from(error)));
                    continue;
                }
            };
            let Some(worker_job) = pending.worker_job.take() else {
                job.finish_dispatch(Some(Defect::from(MemoryError::UnsupportedRunContract)));
                continue;
            };
            let worker = PopulationWorker {
                pool: self.clone(),
                job: worker_job,
                slot,
                cleanup,
                context: child_context,
                operation,
            };
            let task = match worker.task(pending.task.take()) {
                Ok(task) => task,
                Err(error) => {
                    job.finish_dispatch(Some(Defect::from(error)));
                    continue;
                }
            };
            let rejection = match catch_unwind(AssertUnwindSafe(|| (self.inner.spawn)(task))) {
                Ok(result) => result.err(),
                Err(panic) => Some(Defect::from_panic(panic)),
            };
            job.finish_dispatch(rejection);
        }
    }

    /// Waits for accepted population settlements with pre-held observations and accumulates their cleanup failures.
    async fn observe_population_jobs<F: Future<Output = ()>>(
        relevant: &mut WorkList<PopulationObservation<E>>,
        mut cancelled: std::pin::Pin<&mut F>,
        population_cleanup: CleanupReservation<E>,
        interrupted_cleanup: CleanupReservation<E>,
    ) -> Exit<(), E> {
        let mut primary = population_cleanup;
        let mut accumulated = None;
        for observation in relevant.drain() {
            match select(std::pin::pin!(observation.wait()), cancelled.as_mut()).await {
                Either::Left((Ok(()), _)) => {
                    if let Some(completed) = observation.job.take()
                        && !matches!(completed, Exit::Success(()))
                    {
                        accumulated = Some(match accumulated {
                            Some(accumulator) => PoolCleanup::append(accumulator, completed),
                            None => PoolCleanup::new(completed, primary.take()),
                        });
                    }
                }
                Either::Left((Err(error), _)) => {
                    let completed = accumulated.map_or(Exit::Success(()), PoolCleanup::finish);
                    let failure = Exit::Die(Defect::from(error));
                    return Self::append_cleanup(failure, completed, interrupted_cleanup);
                }
                Either::Right(((), _)) => {
                    let completed = accumulated.map_or(Exit::Success(()), PoolCleanup::finish);
                    return Self::append_cleanup(Exit::Interrupted, completed, interrupted_cleanup);
                }
            }
        }
        accumulated.map_or(Exit::Success(()), PoolCleanup::finish)
    }

    /// Reserves rows, job controls, resource slots, observers, cleanup, and task frames before dispatching any population work.
    fn reserve_population_jobs(
        &self,
        state: &mut State<T, E>,
        new_jobs: usize,
        relevant: &mut WorkList<PopulationObservation<E>>,
        jobs: &mut WorkList<PendingPopulation<T, E>>,
    ) -> Result<CleanupReservation<E>, MemoryError> {
        if self.inner.prepared_storage.is_none() {
            let observed = state
                .population
                .len()
                .checked_add(new_jobs)
                .ok_or(MemoryError::ArithmeticOverflow)?;
            relevant.try_reserve_additional(observed)?;
            jobs.try_reserve_additional(new_jobs)?;
            state.population.try_reserve_additional(new_jobs)?;
        }
        for job in state.population.iter() {
            relevant.push_reserved(PopulationObservation::new(job.try_clone()?)?);
        }
        for _ in 0..new_jobs {
            let (job, slot) = match &self.inner.prepared_storage {
                Some(storage) => (
                    PopulationJob::prepared(storage.controls.checkout()?.share()),
                    Slot::reserve(storage)?,
                ),
                None => (
                    PopulationJob::Ordinary(Arc::new(OrdinaryPopulation::new(
                        PoolSignal::ordinary(),
                    ))),
                    Slot::ordinary(),
                ),
            };
            relevant.push_reserved(PopulationObservation::new(job.try_clone()?)?);
            let registry_job = job.try_clone()?;
            let worker_job = job.try_clone()?;
            jobs.push_reserved(PendingPopulation {
                job,
                registry_job: Some(registry_job),
                worker_job: Some(worker_job),
                slot: Some(slot),
                cleanup: self.reserve_cleanup()?,
                cancellation: self.inner.cancellation.child()?,
                origin: self.reserve_parallel()?,
                task: self.reserve_population_task()?,
                committed: false,
            });
        }
        self.reserve_cleanup()
    }

    /// Admits the whole population call before worker factories run, rolling back partial physical ownership on refusal.
    fn admit_population_call(
        &self,
        target: usize,
        context: &Context,
        relevant: &mut WorkList<PopulationObservation<E>>,
        jobs: &mut WorkList<PendingPopulation<T, E>>,
    ) -> PopulationAdmission<E> {
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.closed {
            return std::ops::ControlFlow::Break(PopulationRefusal {
                kind: PopulationRefusalKind::Defect(LibraryDefect::PoolClosed),
                cleanup: None,
            });
        }
        let maximum = match state.population_target(target) {
            Ok(maximum) => maximum,
            Err(defect) => {
                return std::ops::ControlFlow::Break(PopulationRefusal {
                    kind: PopulationRefusalKind::Defect(defect),
                    cleanup: None,
                });
            }
        };
        let new_jobs = maximum.saturating_sub(state.resources);
        if self.inner.prepared_storage.is_some() && new_jobs > state.population.remaining() {
            drop(state);
            return std::ops::ControlFlow::Break(PopulationRefusal {
                kind: PopulationRefusalKind::Memory(MemoryError::NoSlot),
                cleanup: None,
            });
        }
        let admission = self.reserve_population_jobs(&mut state, new_jobs, relevant, jobs);
        let first_cleanup = match admission {
            Ok(cleanup) => cleanup,
            Err(error) => {
                drop(state);
                return std::ops::ControlFlow::Break(PopulationRefusal {
                    kind: PopulationRefusalKind::Memory(error),
                    cleanup: None,
                });
            }
        };
        let second_cleanup = match self.reserve_cleanup() {
            Ok(cleanup) => cleanup,
            Err(error) => {
                drop(state);
                drop(first_cleanup);
                return std::ops::ControlFlow::Break(PopulationRefusal {
                    kind: PopulationRefusalKind::Memory(error),
                    cleanup: None,
                });
            }
        };
        let cleanup = [first_cleanup, second_cleanup];
        if context.cancelled() {
            drop(state);
            drop(cleanup);
            return std::ops::ControlFlow::Break(PopulationRefusal {
                kind: PopulationRefusalKind::Interrupted,
                cleanup: None,
            });
        }
        if jobs
            .iter()
            .any(|pending| pending.registry_job.is_none() || pending.worker_job.is_none())
        {
            drop(state);
            return std::ops::ControlFlow::Break(PopulationRefusal {
                kind: PopulationRefusalKind::Memory(MemoryError::UnsupportedRunContract),
                cleanup: Some(cleanup),
            });
        }
        for pending in jobs.iter_mut() {
            // new_jobs is bounded by maximum - state.resources.
            state.resources += NonZeroUsize::MIN.get();
            if let Some(job) = pending.registry_job.take() {
                state.population.push_reserved(job);
            }
            if let Some(slot) = &mut pending.slot {
                slot.ownership.pool = Arc::downgrade(&self.inner);
                pending.committed = true;
            }
        }
        drop(state);
        std::ops::ControlFlow::Continue(cleanup)
    }

    /// Detaches acknowledged population records and retires their owners outside the pool state gate.
    fn retire_observed_population(&self, mut retired: WorkList<PopulationJob<E>>) {
        let mut detached = None;
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut index = 0;
        while index < state.population.len() {
            if state
                .population
                .iter()
                .nth(index)
                .is_some_and(|job| job.observed())
            {
                if let Some(job) = state.population.remove(index) {
                    match job {
                        PopulationJob::Ordinary(job) => {
                            // A registry owner departs once; its initially empty link
                            // cannot belong to another detached list.
                            let mut link = job
                                .retired_next
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner);
                            *link = detached.take();
                            drop(link);
                            detached = Some(job);
                        }
                        job @ PopulationJob::Prepared(_) => retired.push_reserved(job),
                    }
                }
            } else {
                index += 1;
            }
        }
        drop(state);
        drop(retired);
        retire_ordinary_population(detached);
    }

    /// Populate the pool toward the requested size through its task provider.
    ///
    /// # Type parameters
    /// - `T`: Value or item type. Bound: `Send + Sync + 'static`.
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `target` (`usize`): The target supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<(), E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn ensure_size<R: Send + Sync + 'static>(&self, target: usize) -> Effect<(), E, R> {
        let pool = self.clone();
        Effect::new(move |_, context, finish| {
            let pool = pool.clone();
            Step::composed(Box::pin(async move {
                let work = async {
                    if pool.inner.prepared_storage.is_some() {
                        let state = pool
                            .inner
                            .state
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        if state.closed {
                            return Exit::Die(Defect::from(LibraryDefect::PoolClosed));
                        }
                        let target_limit = match state.population_target(target) {
                            Ok(limit) => limit,
                            Err(defect) => return Exit::Die(Defect::from(defect)),
                        };
                        if state.resources >= target_limit && state.population.len() == 0 {
                            return Exit::Success(());
                        }
                    }
                    let (mut relevant, mut jobs, retired) = match &pool.inner.prepared_storage {
                        Some(storage) => {
                            let admitted = (|| {
                                Ok((
                                    WorkList::checkout(&storage.observations)?,
                                    WorkList::checkout(&storage.jobs)?,
                                    WorkList::checkout(&storage.references)?,
                                ))
                            })();
                            match admitted {
                                Ok(work) => work,
                                Err(error) => {
                                    return Exit::Fail((storage.on_error)(
                                        PreparedSemaphoreError::Memory(error),
                                    ));
                                }
                            }
                        }
                        None => (
                            WorkList::default(),
                            WorkList::default(),
                            WorkList::default(),
                        ),
                    };
                    let cancelled = match Self::cancellation_wait(&context.cancellation) {
                        Ok(cancelled) => cancelled,
                        Err(error) => return pool.context_failure(error),
                    };
                    let [population_cleanup, interrupted_cleanup] = match pool
                        .admit_population_call(target, &context, &mut relevant, &mut jobs)
                    {
                        std::ops::ControlFlow::Continue(cleanup) => cleanup,
                        std::ops::ControlFlow::Break(PopulationRefusal {
                            kind: PopulationRefusalKind::Defect(defect),
                            ..
                        }) => return Exit::Die(Defect::from(defect)),
                        std::ops::ControlFlow::Break(PopulationRefusal {
                            kind: PopulationRefusalKind::Interrupted,
                            ..
                        }) => return Exit::Interrupted,
                        std::ops::ControlFlow::Break(PopulationRefusal {
                            kind: PopulationRefusalKind::Memory(error),
                            cleanup,
                        }) => {
                            drop(relevant);
                            drop(jobs);
                            drop(retired);
                            drop(cancelled);
                            let outcome = pool.context_failure(error);
                            drop(cleanup);
                            return outcome;
                        }
                    };
                    let mut cancelled = std::pin::pin!(cancelled);
                    // Unwind and cancellation retire any observed records without dropping
                    // payloads under the registry gate.
                    let _retire_observed = std::mem::DropGuard::new(retired, |retired| {
                        pool.retire_observed_population(retired);
                    });
                    // All real slots and completion owners exist before dispatch.
                    pool.dispatch_population_jobs(&mut jobs, &context);
                    Self::observe_population_jobs(
                        &mut relevant,
                        cancelled.as_mut(),
                        population_cleanup,
                        interrupted_cleanup,
                    )
                    .await
                };
                let outcome = AssertUnwindSafe(work)
                    .catch_unwind()
                    .await
                    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                runtime::finish(finish, outcome)
            }))
        })
    }
    /// Closes admission and claims canonical shutdown while retaining every idle resource and accepted population job.
    fn begin_shutdown(&self) -> Option<ShutdownIdle<T, E>> {
        {
            let mut state = self
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            match state.shutdown {
                Shutdown::Open => {
                    state.closed = true;
                    state.shutdown = Shutdown::Closing;
                    state.shutdown_queue.take().map(|spare| {
                        (
                            std::mem::replace(&mut state.idle, spare),
                            std::mem::take(&mut state.shutdown_cleanup),
                        )
                    })
                }
                Shutdown::Closing | Shutdown::Closed(_) => None,
            }
        }
    }

    /// Waits for canonical shutdown settlement using the selected mandatory or observer notification protocol.
    async fn wait_shutdown(&self, owning_scope: bool) -> Result<(), MemoryError> {
        let settled = || {
            matches!(
                self.inner
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .shutdown,
                Shutdown::Closed(_)
            )
        };
        if owning_scope {
            self.inner.shutdown_changed.wait_required(settled).await;
        } else {
            self.inner.shutdown_changed.wait_observer(settled).await?;
        }
        Ok(())
    }

    ///
    /// # Parameters
    /// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
    ///
    /// # Returns
    /// Type: `()`.
    async fn shutdown_start(
        &self,
        context: Context,
        owning_scope: bool,
    ) -> Result<(), MemoryError> {
        let idle = self.begin_shutdown();
        if let Some((mut idle, shutdown_cleanup)) = idle {
            let mut guard = ShutdownDriver {
                pool: self.clone(),
                settled: false,
            };
            let _ = self.inner.cancellation.request();
            self.inner.acquiring.close();
            self.inner.changed.notify();
            let mut cleanup = PoolCleanup::new(Exit::Success(()), shutdown_cleanup);
            while let Some(entry) = idle.pop_front() {
                cleanup = cleanup.append(self.dispose_entry(entry, &context).await);
            }
            loop {
                std::mem::swap(
                    &mut idle,
                    &mut self
                        .inner
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .idle,
                );
                while let Some(entry) = idle.pop_front() {
                    cleanup = cleanup.append(self.dispose_entry(entry, &context).await);
                }
                let ready = || {
                    let state = self
                        .inner
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    state.resources == 0 || state.idle.len() != 0
                };
                self.inner.changed.wait_required(ready).await;
                if self
                    .inner
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .resources
                    == 0
                {
                    break;
                }
            }
            let mut population = std::mem::take(
                &mut self
                    .inner
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .population,
            );
            for job in population.drain() {
                job.changed.wait_required(|| job.settled()).await;
                if let Some(outcome) = job.take() {
                    cleanup = cleanup.append(outcome);
                }
            }
            let diagnostics = self
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .diagnostics
                .take();
            if let Some(mut diagnostics) = diagnostics {
                for diagnostic in diagnostics.drain() {
                    cleanup = cleanup.append(Exit::Die(Defect::from(diagnostic.reason)));
                }
            }
            let outcome = cleanup.finish();
            self.inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .shutdown = Shutdown::Closed(Some(outcome));
            guard.settled = true;
            self.inner.cancellation.unlink();
            self.inner.shutdown_changed.notify();
        } else {
            self.wait_shutdown(owning_scope).await?;
        }
        Ok(())
    }
    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
    ///
    /// # Returns
    /// Type: `Exit<(), E>`.
    /// Returns `Exit<(), E>`.
    async fn shutdown_owned(&self, context: Context) -> Exit<(), E> {
        if let Err(error) = self.shutdown_start(context, true).await {
            return self.context_failure(error);
        }
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        match &mut state.shutdown {
            Shutdown::Closed(outcome) => outcome.take().unwrap_or(Exit::Success(())),
            Shutdown::Open | Shutdown::Closing => {
                Exit::Die(Defect::from(LibraryDefect::PoolShutdownDriverDropped))
            }
        }
    }
    /// Stop accepting new work and describe the settlement of owned work.
    ///
    /// # Type parameters
    /// - `T`: Value or item type. Bound: `Send + Sync + 'static`.
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Effect<PoolEndStatus, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn shutdown<R: Send + Sync + 'static>(&self) -> Effect<PoolEndStatus, E, R> {
        let pool = self.clone();
        effect_uninterruptible! { program: Effect::new(move |_, context, finish| {
            let pool = pool.clone();
            Step::suspended(Box::pin(async move {
                let context = match context.try_protected_context() {
                    Ok(context) => context,
                    Err(error) => return runtime::finish(finish, pool.context_failure(error)),
                };
                if let Err(error) = pool.shutdown_start(context, false).await {
                    return runtime::finish(finish, pool.context_failure(error));
                }
                let status = {
                    let state = pool
                        .inner
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    match &state.shutdown {
                        Shutdown::Closed(Some(Exit::Success(())) | None) => {
                            PoolEndStatus::Clean
                        }
                        Shutdown::Open
                        | Shutdown::Closing
                        | Shutdown::Closed(Some(
                            Exit::Fail(_)
                            | Exit::Die(_)
                            | Exit::Interrupted
                            | Exit::FinalizationFailed(_),
                        )) => PoolEndStatus::Failed,
                    }
                };
                runtime::finish(finish, Exit::Success(status))
            }))
        }), }
    }
}
/// Typed shutdown driver used by pool.
///
/// # Type parameters
/// - `T`: Value or item type. Bound or type: `Send + Sync + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct ShutdownDriver<T: Send + Sync + 'static, E: Send + 'static> {
    /// Retained pool identity used to return, dispose, or account for the resource.
    pool: Pool<T, E>,
    /// Whether this affine driver reached canonical settlement before being dropped.
    settled: bool,
}
impl<T: Send + Sync + 'static, E: Send + 'static> Drop for ShutdownDriver<T, E> {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if !self.settled {
            self.pool
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .shutdown = Shutdown::Closed(Some(Exit::Die(Defect::from(
                LibraryDefect::PoolShutdownDriverDropped,
            ))));
            self.pool.inner.shutdown_changed.notify();
        }
    }
}

/// Variants of population state used by pool.
///
/// # Type parameters
/// - `E`: Domain-error type.
enum PopulationState<E> {
    /// Provider submission has not committed; an early worker outcome remains provisional.
    Submitting(
        /** Complete retained outcome preserving primary and cleanup failure channels. */
        Option<Exit<(), E>>,
    ),
    /// Work or key admission remains pending; provisional data cannot yet become a committed outcome.
    Pending,
    /// Accepted task completed; its outcome remains until the designated observer takes it.
    Settled(
        /** Complete retained outcome preserving primary and cleanup failure channels. */
        Option<Exit<(), E>>,
    ),
}
/// Typed population used by pool.
///
/// # Type parameters
/// - `E`: Domain-error type.
struct Population<E> {
    /// Mutex-protected lifecycle state shared by publication and observation.
    state: Mutex<PopulationState<E>>,
    /// Raw producer result held until the scheduled-task settlement notice publishes it.
    produced: Mutex<Option<Exit<(), E>>>,
    /// Notification source used after lifecycle or capacity predicates change.
    changed: PoolSignal,
}
impl<E> Population<E> {
    /// Initializes the selected ownership or state adapter from its supplied inputs.
    const fn new(changed: PoolSignal) -> Self {
        Self {
            state: Mutex::new(PopulationState::Submitting(None)),
            produced: Mutex::new(None),
            changed,
        }
    }

    /// Reports whether task settlement has become visible after the submission acceptance handshake.
    fn settled(&self) -> bool {
        matches!(
            *self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
            PopulationState::Settled(_)
        )
    }
    /// Consumes the raw produced worker result on ready, or publishes the task-loss defect and retires any unused produced payload.
    fn complete_prepared(&self, event: PreparedTaskCompletion) {
        let produced = self
            .produced
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        match event {
            PreparedTaskCompletion::Ready => self.publish(produced.unwrap_or_else(|| {
                Exit::Die(Defect::from(LibraryDefect::MissingInterpreterOutcome))
            })),
            PreparedTaskCompletion::Lost(defect) => {
                self.publish(Exit::Die(defect));
                drop(produced);
            }
        }
    }

    /// Installs the admitted payload or terminal result and notifies observers only after its publication predicate changes.
    fn publish(&self, outcome: Exit<(), E>) {
        let ready = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            match &mut *state {
                PopulationState::Submitting(provisional) if provisional.is_none() => {
                    *provisional = Some(outcome);
                    false
                }
                PopulationState::Pending => {
                    *state = PopulationState::Settled(Some(outcome));
                    true
                }
                PopulationState::Submitting(_) | PopulationState::Settled(_) => false,
            }
        };
        if ready {
            self.changed.notify();
        }
    }

    /// Resolves submission acceptance: dispatch rejection wins over provisional completion, which otherwise publishes once after acceptance.
    fn finish_dispatch(&self, rejection: Option<Defect>) {
        let (ready, discarded) = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let PopulationState::Submitting(provisional) = &mut *state else {
                return;
            };
            if let Some(defect) = rejection {
                let discarded = provisional.take();
                *state = PopulationState::Settled(Some(Exit::Die(defect)));
                drop(state);
                (true, discarded)
            } else if let Some(outcome) = provisional.take() {
                *state = PopulationState::Settled(Some(outcome));
                drop(state);
                (true, None)
            } else {
                *state = PopulationState::Pending;
                drop(state);
                (false, None)
            }
        };
        let mut failures = crate::defect::CleanupUnwinds::new();
        if ready {
            failures.capture(|| self.changed.notify());
        }
        failures.capture(move || drop(discarded));
        failures.finish();
    }

    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Option<Exit<(), E>>`.
    /// Returns the value when present, or `None`.
    fn take(&self) -> Option<Exit<(), E>> {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        match &mut *state {
            PopulationState::Submitting(_) | PopulationState::Pending => None,
            PopulationState::Settled(outcome) => Some(outcome.take().unwrap_or(Exit::Success(()))),
        }
    }
    ///
    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    fn observed(&self) -> bool {
        matches!(
            *self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
            PopulationState::Settled(None)
        )
    }
}
