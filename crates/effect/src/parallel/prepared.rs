//! Prepared unit-result cohorts for bounded indexed operations.

use crate::cancellation::{OwnedCancellationWait, PreparedCancellationBank};
use crate::cleanup_failures::CleanupFailures;
use crate::execution::{PreparedTaskCompletion, TaskSpawner};
use crate::internal::runtime::{
    self, Context, Finish, ParallelContextReservation, PreparedNestedReservation, Step,
};
use crate::internal::runtime_storage::{FutureReservation, ReservedOnce, ReservedOnceReservation};
use crate::memory::{
    Bytes, FixedVector, FramePool, FrameVacancy, MemoryError, PreparedMemory, PreparedUnitFuture,
    RegionId, SharedFrameValue, SharedRuntimeFrame, SharedSlot, SlotPool, prepared_notification,
};
use crate::{
    Cancellation, Defect, Effect, EffectConstruction, Exit, Finalization, HasTaskSpawner,
    LibraryDefect, PreparedCleanupAccumulator, PreparedCleanupConfig, PreparedCleanupPool,
    PrimaryOutcome, ScheduledTask,
};
use std::alloc::Layout;
use std::future::Future;
use std::num::NonZeroUsize;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard};
use std::task::{Context as TaskContext, Poll};

/// Typed job factory input retained for the entire prepared worker cohort.
struct BuildInput<R, F: Send + Sync + 'static, E> {
    /// Environment shared by every admitted worker.
    env: Arc<R>,
    /// Job factory retained in caller-provided recipe storage.
    job: SharedFrameValue<F>,
    /// Maps regional admission failures to the operation's expected error.
    on_capacity: fn(MemoryError) -> E,
}

/// Erased owner and invocation callback for the selected job factory.
struct Build<E: Send + 'static> {
    /// Regional frame retaining the factory and shared input state.
    input: SharedRuntimeFrame,
    /// Typed adapter that starts an indexed job through the erased owner.
    start: fn(&SharedRuntimeFrame, usize, &Context, Finish<(), E>) -> Step,
}

impl<E: Send + 'static> Build<E> {
    /// Publish the typed factory input in a preadmitted shared frame.
    fn reserve<R, F>(
        frames: &FramePool<'static>,
        env: Arc<R>,
        job: SharedFrameValue<F>,
        on_capacity: fn(MemoryError) -> E,
    ) -> Result<Self, MemoryError>
    where
        R: Send + Sync + 'static,
        F: Fn(usize) -> Effect<(), E, R> + Send + Sync + 'static,
    {
        /// Recover the typed factory and dispatch an indexed job into its reserved evaluator.
        fn start<E, R, F>(
            input: &SharedRuntimeFrame,
            index: usize,
            context: &Context,
            finish: Finish<(), E>,
        ) -> Step
        where
            E: Send + 'static,
            R: Send + Sync + 'static,
            F: Fn(usize) -> Effect<(), E, R> + Send + Sync + 'static,
        {
            // SAFETY: reserve pairs this shim with the same typed BuildInput<R,F,E>.
            // The shared frame remains alive and initialized throughout the borrow.
            let input = unsafe { input.pointer().cast::<BuildInput<R, F, E>>().as_ref() };
            let context = match context.try_capture() {
                Ok(context) => context,
                Err(error) => {
                    return runtime::finish(finish, Exit::Fail((input.on_capacity)(error)));
                }
            };
            (input.job.value())(index).execute(input.env.clone(), context, finish)
        }
        Ok(Self {
            input: frames.reserve::<BuildInput<R, F, E>>()?.share(BuildInput {
                env,
                job,
                on_capacity,
            }),
            start: start::<E, R, F>,
        })
    }
}

impl<E: Send + 'static> Build<E> {
    /// Retain the same factory backing for another worker.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            input: self.input.try_clone()?,
            start: self.start,
        })
    }
}

