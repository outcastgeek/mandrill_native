//! Race selects at the child's business continuation, then drains BOTH real
//! provider settlements. A driver lost before that continuation also selects.
//! It reuses the same Fork, Join, Scope Closing and `poll_drive` machinery.
use super::super::resource::Closing;
use super::super::scope_binding::{Construction, ScopeConstruction};
use super::{
    AssertUnwindSafe, Budget, Bytes, Cancel, Consume, Context, Continuation, Defect, Demand,
    Description, DriveContext, Environment, Exit, Finish, Fork, ForkAdmission, FramePool,
    FrameReservation, Future, HasPreparedProvider, Join, JoinAdmission, Layout, MemoryError, Mutex,
    Once, Pending, PhantomData, Pin, Poll, PollContext, PreparedCancellationWait, PreparedFiber,
    PreparedMemory, PreparedRunContext, PreparedScope, Publication, RegionId, ResultStore,
    ScopePermit, Slot, Spec, Step, Store, Task, TaskProvider, Transition, Waker, catch_unwind,
    poll_drive,
};
use crate::{PreparedScopeLimits, PreparedScopePool};

/// Identity of the branch associated with a result or wake.
#[derive(Clone, Copy)]
enum Side {
    /// Operation or result corresponding to the left branch.
    Left,
    /// Operation or result corresponding to the right branch.
    Right,
}
/// Concrete storage or execution authority selected for this operation.
struct Selected {
    /// Branch selected to publish the race result.
    winner: Option<Side>,
    /// Observer state retained until readiness or abandonment.
    waiter: Option<Waker>,
}
/// Retains the chosen context and backing across dispatch.
struct Selection {
    /// Owned value or retained view used by this state.
    value: Environment<Mutex<Selected>>,
}
/// Retained marker identifying the current traversal or transition.
pub(super) struct Mark {
    /// Selected execution authority retained across this phase.
    selection: Selection,
    /// Branch identity carried with the observed result.
    side: Side,
}
impl Mark {
    /// Publish the completed operation and notify its consumer.
    pub(super) fn complete(self) {
        self.selection.choose(self.side);
    }
}
impl Selection {
    /// Prepare the backing needed by this operation before it starts.
    fn prepare<V: Send + 'static, E: Send + 'static>(
        frames: &FramePool<'static>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<Self, MemoryError> {
        let (publisher, value) = Environment::reserve(frames, context)?;
        publisher.install(Mutex::new(Selected {
            winner: None,
            waiter: None,
        }));
        Ok(Self { value })
    }
    /// Record the observed state of the selected branch.
    fn mark(&self, side: Side) -> Result<Mark, MemoryError> {
        Ok(Mark {
            selection: Self {
                value: self.value.try_clone()?,
            },
            side,
        })
    }
    /// Select a race winner from the recorded branch state.
    fn choose(&self, side: Side) {
        let wake = self.value.with(|value| {
            let mut selected = value
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if selected.winner.is_none() {
                selected.winner = Some(side);
                selected.waiter.take()
            } else {
                None
            }
        });
        if let Ok(Some(wake)) = wake {
            wake.wake();
        }
    }
    /// Poll the active state, retaining unfinished work for the next wake.
    fn poll(&self, cx: &Context<'_>) -> Result<Option<Side>, Defect> {
        let waiter = cx.waker().clone();
        let (winner, old) = self.value.with(|value| {
            let mut selected = value
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            match selected.winner {
                Some(side) => (Some(side), Some(waiter)),
                None => (None, selected.waiter.replace(waiter)),
            }
        })?;
        drop(old);
        Ok(winner)
    }
}
/// Description racing two prepared children and settling the losing child's cleanup.
pub struct Race<L, R, KL = TaskProvider, KR = TaskProvider> {
    /// Left-hand input, description, or admitted branch.
    left: L,
    /// Right-hand input, description, or admitted branch.
    right: R,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> (KL, KR)>,
}
/// Construct a race description using the selected child programs.
#[must_use]
pub fn race<L, R>(left: L, right: R) -> Race<L, R>
where
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    L::Env: HasPreparedProvider<L::Value, L::Error, TaskProvider>,
{
    Race {
        left,
        right,
        marker: PhantomData,
    }
}
/// Construct a race description with an explicitly selected prepared provider.
#[must_use]
pub fn race_on<L, R, KL, KR>(left: L, right: R) -> Race<L, R, KL, KR>
where
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    Race {
        left,
        right,
        marker: PhantomData,
    }
}
/// Reusable provisioned backing for race execution.
pub struct Storage<LS, RS, E: Send + 'static> {
    /// Left-hand input, description, or admitted branch.
    left: LS,
    /// Right-hand input, description, or admitted branch.
    right: RS,
    /// Provisioned backing for scopes opened by this operation.
    scopes: PreparedScopePool<E>,
}
/// Admitted controls kept through registration and readiness.
struct WaitControls<
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    V: Send + 'static,
> where
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    /// Join state for the left branch.
    left_join: JoinAdmission<L::Value, L::Error, Budget<L, KL>, V>,
    /// Join state for the right branch.
    right_join: JoinAdmission<R::Value, R::Error, Budget<R, KR>, V>,
    /// Backing for the left branch outcome.
    left_store: Store<L::Value, L::Error>,
    /// Backing for the right branch outcome.
    right_store: Store<L::Value, L::Error>,
    /// Outcome recorded for the left branch.
    left_result: Slot<Exit<L::Value, L::Error>>,
    /// Outcome recorded for the right branch.
    right_result: Slot<Exit<L::Value, L::Error>>,
    /// Cancellation authority for the left branch.
    left_cancel: Cancel<L::Error>,
    /// Cancellation authority for the right branch.
    right_cancel: Cancel<L::Error>,
    /// Task owner for the left branch.
    left_task: Task<L::Value, L::Error, Budget<L, KL>>,
    /// Task owner for the right branch.
    right_task: Task<L::Value, L::Error, Budget<R, KR>>,
    /// Execution context retained for the left branch.
    left_context: PreparedRunContext<V, L::Error>,
    /// Execution context retained for the right branch.
    right_context: PreparedRunContext<V, L::Error>,
    /// Poll state for the left branch.
    left_poll: PollContext,
    /// Poll state for the right branch.
    right_poll: PollContext,
    /// Selected execution authority retained across this phase.
    selection: Selection,
    /// Cancellation source or link selected for this operation.
    cancellation: PreparedCancellationWait<V, L::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, L::Error>,
    /// Admitted buffer for retaining cleanup failures.
    cleanup_buffer: crate::CleanupFailures<L::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Concrete per-invocation reservations for race execution.