/// Submission state used to reconcile provider callbacks with synchronous acceptance.
enum Admission {
    /// Worker has admitted launch backing and has not begun submission.
    Staged,
    /// Submission is in progress and may already have a completion notice.
    Submitting(
        /** Provisional completion received before the scheduler returned. */
        Option<PreparedTaskCompletion>,
    ),
    /// Provider accepted the worker and has not reported completion.
    Accepted,
    /// Completion or rejection has already reduced the active worker count.
    Settled,
}
/// Coordinator-owned cancellation and submission state for one worker index.
struct WorkerControl {
    /// Cancellation token consumed by the coordinator when stopping the cohort.
    cancellation: Option<Cancellation>,
    /// Submission protocol state for this worker.
    admission: Admission,
}
/// Recorded job failure or infrastructure loss retained for final aggregation.
struct Failure<E> {
    /// Complete typed outcome to retain for primary or cleanup publication.
    outcome: Exit<(), E>,
    /// Whether the failure represents infrastructure loss rather than job execution.
    infrastructure: bool,
}

/// Mutable cohort state guarded by one lock throughout admission and settlement.
struct State<E: Send + 'static> {
    /// Stops further job claims and worker submissions.
    stopped: bool,
    /// Index assigned to the next claimed job.
    next: usize,
    /// Number of submissions or accepted workers awaiting settlement.
    active: usize,
    /// Per-worker cancellation owners and admission states.
    workers: FixedVector<'static, WorkerControl>,
    /// Preheld evaluator reservations consumed as workers claim jobs.
    jobs: FixedVector<'static, PreparedNestedReservation<(), E>>,
    /// Recorded outcomes retained for primary and cleanup aggregation.
    failures: FixedVector<'static, Failure<E>>,
}

/// Shared worker and coordinator state backed by a regional slot.
struct Cohort<E: Send + 'static> {
    /// Lock protecting job claims and submission settlement.
    state: Mutex<State<E>>,
    /// Prepared signal raised after worker settlement is published.
    changed: prepared_notification::Event,
}
/// Shared checkout keeping a cohort slot live through scheduler retirement.
type CohortSlot<E> = SharedSlot<'static, Cohort<E>>;
/// Shared cohort owner paired with final-release cleanup.
type RetiringCohortSlot<E> = std::mem::DropGuard<CohortSlot<E>, fn(CohortSlot<E>)>;

/// Clear initialized cohort state before the final owner returns its backing.
fn retire_cohort<E: Send + 'static>(slot: CohortSlot<E>) {
    if let Some(mut slot) = slot.into_last() {
        let mut failures = crate::defect::CleanupUnwinds::new();
        {
            let state = slot
                .state
                .get_mut()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            failures.capture(|| state.workers.clear());
            failures.capture(|| state.jobs.clear());
            failures.capture(|| state.failures.clear());
        }
        // The exclusive lease stays live through every list's retirement; only
        // then return the empty physical slot before propagating the first panic.
        failures.capture(move || drop(slot));
        failures.finish();
    }
}
/// Cohort owner that clears prepared state at final retirement.
struct CohortLoan<E: Send + 'static>(
    /** Shared slot and its last-owner retirement guard. */ RetiringCohortSlot<E>,
);
impl<E: Send + 'static> CohortLoan<E> {
    /// Install last-owner retirement for a shared cohort backing.
    fn new(slot: CohortSlot<E>) -> Self {
        Self(std::mem::DropGuard::new(slot, retire_cohort::<E>))
    }
    /// Retain the same cohort for a worker or scheduler notice.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        self.0.try_clone().map(Self::new)
    }
}

impl<E: Send + 'static> CohortLoan<E> {
    /// Borrow the cohort state and notification through the retained slot.
    fn slot(&self) -> &Cohort<E> {
        &self.0
    }

    /// Take the cohort gate to observe or update coordinator state.
    fn state(&self) -> MutexGuard<'_, State<E>> {
        self.slot()
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Claim the next index and preadmitted evaluator unless the cohort has stopped.
    fn next_job(&self) -> Option<(usize, PreparedNestedReservation<(), E>)> {
        let mut state = self.state();
        if state.stopped {
            return None;
        }
        let reservation = state.jobs.pop()?;
        let index = state.next;
        state.next += 1;
        drop(state);
        Some((index, reservation))
    }

    /// Stop submissions and consume original cancellation tokens while outside the state gate.
    fn cancel(&self) {
        let workers = {
            let mut state = self.state();
            state.stopped = true;
            state.workers.len()
        };
        let mut failures = crate::defect::CleanupUnwinds::new();
        for index in 0..workers {
            // Cancellation consumes the coordinator's original token after
            // stopping submissions; no fresh retain can refuse during teardown.
            let cancellation = self
                .state()
                .workers
                .as_mut_slice()
                .get_mut(index)
                .and_then(|worker| worker.cancellation.take());
            if let Some(cancellation) = cancellation {
                failures.capture(|| {
                    let _ = cancellation.request();
                });
                failures.capture(move || drop(cancellation));
            }
        }
        failures.finish();
    }

    /// Record the failed job and request cancellation when this is the first stop.
    fn job_failed(&self, failure: Exit<(), E>) {
        let cancel = {
            let mut state = self.state();
            let cancel = !state.stopped;
            state.stopped = true;
            // A worker records at most one job failure and one provider loss.
            state.failures.push_reserved(Failure {
                outcome: failure,
                infrastructure: false,
            });
            cancel
        };
        if cancel {
            self.cancel();
        }
    }

    /// Retain the staged worker's cancellation token before submission.
    fn staged_cancellation(&self, index: usize) -> Result<Option<Cancellation>, MemoryError> {
        let state = self.state();
        if state.stopped {
            return Ok(None);
        }
        state
            .workers
            .as_slice()
            .get(index)
            .and_then(|worker| worker.cancellation.as_ref())
            .map(Cancellation::try_clone)
            .transpose()
    }

    /// Mark a staged worker in flight and increase the active count under the gate.
    fn begin_submission(&self, index: usize) -> bool {
        let mut state = self.state();
        if state.stopped {
            return false;
        }
        let Some(worker) = state.workers.as_mut_slice().get_mut(index) else {
            return false;
        };
        worker.admission = Admission::Submitting(None);
        state.active += 1;
        true
    }

    /// Buffer early completion or settle an accepted worker exactly once.
    fn complete(&self, index: usize, completion: PreparedTaskCompletion) {
        let (publish, retired) = {
            let mut state = self.state();
            let Some(worker) = state.workers.as_mut_slice().get_mut(index) else {
                return;
            };
            let settled = match &mut worker.admission {
                Admission::Submitting(provisional) => (None, provisional.replace(completion)),
                Admission::Accepted => {
                    worker.admission = Admission::Settled;
                    (Some(Self::settle_locked(&mut state, completion)), None)
                }
                Admission::Staged | Admission::Settled => (None, None),
            };
            drop(state);
            settled
        };
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| drop(retired));
        if let Some(cancel) = publish {
            failures.capture(|| self.notify_settled(cancel));
        }
        failures.finish();
    }

    /// Reconcile synchronous submission with a provisional completion before notifying the coordinator.
    fn finish_submission(&self, index: usize, rejection: Option<Defect>) {
        let (publish, retired) = {
            let mut state = self.state();
            let Some(worker) = state.workers.as_mut_slice().get_mut(index) else {
                return;
            };
            let Admission::Submitting(provisional) = &mut worker.admission else {
                return;
            };
            let mut retired = provisional.take();
            let completion = rejection
                .map(PreparedTaskCompletion::Lost)
                .or_else(|| retired.take());
            let publish = if let Some(completion) = completion {
                worker.admission = Admission::Settled;
                Some(Self::settle_locked(&mut state, completion))
            } else {
                worker.admission = Admission::Accepted;
                None
            };
            drop(state);
            (publish, retired)
        };
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| drop(retired));
        if let Some(cancel) = publish {
            failures.capture(|| self.notify_settled(cancel));
        }
        failures.finish();
    }

    /// Reduce the active count and record provider loss under the cohort gate.
    fn settle_locked(state: &mut State<E>, result: PreparedTaskCompletion) -> bool {
        state.active -= 1;
        if let PreparedTaskCompletion::Lost(defect) = result {
            let cancel = !state.stopped;
            state.stopped = true;
            state.failures.push_reserved(Failure {
                outcome: Exit::Die(defect),
                infrastructure: true,
            });
            cancel
        } else {
            false
        }
    }

    /// Request cancellation if needed, then notify the waiting coordinator.
    fn notify_settled(&self, cancel: bool) {
        let mut failures = crate::defect::CleanupUnwinds::new();
        if cancel {
            failures.capture(|| self.cancel());
        }
        failures.capture(|| self.slot().changed.notify_all());
        failures.finish();
    }
}