pub struct Admission<
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    V: Send + 'static,
> where
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, Start<L, R, KL, KR, V>>,
    /// Left-hand input, description, or admitted branch.
    left: ForkAdmission<L, KL, V>,
    /// Right-hand input, description, or admitted branch.
    right: ForkAdmission<R, KR, V>,
    /// Scope permission reserved for the left branch.
    left_permit: ScopePermit<L::Error>,
    /// Scope permission reserved for the right branch.
    right_permit: ScopePermit<L::Error>,
    /// Whether dispatch has started the left branch.
    started_left: FrameReservation<'static, StartedLeft<L, R, KL, KR, V>>,
    /// Whether dispatch has started the right branch.
    started_right: FrameReservation<'static, StartedRight<L, R, KL, KR, V>>,
    /// Future retained until the active step can make progress.
    pending: FrameReservation<'static, Wait<L, R, KL, KR, V>>,
    /// Admitted controls carried into the next execution phase.
    controls: WaitControls<L, R, KL, KR, V>,
    /// State and controls for driving scope closure.
    closing: Closing<Race<L, R, KL, KR>, V>,
}
/// Reservations needed to start the prepared invocation.
struct StartAdmission<
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    V: Send + 'static,
> where
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    /// Left-hand input, description, or admitted branch.
    left: ForkAdmission<L, KL, V>,
    /// Right-hand input, description, or admitted branch.
    right: ForkAdmission<R, KR, V>,
    /// Scope permission reserved for the left branch.
    left_permit: ScopePermit<L::Error>,
    /// Scope permission reserved for the right branch.
    right_permit: ScopePermit<L::Error>,
    /// Whether dispatch has started the left branch.
    started_left: FrameReservation<'static, StartedLeft<L, R, KL, KR, V>>,
    /// Whether dispatch has started the right branch.
    started_right: FrameReservation<'static, StartedRight<L, R, KL, KR, V>>,
    /// Future retained until the active step can make progress.
    pending: FrameReservation<'static, Wait<L, R, KL, KR, V>>,
    /// Admitted controls carried into the next execution phase.
    controls: WaitControls<L, R, KL, KR, V>,
    /// State and controls for driving scope closure.
    closing: Closing<Race<L, R, KL, KR>, V>,
}
/// Backing retained until the operation begins execution.
struct Start<
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    V: Send + 'static,
> where
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    /// Concrete executable description selected for this phase.
    description: Race<L, R, KL, KR>,
    /// Concrete reservations retained until execution or abandonment.
    admission: StartAdmission<L, R, KL, KR, V>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<L::Value, L::Error>,
}
/// Retains state after dispatch starts the left branch.
struct StartedLeft<
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    V: Send + 'static,
> where
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    /// Right-hand input, description, or admitted branch.
    right: R,
    /// Reservations retained for the right branch.
    right_admission: ForkAdmission<R, KR, V>,
    /// Scope permission reserved for the right branch.
    right_permit: ScopePermit<L::Error>,
    /// Whether dispatch has started the right branch.
    started_right: FrameReservation<'static, StartedRight<L, R, KL, KR, V>>,
    /// Future retained until the active step can make progress.
    pending: FrameReservation<'static, Wait<L, R, KL, KR, V>>,
    /// Admitted controls carried into the next execution phase.
    controls: WaitControls<L, R, KL, KR, V>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<L::Value, L::Error>,
}
/// Retains state after dispatch starts the right branch.
struct StartedRight<
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    V: Send + 'static,
> where
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    /// Left-hand input, description, or admitted branch.
    left: PreparedFiber<L::Value, L::Error, Budget<L, KL>>,
    /// Future retained until the active step can make progress.
    pending: FrameReservation<'static, Wait<L, R, KL, KR, V>>,
    /// Admitted controls carried into the next execution phase.
    controls: WaitControls<L, R, KL, KR, V>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<L::Value, L::Error>,
}
impl<L, R, KL, KR, V> Consume<(), Step> for Start<L, R, KL, KR, V>
where
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    V: Send + 'static,
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let admission = self.admission;
        let finish = admission.closing.continuation(self.finish);
        let left = Fork::<L, KL> {
            program: self.description.left,
            permit: admission.left_permit,
            marker: PhantomData,
        };
        left.dispatch(
            admission.left,
            Continuation(Once::prepared(
                admission.started_left,
                StartedLeft {
                    right: self.description.right,
                    right_admission: admission.right,
                    right_permit: admission.right_permit,
                    started_right: admission.started_right,
                    pending: admission.pending,
                    controls: admission.controls,
                    finish,
                },
            )),
        )
        .0
    }
}
impl<L, R, KL, KR, V>
    Consume<Exit<PreparedFiber<L::Value, L::Error, Budget<L, KL>>, L::Error>, Step>
    for StartedLeft<L, R, KL, KR, V>