/// Prepared scheduler callback retaining the cohort through a worker's completion notice.
struct Notice<E: Send + 'static> {
    /// Cohort owner held until the provider reports completion or loss.
    cohort: CohortLoan<E>,
    /// Index whose submission state this notice updates.
    index: usize,
}

impl<E: Send + 'static> Notice<E> {
    /// Publish the provider's terminal notice for this worker.
    fn complete(self, completion: PreparedTaskCompletion) {
        self.cohort.complete(self.index, completion);
    }
}

/// Owned runnable state for one prepared cohort worker.
struct Worker<E: Send + 'static> {
    /// Retained cohort from which jobs and cancellation state are selected.
    cohort: CohortLoan<E>,
    /// Child runtime context used to evaluate the claimed jobs.
    context: Context,
    /// Shared factory owner for starting each indexed job.
    build: Build<E>,
}

impl<E: Send + 'static> Worker<E> {
    /// Claim and execute admitted jobs until exhaustion or a failure stops the cohort.
    async fn run(self) {
        while let Some((index, reservation)) = self.cohort.next_job() {
            if self.context.cancelled() {
                return;
            }
            let result = runtime::evaluate_context_reserved(&self.context, reservation, |finish| {
                (self.build.start)(&self.build.input, index, &self.context, finish)
            });
            let result = std::panic::AssertUnwindSafe(result);
            let outcome = futures_util::FutureExt::catch_unwind(result)
                .await
                .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
            if !matches!(outcome, Exit::Success(())) {
                self.cohort.job_failed(outcome);
                return;
            }
        }
    }

    /// Determine the physical layout of a concrete worker future.
    fn layout() -> Layout {
        /// Infer the future's layout from its factory without invoking it.
        fn layout<I, F: Future<Output = ()>>(_: fn(I) -> F) -> Layout {
            Layout::new::<F>()
        }
        layout(Self::run)
    }
}

/// Preheld physical controls for launching one worker.
struct Launch<E: Send + 'static> {
    /// Vacant runtime frame sized for the worker future.
    body: FrameVacancy<'static>,
    /// Preadmitted callback receiving scheduler completion.
    notice: ReservedOnceReservation<Notice<E>, PreparedTaskCompletion, ()>,
    /// Reserved parallel context origin transferred to the child.
    origin: ParallelContextReservation,
}

/// Fixed regional table of preadmitted worker launches.
type Launches<E> = FixedVector<'static, Launch<E>>;

/// Independent prepared headroom for bounded concurrent unit operations.
///
/// Successes are unit values. Indexed callers retain their own outputs in
/// declaration order. This coordinator owns and joins every accepted worker.
pub struct PreparedUnitCohorts<E: Send + 'static> {
    /// Reusable backing for shared cohort state.
    states: SlotPool<'static, Cohort<E>>,
    /// Exclusive launch tables checked out by coordinators.
    launches: SlotPool<'static, Launches<E>>,
    /// Prepared frames supporting job evaluators, workers, and notices.
    frames: FramePool<'static>,
    /// Detached cancellation slots for staged workers.
    cancellation: PreparedCancellationBank,
    /// Preadmitted cleanup aggregation backing selected for cohort retirement.
    cleanup: PreparedCleanupConfig<E>,
    /// Maximum indexed jobs admitted per invocation.
    items: NonZeroUsize,
    /// Maximum concurrent worker launches admitted per invocation.
    workers: NonZeroUsize,
}

/// Size an outer table and its fixed per-cohort storage.
fn table_bytes<T>(count: usize, width: usize) -> Result<Bytes, MemoryError> {
    let bytes = Layout::array::<T>(width)
        .map_err(|_| MemoryError::InvalidLayout)?
        .size();
    Bytes::new(bytes).checked_mul(count)
}

/// Cancel a cohort when its waiting coordinator future drops before settlement.
#[allow(clippy::needless_pass_by_value)]
fn cancel_cohort<E: Send + 'static>(cohort: CohortLoan<E>) {
    cohort.cancel();
}

/// Drop guard cancelling a cohort loan if its waiting coordinator drops early.
type CohortGuard<E> = std::mem::DropGuard<CohortLoan<E>, fn(CohortLoan<E>)>;

/// Named coordinator settlement future stored directly inside `PreparedUnitCohorts::frames`.
struct CohortWait<E: Send + 'static> {
    /// Guarded cohort handle that cancels staged workers if dropped early.
    coordinator: Option<CohortGuard<E>>,
    /// Prepared notification listener waking the coordinator after worker settlement.
    listener: Option<prepared_notification::Registration>,
    /// Pre-admitted cancellation observer for the caller context.
    cancelled: OwnedCancellationWait,
    /// Pre-admitted cleanup aggregation backing released at settlement.
    cleanup: Option<CleanupFailures<E>>,
    /// Whether external cancellation has already triggered cohort cancellation.
    interrupted: bool,
    /// Caller cancellation token inspected once all workers settle cleanly.
    context_cancellation: Cancellation,
}

// `CohortWait` stores only owned handles and never structurally pins any field.
impl<E: Send + 'static> Unpin for CohortWait<E> {}

impl<E: Send + 'static> Future for CohortWait<E> {
    type Output = Exit<(), E>;

    fn poll(self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        let (Some(coordinator), Some(listener)) =
            (this.coordinator.as_ref(), this.listener.as_ref())
        else {
            return Poll::Ready(Exit::Die(LibraryDefect::PreparedConstructionUnbound.into()));
        };
        loop {
            listener.reset();
            {
                let mut state = coordinator.state();
                if state.active == 0 {
                    state.failures.as_mut_slice().reverse();
                    drop(state);
                    break;
                }
                drop(state);
            }
            if !this.interrupted && this.cancelled.poll_wait(cx).is_ready() {
                this.interrupted = true;
                coordinator.cancel();
                continue;
            }
            match listener.poll(cx) {
                Poll::Ready(()) => {}
                Poll::Pending => return Poll::Pending,
            }
        }
        let (Some(coordinator), Some(cleanup)) = (this.coordinator.take(), this.cleanup.take())
        else {
            return Poll::Ready(Exit::Die(LibraryDefect::PreparedConstructionUnbound.into()));
        };
        let pop_failure = || coordinator.state().failures.pop();
        let primary = pop_failure().map_or_else(
            || {
                if this.interrupted || this.context_cancellation.is_requested() {
                    Exit::Interrupted
                } else {
                    Exit::Success(())
                }
            },
            |failure| failure.outcome,
        );
        let mut cleanup = PreparedCleanupAccumulator::from_reserved(primary, cleanup);
        append_cohort_failures(&coordinator, &mut cleanup);
        drop(this.listener.take());
        let _ = std::mem::DropGuard::dismiss(coordinator);
        Poll::Ready(cleanup.finish())
    }
}

/// Frames per indexed item in `PreparedNestedReservation<(), E>` (value + finish).
const NESTED_EVALUATION_FRAMES_PER_ITEM: usize = 2;
/// Frames per active worker (`Worker` future + `Notice` completion + `ParallelContextReservation`).
const WORKER_FRAMES_PER_WORKER: usize = 3;
/// Shared `BuildInput` factory frame retained per concurrent cohort call.
const BUILD_INPUT_FRAMES_PER_CALL: usize = 1;
/// Frames per cohort call for `FutureReservation<CohortWait<E>, (), E>` (pending + completion).
const COORDINATOR_WAIT_FRAMES_PER_CALL: usize = 2;
/// Maximum failure records per worker (one job outcome + one submission/infrastructure failure).
const FAILURE_RECORDS_PER_WORKER: usize = 2;