where
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    V: Send + 'static,
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(
        self,
        outcome: Exit<PreparedFiber<L::Value, L::Error, Budget<L, KL>>, L::Error>,
    ) -> Step {
        match outcome.into_failure() {
            Ok(left) => {
                Fork::<R, KR> {
                    program: self.right,
                    permit: self.right_permit,
                    marker: PhantomData,
                }
                .dispatch(
                    self.right_admission,
                    Continuation(Once::prepared(
                        self.started_right,
                        StartedRight {
                            left,
                            pending: self.pending,
                            controls: self.controls,
                            finish: self.finish,
                        },
                    )),
                )
                .0
            }
            Err(failure) => self.finish.call(failure).unwrap_or(Step::Done),
        }
    }
}
/// Owns the state needed to suspend until a notification arrives.
struct Wait<
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    V: Send + 'static,
> where
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    /// Left-hand input, description, or admitted branch.
    left: Step,
    /// Right-hand input, description, or admitted branch.
    right: Step,
    /// Outcome recorded for the left branch.
    left_result: Slot<Exit<L::Value, L::Error>>,
    /// Outcome recorded for the right branch.
    right_result: Slot<Exit<L::Value, L::Error>>,
    /// Cancellation authority for the left branch.
    left_cancel: Cancel<L::Error>,
    /// Cancellation authority for the right branch.
    right_cancel: Cancel<L::Error>,
    /// Task owner for the left branch.
    left_task: Task<L::Value, L::Error, Budget<L, KL>>,
    /// Task owner for the right branch.
    right_task: Task<L::Value, L::Error, Budget<R, KR>>,
    /// Execution context retained for the left branch.
    left_context: PreparedRunContext<V, L::Error>,
    /// Execution context retained for the right branch.
    right_context: PreparedRunContext<V, L::Error>,
    /// Poll state for the left branch.
    left_poll: PollContext,
    /// Poll state for the right branch.
    right_poll: PollContext,
    /// Selected execution authority retained across this phase.
    selection: Selection,
    /// Cancellation source or link selected for this operation.
    cancellation: PreparedCancellationWait<V, L::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, L::Error>,
    /// Admitted buffer for retaining cleanup failures.
    cleanup_buffer: Option<crate::CleanupFailures<L::Error>>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
    /// Continuation that receives the completed operation outcome.
    finish: Option<Finish<L::Value, L::Error>>,
    /// Whether observation of the left branch is complete.
    left_done: bool,
    /// Whether observation of the right branch is complete.
    right_done: bool,
    /// Whether settlement has finished.
    settled: bool,
}
impl<L, R, KL, KR, V>
    Consume<Exit<PreparedFiber<R::Value, R::Error, Budget<R, KR>>, L::Error>, Step>
    for StartedRight<L, R, KL, KR, V>
where
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    V: Send + 'static,
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(
        self,
        outcome: Exit<PreparedFiber<R::Value, R::Error, Budget<R, KR>>, L::Error>,
    ) -> Step {
        match outcome.into_failure() {
            Err(failure) => self.finish.call(failure).unwrap_or(Step::Done),
            Ok(right) => {
                let controls = self.controls;
                let left = Join::<L::Value, L::Error, Budget<L, KL>, L::Env> {
                    fiber: self.left,
                    marker: PhantomData,
                }
                .dispatch(
                    controls.left_join,
                    Continuation(Once::prepared(controls.left_store.0, controls.left_store.1)),
                )
                .0;
                let right = Join::<L::Value, L::Error, Budget<R, KR>, L::Env> {
                    fiber: right,
                    marker: PhantomData,
                }
                .dispatch(
                    controls.right_join,
                    Continuation(Once::prepared(
                        controls.right_store.0,
                        controls.right_store.1,
                    )),
                )
                .0;
                Step::Suspended(Pending::prepared(
                    self.pending,
                    Wait {
                        left,
                        right,
                        left_result: controls.left_result,
                        right_result: controls.right_result,
                        left_cancel: controls.left_cancel,
                        right_cancel: controls.right_cancel,
                        left_task: controls.left_task,
                        right_task: controls.right_task,
                        left_context: controls.left_context,
                        right_context: controls.right_context,
                        left_poll: controls.left_poll,
                        right_poll: controls.right_poll,
                        selection: controls.selection,
                        cancellation: controls.cancellation,
                        context: controls.context,
                        cleanup_buffer: Some(controls.cleanup_buffer),
                        panic: controls.panic,
                        finish: Some(self.finish),
                        left_done: false,
                        right_done: false,
                        settled: false,
                    },
                ))
            }
        }
    }
}
impl<L, R, KL, KR, V> Unpin for Wait<L, R, KL, KR, V>
where
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    V: Send + 'static,
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
}
impl<L, R, KL, KR, V> Drop for Wait<L, R, KL, KR, V>
where
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    V: Send + 'static,
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        if !self.settled {
            self.left_cancel.request();
            self.right_cancel.request();
        }
    }
}
impl<L, R, KL, KR, V> Wait<L, R, KL, KR, V>
where
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    V: Send + 'static,
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    /// Poll both branches and record whichever outcomes have become ready.
    fn poll_children(&mut self, cx: &mut Context<'_>) {
        if !self.left_done {
            match poll_drive(
                &mut self.left,
                &self.left_context,
                &mut self.left_poll,
                Publication::Publish,
                &mut || (),
                cx,
            ) {
                Poll::Pending => {}
                Poll::Ready(result) => {
                    if let Err(defect) = result {
                        // Slot replacement retires an earlier successful value;
                        // an invalidated slot is reported by the take below.
                        drop(self.left_result.put(Exit::Die(defect)));
                    }
                    self.left_done = true;
                    self.selection.choose(Side::Left);
                }
            }
        }
        if !self.right_done {
            match poll_drive(
                &mut self.right,
                &self.right_context,
                &mut self.right_poll,
                Publication::Publish,
                &mut || (),
                cx,
            ) {
                Poll::Pending => {}
                Poll::Ready(result) => {
                    if let Err(defect) = result {
                        drop(self.right_result.put(Exit::Die(defect)));
                    }
                    self.right_done = true;
                    self.selection.choose(Side::Right);
                }
            }
        }
    }
}
impl<L, R, KL, KR, V> Future for Wait<L, R, KL, KR, V>
where
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    V: Send + 'static,
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    /// Value returned when the operation completes.
    type Output = Step;
    /// Poll the active state, retaining unfinished work for the next wake.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Step> {
        let this = self.get_mut();
        if Pin::new(&mut this.cancellation).poll(cx).is_ready() {
            this.left_cancel.request();
            this.right_cancel.request();
        }
        let selected = this.selection.poll(cx);
        match selected {
            Ok(Some(Side::Left)) => this.right_cancel.request(),
            Ok(Some(Side::Right)) => this.left_cancel.request(),
            Ok(None) => {}
            Err(_) => {
                this.left_cancel.request();
                this.right_cancel.request();
            }
        }
        this.poll_children(cx);
        if !this.left_done || !this.right_done {
            this.context.acknowledge_clock();
            return Poll::Pending;
        }
        let left = this.left_result.take();
        let right = this.right_result.take();
        let outcome = match (this.selection.poll(cx), left, right) {
            (Ok(Some(side)), Ok(Some(left)), Ok(Some(right))) => {
                let (winner, loser, lost, protected) = match side {
                    Side::Left => (
                        left,
                        right,
                        this.right_task.update(|state| state.driver_lost),
                        this.left_cancel.protected(),
                    ),
                    Side::Right => (
                        right,
                        left,
                        this.left_task.update(|state| state.driver_lost),
                        this.right_cancel.protected(),
                    ),
                };
                this.context
                    .root
                    .contexts
                    .protected_failure(this.context.id, protected);
                let winner = this.context.publish(winner);
                match this.cleanup_buffer.take() {
                    Some(buffer) => {
                        let mut accumulator =
                            crate::PreparedCleanupAccumulator::from_reserved(winner, buffer);
                        let cleanup = catch_unwind(AssertUnwindSafe(|| {
                            accumulator.append_loser(loser, lost.unwrap_or(true));
                        }));
                        if let Err(payload) = cleanup {
                            accumulator.append_cleanup(Exit::Die(
                                super::super::super::panic_defect(this.panic.take(), payload),
                            ));
                        }
                        accumulator.finish()
                    }
                    None => Exit::Die(Defect::from(
                        crate::LibraryDefect::MissingInterpreterOutcome,
                    )),
                }
            }
            (Err(defect), _, _) | (_, Err(defect), _) | (_, _, Err(defect)) => Exit::Die(defect),
            (Ok(None), Ok(_), Ok(_))
            | (Ok(Some(_)), Ok(None), Ok(_))
            | (Ok(Some(_)), Ok(_), Ok(None)) => Exit::Die(Defect::from(
                crate::LibraryDefect::MissingInterpreterOutcome,
            )),
        };
        this.settled = true;
        Poll::Ready(
            this.finish
                .take()
                .and_then(|finish| finish.call(outcome))
                .unwrap_or(Step::Done),
        )
    }
}
impl<L, R, KL, KR> Description for Race<L, R, KL, KR>
where
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
}
impl<L, R, KL, KR> Spec for Race<L, R, KL, KR>
where
    L: Description,
    R: Description<Value = L::Value, Error = L::Error, Env = L::Env>,
    KL: Send + 'static,
    KR: Send + 'static,
    L::Env:
        HasPreparedProvider<L::Value, L::Error, KL> + HasPreparedProvider<L::Value, L::Error, KR>,
{
    /// Success value produced by this description.
    type Value = L::Value;
    /// Expected failure type carried by this description.
    type Error = L::Error;
    /// Environment required by this description.
    type Env = L::Env;
    /// Reusable provisioned backing required by this description.
    type Storage =
        Storage<<Fork<L, KL> as Spec>::Storage, <Fork<R, KR> as Spec>::Storage, L::Error>;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = Admission<L, R, KL, KR, V>;
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
        frames: &FramePool<'static>,
        cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
    ) -> Result<Self::Storage, MemoryError> {
        let _ = cleanup;
        let scopes = crate::effect_scope! {prepare_pool;memory:memory,metadata:region,scopes:capacity,limits:PreparedScopeLimits {finalizers:2,segments:0},callbacks:frames.try_clone()?,}?;
        let scopes = scopes.with_cleanup(
            cleanup
                .ok_or(MemoryError::UnsupportedRunContract)?
                .try_clone()?,
        );
        Ok(Storage {
            left: Fork::<L, KL>::provision::<V>(memory, region, capacity, frames, cleanup)?,
            right: Fork::<R, KR>::provision::<V>(memory, region, capacity, frames, cleanup)?,
            scopes,
        })
    }
    /// Compute the bytes needed for the selected backing capacity.
    fn storage_bytes<V: Send + 'static>(
        capacity: usize,
        layout: Layout,
    ) -> Result<Bytes, MemoryError> {
        Fork::<L, KL>::storage_bytes::<V>(capacity, layout)?
            .checked_add(Fork::<R, KR>::storage_bytes::<V>(capacity, layout)?)?
            .checked_add(
                PreparedScopeLimits {
                    finalizers: 2,
                    segments: 0,
                }
                .pool_demand::<L::Error>(capacity)?
                .storage_payload,
            )
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        Ok(0)
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        Fork::<L, KL>::shape::<V>()?
            .add(Fork::<R, KR>::shape::<V>()?)?
            .add(Join::<L::Value, L::Error, Budget<L, KL>, L::Env>::shape::<V>()?)?
            .add(Join::<L::Value, L::Error, Budget<R, KR>, L::Env>::shape::<V>()?)?
            .add(Closing::<Self, V>::shape(2)?)?
            .add(Demand::cleanup(1))?
            .add(Demand::panic_sites(1))?
            .add(Demand::cell::<Start<L, R, KL, KR, V>>(false))?
            .add(Demand::cell::<StartedLeft<L, R, KL, KR, V>>(true))?
            .add(Demand::cell::<StartedRight<L, R, KL, KR, V>>(true))?
            .add(Demand::cell::<Wait<L, R, KL, KR, V>>(false))?
            .add(Demand::cell::<ResultStore<L::Value, L::Error>>(true))?
            .add(Demand::cell::<ResultStore<L::Value, L::Error>>(true))?
            .add(Environment::<Mutex<Option<Exit<L::Value, L::Error>>>>::demand::<V, L::Error>())?
            .add(Environment::<Mutex<Option<Exit<L::Value, L::Error>>>>::demand::<V, L::Error>())?
            .add(Environment::<Mutex<Selected>>::demand::<V, L::Error>())
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<L::Env>,
        context: &PreparedRunContext<V, L::Error>,
        _scope: &PreparedScope<L::Error>,
        _cleanup: &PreparedRunContext<V, L::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        Self::reserve(frames, storage, environment, context)
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<L::Env>,
        context: &PreparedRunContext<V, L::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let owner = storage.scopes.checkout()?;
        let owner = match &context.root.panic_pool {
            Some(pool) => owner.with_panic_diagnostics(pool.try_clone()?)?,
            None => owner,
        };
        let scope = owner.handle()?;
        let protected = context.protected()?;
        let (left_permit, right_permit) =
            <(ScopeConstruction, ScopeConstruction) as Construction>::reserve(&scope)?;
        let selection = Selection::prepare(frames, context)?;
        let mut left = Fork::<L, KL>::reserve(frames, &storage.left, environment, context)?;
        let mut right = Fork::<R, KR>::reserve(frames, &storage.right, environment, context)?;
        left.controls.store.1.selected = Some(selection.mark(Side::Left)?);
        right.controls.store.1.selected = Some(selection.mark(Side::Right)?);
        let left_context = context.protected()?;
        let right_context = context.protected()?;
        let left_result = Slot::prepare(frames, context)?;
        let right_result = Slot::prepare(frames, context)?;
        let cleanup_buffer = owner.reserve_cleanup_buffer()?;
        let controls = WaitControls {
            cleanup_buffer,
            panic: context.reserve_panic()?,
            left_join: Join::<L::Value, L::Error, Budget<L, KL>, L::Env>::reserve(
                frames,
                &(),
                environment,
                &left_context,
            )?,
            right_join: Join::<L::Value, L::Error, Budget<R, KR>, L::Env>::reserve(
                frames,
                &(),
                environment,
                &right_context,
            )?,
            left_store: (
                frames.reserve()?,
                ResultStore {
                    result: left_result.try_clone()?,
                    selected: None,
                },
            ),
            right_store: (
                frames.reserve()?,
                ResultStore {
                    result: right_result.try_clone()?,
                    selected: None,
                },
            ),
            left_result,
            right_result,
            left_cancel: left.controls.fiber.cancel.clone_preflight()?,
            right_cancel: right.controls.fiber.cancel.clone_preflight()?,
            left_task: left.controls.task.clone_preflight()?,
            right_task: right.controls.task.clone_preflight()?,
            left_poll: left_context.poll_context(),
            right_poll: right_context.poll_context(),
            left_context,
            right_context,
            selection,
            cancellation: context.cancelled()?,
            context: context.try_clone()?,
        };
        Ok(Admission {
            entry: frames.reserve()?,
            left,
            right,
            left_permit,
            right_permit,
            started_left: frames.reserve()?,
            started_right: frames.reserve()?,
            pending: frames.reserve()?,
            controls,
            closing: Closing::reserve(owner, frames, context, &protected)?,
        })
    }
    /// Start the description with its matching admission and result continuation.
    fn dispatch<V: Send + 'static>(
        self,
        admission: Self::Admission<V>,
        finish: Continuation<L::Value, L::Error>,
    ) -> Transition {
        // Separate entry reservation from its payload, without a second lease.
        let Admission {
            entry,
            left,
            right,
            left_permit,
            right_permit,
            started_left,
            started_right,
            pending,
            controls,
            closing,
        } = admission;
        Transition(Step::More(Once::prepared(
            entry,
            Start {
                description: self,
                admission: StartAdmission {
                    left,
                    right,
                    left_permit,
                    right_permit,
                    started_left,
                    started_right,
                    pending,
                    controls,
                    closing,
                },
                finish: finish.0,
            },
        )))
    }
}