impl<E: Send + 'static> PreparedUnitCohorts<E> {
    /// Retain another handle to this prepared cohort pool without allocating.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if any underlying regional pool cannot retain another handle.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            states: self.states.try_clone()?,
            launches: self.launches.try_clone()?,
            frames: self.frames.try_clone()?,
            cancellation: self.cancellation.try_clone()?,
            cleanup: self.cleanup.try_clone()?,
            items: self.items,
            workers: self.workers,
        })
    }

    /// Calculate frame demand for workers, job evaluators, contexts, coordinator wait, and shared factory input.
    fn frame_demand(
        calls: usize,
        items: usize,
        workers: usize,
    ) -> Result<(usize, Layout), MemoryError> {
        let (value, finish) = PreparedNestedReservation::<(), E>::layouts();
        let (wait_pending, wait_completion) = FutureReservation::<CohortWait<E>, (), E>::layouts();
        let layouts = [
            value,
            finish,
            wait_pending,
            wait_completion,
            Worker::<E>::layout(),
            ReservedOnce::<PreparedTaskCompletion, ()>::layout::<Notice<E>>(),
            ParallelContextReservation::layout(),
            Layout::new::<BuildInput<(), (), E>>(),
        ];
        let size = layouts.iter().map(Layout::size).max().unwrap_or_default();
        let align = layouts.iter().map(Layout::align).max().unwrap_or(1);
        let count = items
            .checked_mul(NESTED_EVALUATION_FRAMES_PER_ITEM)
            .and_then(|items| {
                workers
                    .checked_mul(WORKER_FRAMES_PER_WORKER)
                    .and_then(|workers| workers.checked_add(items))
            })
            .and_then(|each| each.checked_add(BUILD_INPUT_FRAMES_PER_CALL))
            .and_then(|each| each.checked_add(COORDINATOR_WAIT_FRAMES_PER_CALL))
            .and_then(|each| each.checked_mul(calls))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        Ok((
            count,
            Layout::from_size_align(size, align).map_err(|_| MemoryError::InvalidLayout)?,
        ))
    }

    /// Checked region layout for complete active cohorts and workers.
    ///
    /// # Errors
    /// Returns a memory error if cohort, worker, cancellation, cleanup or frame layouts/counts or combined storage demand overflow.
    pub fn storage_bytes(
        calls: NonZeroUsize,
        items: NonZeroUsize,
        workers: NonZeroUsize,
    ) -> Result<Bytes, MemoryError> {
        let (frames, layout) = Self::frame_demand(calls.get(), items.get(), workers.get())?;
        let nodes = calls
            .get()
            .checked_mul(workers.get())
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let failures = workers
            .get()
            .checked_mul(FAILURE_RECORDS_PER_WORKER)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        SlotPool::<Cohort<E>>::storage_bytes(calls.get())?
            .checked_add(SlotPool::<Launches<E>>::storage_bytes(calls.get())?)?
            .checked_add(table_bytes::<Launch<E>>(calls.get(), workers.get())?)?
            .checked_add(table_bytes::<WorkerControl>(calls.get(), workers.get())?)?
            .checked_add(table_bytes::<PreparedNestedReservation<(), E>>(
                calls.get(),
                items.get(),
            )?)?
            .checked_add(table_bytes::<Failure<E>>(calls.get(), failures)?)?
            .checked_add(prepared_notification::Event::storage_bytes(1)?.checked_mul(calls.get())?)?
            .checked_add(FramePool::storage_bytes(frames, layout)?)?
            .checked_add(PreparedCancellationBank::detached_storage_bytes(nodes, 1)?)?
            .checked_add(PreparedCleanupPool::<E>::storage_bytes(
                calls.get(),
                failures,
            )?)?
            .checked_add(FramePool::storage_bytes(
                calls.get(),
                PreparedCleanupPool::<E>::frame_layout(),
            )?)
    }

    /// Prepare cohorts, worker tasks, terminal notifications and ordered cleanup.
    ///
    /// # Errors
    /// Returns a memory error if layout computation or provisioning the selected cohort, worker, cancellation, cleanup and frame storage fails.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        calls: NonZeroUsize,
        items: NonZeroUsize,
        workers: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(calls, items, workers)?;
        let (frames, layout) = Self::frame_demand(calls.get(), items.get(), workers.get())?;
        let nodes = calls
            .get()
            .checked_mul(workers.get())
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let failures = workers
            .get()
            .checked_mul(FAILURE_RECORDS_PER_WORKER)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        Ok(Self {
            states: memory.slots(region, calls.get(), |_| {
                Ok(Cohort {
                    state: Mutex::new(State {
                        stopped: false,
                        next: 0,
                        active: 0,
                        workers: FixedVector::prepare(memory.allocator(region)?, workers.get())?,
                        jobs: FixedVector::prepare(memory.allocator(region)?, items.get())?,
                        failures: FixedVector::prepare(memory.allocator(region)?, failures)?,
                    }),
                    changed: prepared_notification::Event::prepare(memory, region, 1)?,
                })
            })?,
            launches: memory.slots(region, calls.get(), |_| {
                FixedVector::prepare(memory.allocator(region)?, workers.get())
            })?,
            frames: memory.frames(region, frames, layout)?,
            cancellation: PreparedCancellationBank::prepare_detached(memory, region, nodes, 1)?,
            cleanup: PreparedCleanupConfig::new(
                PreparedCleanupPool::prepare(memory, region, calls.get(), failures)?,
                memory.frames(
                    region,
                    calls.get(),
                    PreparedCleanupPool::<E>::frame_layout(),
                )?,
            ),
            items,
            workers,
        })
    }

    /// Run lazily constructed unit operations using caller-prepared recipe storage and a worker bound.
    /// All physical owners are admitted in regional storage before the first worker or callback starts.
    pub fn run<R, F>(
        &self,
        storage: &EffectConstruction<R, E>,
        count: usize,
        parallelism: NonZeroUsize,
        job: F,
    ) -> Effect<(), E, R>
    where
        R: HasTaskSpawner + Send + Sync + 'static,
        F: Fn(usize) -> Effect<(), E, R> + Send + Sync + 'static,
    {
        let pool = match self.try_clone() {
            Ok(pool) => pool,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let job = match storage.capture(job) {
            Ok(job) => job,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let on_capacity = storage.on_capacity_fn();
        Effect::new_in(storage, move |env, context, finish| {
            let job = match job.try_clone() {
                Ok(job) => job,
                Err(error) => return runtime::finish(finish, Exit::Fail(on_capacity(error))),
            };
            pool.execute_cohort(count, parallelism, &env, &context, finish, on_capacity, job)
        })
    }

    /// Admit the complete cohort synchronously, dispatch workers, and suspend on a regional `CohortWait` future.
    #[allow(clippy::too_many_arguments)]
    fn execute_cohort<R, F>(
        &self,
        count: usize,
        parallelism: NonZeroUsize,
        env: &Arc<R>,
        context: &Context,
        finish: Finish<(), E>,
        on_capacity: fn(MemoryError) -> E,
        job: SharedFrameValue<F>,
    ) -> Step
    where
        R: HasTaskSpawner + Send + Sync + 'static,
        F: Fn(usize) -> Effect<(), E, R> + Send + Sync + 'static,
    {
        if count == 0 {
            return runtime::finish(finish, Exit::Success(()));
        }
        let workers = count.min(parallelism.get());
        if count > self.items.get() || workers > self.workers.get() {
            return runtime::finish(finish, Exit::Fail(on_capacity(MemoryError::NoSlot)));
        }
        let admitted = (|| {
            let wait = FutureReservation::<CohortWait<E>, (), E>::reserve(&self.frames)?;
            let cohort = CohortLoan::new(self.states.checkout()?.share());
            let listener = cohort.slot().changed.listen()?;
            let launches = self.launches.checkout()?;
            let mut launches = std::mem::DropGuard::new(launches, |mut launches| launches.clear());
            let cleanup = self.cleanup.reserve_failures()?;
            let cancelled = context.cancellation.reserve_prepared_wait_owned()?;
            let context_cancellation = context.cancellation.try_clone()?;
            {
                let mut state = cohort.state();
                state.stopped = false;
                state.next = 0;
                state.active = 0;
                for _ in 0..count {
                    state
                        .jobs
                        .push_reserved(PreparedNestedReservation::reserve(&self.frames)?);
                }
                for _ in 0..workers {
                    let cancellation = self.cancellation.reserve_detached()?;
                    launches.push_reserved(Launch {
                        body: self.frames.reserve_layout(Worker::<E>::layout())?,
                        notice: ReservedOnce::reserve(&self.frames)?,
                        origin: ParallelContextReservation::reserve(&self.frames)?,
                    });
                    state.workers.push_reserved(WorkerControl {
                        cancellation: Some(cancellation),
                        admission: Admission::Staged,
                    });
                }
            }
            let build = Build::reserve(&self.frames, env.clone(), job, on_capacity)?;
            Ok((
                wait,
                cohort,
                listener,
                launches,
                cleanup,
                cancelled,
                context_cancellation,
                build,
            ))
        })();
        let (wait, cohort, listener, mut launches, cleanup, cancelled, context_cancellation, build) =
            match admitted {
                Ok(admitted) => admitted,
                Err(error) => return runtime::finish(finish, Exit::Fail(on_capacity(error))),
            };
        // A dropped coordinator future requests cancellation while the workers'
        // own handles retain the physical cohort until scheduler settlement.
        let coordinator = std::mem::DropGuard::new(cohort, cancel_cohort::<E> as fn(CohortLoan<E>));
        submit_workers(
            &mut launches,
            &coordinator,
            &build,
            env,
            context,
            on_capacity,
        );
        drop(launches);
        let interrupted = context.cancelled();
        if interrupted {
            coordinator.cancel();
        }
        wait.start(
            move || CohortWait {
                coordinator: Some(coordinator),
                listener: Some(listener),
                cancelled,
                cleanup: Some(cleanup),
                interrupted,
                context_cancellation,
            },
            finish,
        )
    }
}

/// Transfer preheld launch controls to the scheduler and reconcile submission results.
fn submit_workers<E: Send + 'static, R: HasTaskSpawner + Send + Sync + 'static>(
    launches: &mut FixedVector<'static, Launch<E>>,
    coordinator: &CohortLoan<E>,
    build: &Build<E>,
    env: &Arc<R>,
    context: &Context,
    on_capacity: fn(MemoryError) -> E,
) {
    for (index, launch) in launches.drain().enumerate() {
        if context.cancelled() {
            coordinator.cancel();
            break;
        }
        // Both native settlement and worker execution retain the physical
        // cohort before submission accounting or provider acceptance.
        let retained = (|| {
            Ok::<_, MemoryError>((
                coordinator.try_clone()?,
                coordinator.try_clone()?,
                build.try_clone()?,
            ))
        })();
        let (worker_cohort, notice_cohort, worker_build) = match retained {
            Ok(retained) => retained,
            Err(error) => {
                coordinator.job_failed(Exit::Fail(on_capacity(error)));
                break;
            }
        };
        let cancellation = match coordinator.staged_cancellation(index) {
            Ok(Some(cancellation)) => cancellation,
            Ok(None) => break,
            Err(error) => {
                coordinator.job_failed(Exit::Fail(on_capacity(error)));
                break;
            }
        };
        let worker_context = match context.parallel_prepared(cancellation, launch.origin) {
            Ok(context) => context,
            Err(error) => {
                coordinator.job_failed(Exit::Fail(on_capacity(error)));
                break;
            }
        };
        if !coordinator.begin_submission(index) {
            break;
        }
        let work = Worker {
            cohort: worker_cohort,
            context: worker_context,
            build: worker_build,
        }
        .run();
        let rejection = if let Ok(body) = launch.body.typed(&work) {
            let notice = Notice {
                cohort: notice_cohort,
                index,
            };
            let task = ScheduledTask::prepared(
                PreparedUnitFuture::initialize(body, work),
                launch.notice.initialize(notice, Notice::complete),
            );
            catch_unwind(AssertUnwindSafe(|| env.task_spawner().spawn(task)))
                .map_or_else(|panic| Some(Defect::from_panic(panic)), Result::err)
        } else {
            drop(work);
            Some(Defect::from(LibraryDefect::PreparedConstructionUnbound))
        };
        coordinator.finish_submission(index, rejection);
    }
}

/// Append infrastructure losses and cleanup suffixes to the retained primary outcome.
fn append_cohort_failures<E: Send + 'static>(
    coordinator: &CohortLoan<E>,
    cleanup: &mut PreparedCleanupAccumulator<(), E>,
) {
    loop {
        let failure = coordinator.state().failures.pop();
        let Some(failure) = failure else {
            break;
        };
        if failure.infrastructure {
            cleanup.append_cleanup(failure.outcome);
        } else if let Exit::FinalizationFailed(details) = failure.outcome {
            cleanup.append_cleanup(Exit::FinalizationFailed(Finalization {
                primary: PrimaryOutcome::Succeeded,
                first: details.first,
                rest: details.rest,
            }));
            drop(details.primary);
        }
    }
}
