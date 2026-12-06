//! Reusable while-loop lanes use the existing prepared Step evaluator.
use super::super::retention::{GroupLease, OriginGroup};
use super::{
    AssertUnwindSafe, Bytes, Consume, Continuation, Defect, Demand, Description, Environment, Exit,
    Finish, FramePool, FrameReservation, Invoke, Layout, MemoryError, Once, PhantomData,
    PreparedMemory, PreparedOutputOwnerReservation, PreparedRunContext, RegionId, SlotPool, Spec,
    Step, Transition, catch_unwind, output_origin_reserve, output_origin_shape, output_owner_shape,
};
use crate::memory::SlotLease;

/// Descriptor for the existing lazy while-loop grammar.
pub struct WhileLoop<G, F, M, N> {
    /// Owner that keeps the protected state valid until this phase ends.
    guard: G,
    /// Operation or admitted storage for the body phase.
    body: F,
    /// Application error mapper for refused capacity admission.
    on_capacity: M,
    /// Whether to check cancellation before rearming the transition.
    check_before_rearm: bool,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> N>,
}
/// Select a reusable guard, body factory, and typed runtime capacity mapping.
pub fn while_loop<G, F, M, N>(guard: G, body: F, on_capacity: M) -> WhileLoop<G, F, M, N>
where
    N: Description<Value = ()>,
    G: Fn() -> bool + Send + Sync + 'static,
    F: Fn() -> N + Send + Sync + 'static,
    M: Fn(MemoryError) -> N::Error + Send + Sync + 'static,
{
    WhileLoop {
        guard,
        body,
        on_capacity,
        check_before_rearm: false,
        marker: PhantomData,
    }
}

/// After a successful iteration, check the guard before reserving another
/// body. A false guard completes without a redundant admission attempt.
/// Initial body admission still precedes the first guard check.
pub fn while_loop_check_before_rearm<G, F, M, N>(
    guard: G,
    body: F,
    on_capacity: M,
) -> WhileLoop<G, F, M, N>
where
    N: Description<Value = ()>,
    G: Fn() -> bool + Send + Sync + 'static,
    F: Fn() -> N + Send + Sync + 'static,
    M: Fn(MemoryError) -> N::Error + Send + Sync + 'static,
{
    WhileLoop {
        guard,
        body,
        on_capacity,
        check_before_rearm: true,
        marker: PhantomData,
    }
}

impl<G, F, M, N> Description for WhileLoop<G, F, M, N>
where
    N: Description<Value = ()>,
    G: Fn() -> bool + Send + Sync + 'static,
    F: Fn() -> N + Send + Sync + 'static,
    M: Fn(MemoryError) -> N::Error + Send + Sync + 'static,
{
}
// During rearm the current advance and terminal remain live while the next
// continuation, resume, and advance are admitted: five actual cells.
/// Number of concrete control cells reserved per loop iteration.
const CONTROL_CELLS: usize = 5;
/// Ownership of one checked-out execution or construction lane.
struct Lane<N: Description> {
    /// Frame pool retained for executing the body.
    body_frames: FramePool<'static>,
    /// Admitted controls carried into the next execution phase.
    controls: FramePool<'static>,
    /// Pool of origin groups available for new publications.
    groups: SlotPool<'static, OriginGroup>,
    /// Operation or admitted storage for the body phase.
    body: N::Storage,
}
/// Reusable storage for the loop body, nested scopes and iteration control cells.
pub struct LoopStorage<N: Description> {
    /// Provisioned lanes available to the runtime owner.
    lanes: SlotPool<'static, Lane<N>>,
}
/// Admission and ownership used to execute the scoped operation.
struct ScopedState<V: Send + 'static, E: Send + 'static> {
    /// Scope authority retained through this operation.
    scope: crate::PreparedScope<E>,
    /// Cleanup authority retained through completion or abandonment.
    cleanup: PreparedRunContext<V, E>,
}
/// Concrete admission backing needed to dispatch an enclosing scoped description.
type ScopedAdmission<'a, V, E> =
    Option<(&'a crate::PreparedScope<E>, &'a PreparedRunContext<V, E>)>;
/// Current operation state protected by this owner.
struct State<
    G: Send + 'static,
    F: Send + 'static,
    M: Send + 'static,
    N: Description<Value = ()>,
    V: Send + 'static,
> {
    /// Owner that keeps the protected state valid until this phase ends.
    guard: G,
    /// Operation or admitted storage for the body phase.
    body: F,
    /// Application error mapper for refused capacity admission.
    on_capacity: M,
    /// Whether to check cancellation before rearming the transition.
    check_before_rearm: bool,
    /// Selected construction lane retained for this operation.
    lane: SlotLease<'static, Lane<N>>,
    /// Parent identity or owner linked to this operation.
    parent: PreparedRunContext<V, N::Error>,
    /// Frame pool retained from the enclosing execution.
    enclosing_frames: FramePool<'static>,
    /// Environment retained for the duration of this operation.
    environment: Environment<N::Env>,
    /// Scope-specific state retained by the operation.
    scoped: Option<ScopedState<V, N::Error>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<(), N::Error>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Invoke<(), N::Error>>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Owns the description and reserved controls for one loop iteration.
struct Iteration<N: Description<Value = ()>, V: Send + 'static> {
    /// Concrete reservations retained until execution or abandonment.
    admission: N::Admission<V>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Retained owner of the selected record group.
    group: GroupLease,
    /// Reserved backing for promoting this owner across the boundary.
    promotion: PreparedOutputOwnerReservation<GroupLease, V, N::Error>,
}
/// Concrete state retained between admission and continuation.
struct Controls<
    G: Send + 'static,
    F: Send + 'static,
    M: Send + 'static,
    N: Description<Value = ()>,
    V: Send + 'static,
> {
    /// Control that hands the result to the next execution phase.
    continuation: FrameReservation<'static, Continue<G, F, M, N, V>>,
    /// State retained until execution can resume.
    resume: FrameReservation<'static, Resume<G, F, M, N, V>>,
    /// Backing or callback for advancing to the next stage.
    advance: FrameReservation<'static, Advance<G, F, M, N, V>>,
}
/// Reserved initial and iteration state for one admitted prepared loop.
pub struct LoopAdmission<
    G: Send + 'static,
    F: Send + 'static,
    M: Send + 'static,
    N: Description<Value = ()>,
    V: Send + 'static,
> {
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, Entry<G, F, M, N, V>>,
    /// Initial state from which execution starts.
    initial: Initial<G, F, M, N, V>,
}
/// Retains the state needed before the first dispatch.
struct Initial<
    G: Send + 'static,
    F: Send + 'static,
    M: Send + 'static,
    N: Description<Value = ()>,
    V: Send + 'static,
> {
    /// Selected construction lane retained for this operation.
    lane: SlotLease<'static, Lane<N>>,
    /// Parent identity or owner linked to this operation.
    parent: PreparedRunContext<V, N::Error>,
    /// Frame pool retained from the enclosing execution.
    enclosing_frames: FramePool<'static>,
    /// Environment retained for the duration of this operation.
    environment: Environment<N::Env>,
    /// Scope-specific state retained by the operation.
    scoped: Option<ScopedState<V, N::Error>>,
    /// Retained state for the current iteration.
    iteration: Iteration<N, V>,
    /// Admitted controls carried into the next execution phase.
    controls: Controls<G, F, M, N, V>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Invoke<(), N::Error>>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Owns the description or value retained at this entry point.
struct Entry<
    G: Send + 'static,
    F: Send + 'static,
    M: Send + 'static,
    N: Description<Value = ()>,
    V: Send + 'static,
> {
    /// Concrete executable description selected for this phase.
    description: WhileLoop<G, F, M, N>,
    /// Initial state from which execution starts.
    initial: Initial<G, F, M, N, V>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<(), N::Error>,
}
/// Control that advances execution after the current phase succeeds.
struct Continue<
    G: Send + 'static,
    F: Send + 'static,
    M: Send + 'static,
    N: Description<Value = ()>,
    V: Send + 'static,
> {
    /// Current runtime state protected by this owner.
    state: State<G, F, M, N, V>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Retained owner of the selected record group.
    group: GroupLease,
    /// Reserved backing for promoting this owner across the boundary.
    promotion: PreparedOutputOwnerReservation<GroupLease, V, N::Error>,
    /// State retained until execution can resume.
    resume: FrameReservation<'static, Resume<G, F, M, N, V>>,
    /// Backing or callback for advancing to the next stage.
    advance: FrameReservation<'static, Advance<G, F, M, N, V>>,
}
/// Continuation state transferred back into active execution.
struct Resume<
    G: Send + 'static,
    F: Send + 'static,
    M: Send + 'static,
    N: Description<Value = ()>,
    V: Send + 'static,
> {
    /// Current runtime state protected by this owner.
    state: State<G, F, M, N, V>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Retained owner of the selected record group.
    group: GroupLease,
    /// Reserved backing for promoting this owner across the boundary.
    promotion: PreparedOutputOwnerReservation<GroupLease, V, N::Error>,
    /// Owned exit retained for transfer to the next consumer.
    outcome: Exit<(), N::Error>,
    /// Backing or callback for advancing to the next stage.
    advance: FrameReservation<'static, Advance<G, F, M, N, V>>,
}
/// Controls the transition to the next continuation or iteration.
struct Advance<
    G: Send + 'static,
    F: Send + 'static,
    M: Send + 'static,
    N: Description<Value = ()>,
    V: Send + 'static,
> {
    /// Current runtime state protected by this owner.
    state: State<G, F, M, N, V>,
}
/// Reserve the controls used to drive the loop and publish its terminal result.
fn controls<
    G: Send + 'static,
    F: Send + 'static,
    M: Send + 'static,
    N: Description<Value = ()>,
    V: Send + 'static,
>(
    frames: &FramePool<'static>,
) -> Result<Controls<G, F, M, N, V>, MemoryError> {
    Ok(Controls {
        continuation: frames.reserve()?,
        resume: frames.reserve()?,
        advance: frames.reserve()?,
    })
}
/// Admit an iteration using the selected loop lane and enclosing scope.
fn iteration<N: Description<Value = ()>, V: Send + 'static>(
    lane: &Lane<N>,
    parent: &PreparedRunContext<V, N::Error>,
    enclosing_frames: &FramePool<'static>,
    environment: &Environment<N::Env>,
    scoped: Option<&ScopedState<V, N::Error>>,
) -> Result<Iteration<N, V>, MemoryError> {
    let promotion = parent.reserve_output_owner::<GroupLease>(enclosing_frames)?;
    let (context, group) = OriginGroup::begin(&lane.groups, parent, environment, enclosing_frames)?;
    let admission = if let Some(scoped) = scoped {
        let cleanup = scoped.cleanup.with_origin_of(&context)?;
        N::reserve_scoped(
            &lane.body_frames,
            &lane.body,
            environment,
            &context,
            &scoped.scope,
            &cleanup,
        )?
    } else {
        N::reserve(&lane.body_frames, &lane.body, environment, &context)?
    };
    Ok(Iteration {
        admission,
        context,
        group,
        promotion,
    })
}
/// Prepare the continuation used to publish the loop's terminal exit.
fn terminal<G: Send + 'static, F: Send + 'static, M: Send + 'static, N, V>(
    state: State<G, F, M, N, V>,
    outcome: Exit<(), N::Error>,
) -> Step
where
    N: Description<Value = ()>,
    V: Send + 'static,
{
    Step::More(Once::prepared(
        state.failed,
        Invoke {
            outcome,
            finish: state.finish,
        },
    ))
}
/// Forward a loop outcome after applying its configured error mapping.
fn mapped<G: Send + 'static, F: Send + 'static, M, N, V>(
    mut state: State<G, F, M, N, V>,
    error: MemoryError,
) -> Step
where
    N: Description<Value = ()>,
    V: Send + 'static,
    M: Fn(MemoryError) -> N::Error + Send + Sync + 'static,
{
    if state.parent.is_cancelled() {
        return terminal(state, Exit::Interrupted);
    }
    let outcome = match catch_unwind(AssertUnwindSafe(|| (state.on_capacity)(error))) {
        Ok(error) => Exit::Fail(error),
        Err(panic) => Exit::Die(super::super::panic_defect(state.panic.take(), panic)),
    };
    terminal(state, outcome)
}
/// Run the loop guard under the selected cancellation and panic policy.
fn check_guard<G, F, M, N, V>(state: &mut State<G, F, M, N, V>) -> Result<bool, Defect>
where
    N: Description<Value = ()>,
    V: Send + 'static,
    G: Fn() -> bool + Send + Sync + 'static,
    F: Send + 'static,
    M: Send + 'static,
{
    catch_unwind(AssertUnwindSafe(|| (state.guard)()))
        .map_err(|panic| super::super::panic_defect(state.panic.take(), panic))
}

/// Start the loop body using the selected iteration backing.
fn start<G, F, M, N, V>(
    mut state: State<G, F, M, N, V>,
    iteration: Iteration<N, V>,
    controls: Controls<G, F, M, N, V>,
    guard_already_true: bool,
) -> Step
where
    N: Description<Value = ()>,
    V: Send + 'static,
    G: Fn() -> bool + Send + Sync + 'static,
    F: Fn() -> N + Send + Sync + 'static,
    M: Fn(MemoryError) -> N::Error + Send + Sync + 'static,
{
    if state.parent.is_cancelled() {
        return terminal(state, Exit::Interrupted);
    }
    let guard = if guard_already_true {
        Ok(true)
    } else {
        check_guard(&mut state)
    };
    match guard {
        Err(defect) => terminal(state, Exit::Die(defect)),
        Ok(false) => terminal(state, Exit::Success(())),
        Ok(true) => {
            let description = match catch_unwind(AssertUnwindSafe(|| (state.body)())) {
                Ok(value) => value,
                Err(panic) => {
                    let defect = super::super::panic_defect(state.panic.take(), panic);
                    return terminal(state, Exit::Die(defect));
                }
            };
            let finish = Once::prepared(
                controls.continuation,
                Continue {
                    state,
                    context: iteration.context,
                    group: iteration.group,
                    promotion: iteration.promotion,
                    resume: controls.resume,
                    advance: controls.advance,
                },
            );
            description
                .dispatch(iteration.admission, Continuation(finish))
                .0
        }
    }
}
impl<G, F, M, N, V> Consume<(), Step> for Entry<G, F, M, N, V>
where
    N: Description<Value = ()>,
    V: Send + 'static,
    G: Fn() -> bool + Send + Sync + 'static,
    F: Fn() -> N + Send + Sync + 'static,
    M: Fn(MemoryError) -> N::Error + Send + Sync + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let Initial {
            lane,
            parent,
            enclosing_frames,
            environment,
            scoped,
            iteration,
            controls,
            failed,
            panic,
        } = self.initial;
        let state = State {
            guard: self.description.guard,
            body: self.description.body,
            on_capacity: self.description.on_capacity,
            check_before_rearm: self.description.check_before_rearm,
            lane,
            parent,
            enclosing_frames,
            environment,
            scoped,
            finish: self.finish,
            failed,
            panic,
        };
        start(state, iteration, controls, false)
    }
}
impl<G, F, M, N, V> Consume<Exit<(), N::Error>, Step> for Continue<G, F, M, N, V>
where
    N: Description<Value = ()>,
    V: Send + 'static,
    G: Fn() -> bool + Send + Sync + 'static,
    F: Fn() -> N + Send + Sync + 'static,
    M: Fn(MemoryError) -> N::Error + Send + Sync + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, outcome: Exit<(), N::Error>) -> Step {
        Step::More(Once::prepared(
            self.resume,
            Resume {
                state: self.state,
                context: self.context,
                group: self.group,
                promotion: self.promotion,
                outcome,
                advance: self.advance,
            },
        ))
    }
}
impl<G, F, M, N, V> Consume<(), Step> for Resume<G, F, M, N, V>
where
    N: Description<Value = ()>,
    V: Send + 'static,
    G: Fn() -> bool + Send + Sync + 'static,
    F: Fn() -> N + Send + Sync + 'static,
    M: Fn(MemoryError) -> N::Error + Send + Sync + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        match self.outcome {
            Exit::Success(()) => {
                drop(self.context);
                drop(self.group);
                drop(self.promotion);
                Step::More(Once::prepared(self.advance, Advance { state: self.state }))
            }
            outcome @ (Exit::Fail(_)
            | Exit::Die(_)
            | Exit::Interrupted
            | Exit::FinalizationFailed(_)) => {
                // The promotion owner belongs to the enclosing sink; only the
                // non-root-counting group lease is installed in its payload.
                let authority = self.promotion.install_for_invocation(self.group);
                drop(authority);
                drop(self.context);
                drop(self.advance);
                terminal(self.state, outcome)
            }
        }
    }
}
impl<G, F, M, N, V> Consume<(), Step> for Advance<G, F, M, N, V>
where
    N: Description<Value = ()>,
    V: Send + 'static,
    G: Fn() -> bool + Send + Sync + 'static,
    F: Fn() -> N + Send + Sync + 'static,
    M: Fn(MemoryError) -> N::Error + Send + Sync + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let mut state = self.state;
        if state.parent.is_cancelled() {
            return terminal(state, Exit::Interrupted);
        }
        let guard_already_true = state.check_before_rearm;
        if guard_already_true {
            match check_guard(&mut state) {
                Ok(true) => {}
                Ok(false) => return terminal(state, Exit::Success(())),
                Err(defect) => return terminal(state, Exit::Die(defect)),
            }
        }
        let iteration = match iteration::<N, V>(
            &state.lane,
            &state.parent,
            &state.enclosing_frames,
            &state.environment,
            state.scoped.as_ref(),
        ) {
            Ok(value) => value,
            Err(error) => return mapped(state, error),
        };
        let controls = match controls::<G, F, M, N, V>(&state.lane.controls) {
            Ok(value) => value,
            Err(error) => {
                drop(iteration);
                return mapped(state, error);
            }
        };
        start(state, iteration, controls, guard_already_true)
    }
}
/// Reserve backing for the loop's private per-iteration state.
fn private_cell<T>(continuation: bool) -> Demand {
    let mut demand = Demand::cell::<T>(continuation);
    demand.frames_per_run = 0;
    demand.continuations = 0;
    demand.descriptions = 0;
    demand
}
/// Compute the number of frames a loop body can retain across iterations.
fn body_frame_count(demand: Demand) -> Result<usize, MemoryError> {
    let persistent = demand
        .origin_frames
        .checked_sub(demand.environment_origin_frames)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    demand
        .frames_per_run
        .checked_sub(persistent)
        .ok_or(MemoryError::ArithmeticOverflow)
}
/// Reserve the backing for the first loop iteration.
fn reserve_initial<G, F, M, N, V>(
    frames: &FramePool<'static>,
    storage: &LoopStorage<N>,
    environment: &Environment<N::Env>,
    context: &PreparedRunContext<V, N::Error>,
    scoped: ScopedAdmission<'_, V, N::Error>,
) -> Result<LoopAdmission<G, F, M, N, V>, MemoryError>
where
    N: Description<Value = ()>,
    V: Send + 'static,
    G: Send + 'static,
    F: Send + 'static,
    M: Send + 'static,
{
    let origin = output_origin_reserve::<N::Env, V, N::Error>(frames, environment, context)?;
    let lane = storage.lanes.try_checkout()?;
    let parent = context.try_clone()?;
    let enclosing_frames = frames.try_clone()?;
    let environment = environment.try_clone()?;
    let scoped = scoped
        .map(|(scope, cleanup)| {
            Ok(ScopedState {
                scope: scope.try_clone()?,
                cleanup: cleanup.try_clone()?,
            })
        })
        .transpose()?;
    let failed = lane.controls.reserve()?;
    let iteration = iteration::<N, V>(
        &lane,
        &parent,
        &enclosing_frames,
        &environment,
        scoped.as_ref(),
    )?;
    let controls = controls::<G, F, M, N, V>(&lane.controls)?;
    let panic = context.reserve_panic()?;
    let entry = frames.reserve()?;
    origin
        .attach(environment.try_clone()?)
        .map_err(|(error, _)| error)?;
    Ok(LoopAdmission {
        entry,
        initial: Initial {
            lane,
            parent,
            enclosing_frames,
            environment,
            scoped,
            iteration,
            controls,
            failed,
            panic,
        },
    })
}
impl<G, F, M, N> Spec for WhileLoop<G, F, M, N>
where
    N: Description<Value = ()>,
    G: Fn() -> bool + Send + Sync + 'static,
    F: Fn() -> N + Send + Sync + 'static,
    M: Fn(MemoryError) -> N::Error + Send + Sync + 'static,
{
    /// Success value produced by this description.
    type Value = ();
    /// Expected failure type carried by this description.
    type Error = N::Error;
    /// Environment required by this description.
    type Env = N::Env;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = LoopAdmission<G, F, M, N, V>;
    /// Reusable provisioned backing required by this description.
    type Storage = LoopStorage<N>;
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
        frames: &FramePool<'static>,
        cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
    ) -> Result<Self::Storage, MemoryError> {
        let body_demand = N::shape::<V>()?;
        let layout = frames.layout();
        if layout.align() < body_demand.frame_layout.align() {
            return Err(MemoryError::UnsupportedAlignment {
                requested: body_demand.frame_layout.align(),
                supported: layout.align(),
            });
        }
        if layout.size() < body_demand.frame_layout.size() {
            return Err(MemoryError::ValueTooLarge {
                requested: Bytes::new(body_demand.frame_layout.size()),
                capacity: Bytes::new(layout.size()),
            });
        }
        let lanes = memory.slots(region, capacity, |_| {
            let body_frames = memory.frames(region, body_frame_count(body_demand)?, layout)?;
            let controls = memory.frames(region, CONTROL_CELLS, layout)?;
            let groups = memory.slots(region, 1, |_| Ok(OriginGroup::new()))?;
            let body = N::provision::<V>(memory, region, 1, &body_frames, cleanup)?;
            Ok(Lane {
                body_frames,
                controls,
                groups,
                body,
            })
        })?;
        Ok(LoopStorage { lanes })
    }
    /// Compute the bytes needed for the selected backing capacity.
    fn storage_bytes<V: Send + 'static>(
        capacity: usize,
        layout: Layout,
    ) -> Result<Bytes, MemoryError> {
        let body = N::shape::<V>()?;
        let lane = FramePool::storage_bytes(body_frame_count(body)?, layout)?
            .checked_add(FramePool::storage_bytes(CONTROL_CELLS, layout)?)?
            .checked_add(SlotPool::<OriginGroup>::storage_bytes(1)?)?
            .checked_add(N::storage_bytes::<V>(1, layout)?)?;
        SlotPool::<Lane<N>>::storage_bytes(capacity)?.checked_add(lane.checked_mul(capacity)?)
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        N::scope_finalizers()
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        let mut body = N::shape::<V>()?;
        // Each possible origin gets one enclosing-pool headroom cell. Exact
        // base-environment aliases can instead use the private lane; the two
        // alternatives must both be physically available before selection.
        body.frames_per_run = body.origin_frames;
        body.continuations = 0;
        body.descriptions = 0;
        let promotion = output_owner_shape::<GroupLease, V, N::Error>();
        body.add(Demand::cell::<Entry<G, F, M, N, V>>(false))?
            .add(private_cell::<Continue<G, F, M, N, V>>(true))?
            .add(private_cell::<Resume<G, F, M, N, V>>(true))?
            .add(private_cell::<Advance<G, F, M, N, V>>(false))?
            .add(private_cell::<Invoke<(), N::Error>>(true))?
            .add(promotion)?
            .add(Demand::panic_sites(1))?
            .add(output_origin_shape::<N::Env, V, N::Error>())
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Env>,
        context: &PreparedRunContext<V, Self::Error>,
        enclosing: &crate::PreparedScope<Self::Error>,
        cleanup: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        reserve_initial(
            frames,
            storage,
            environment,
            context,
            Some((enclosing, cleanup)),
        )
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Env>,
        context: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        reserve_initial(frames, storage, environment, context, None)
    }
    /// Start the description with its matching admission and result continuation.
    fn dispatch<V: Send + 'static>(
        self,
        admission: Self::Admission<V>,
        finish: Continuation<(), Self::Error>,
    ) -> Transition {
        Transition(Step::More(Once::prepared(
            admission.entry,
            Entry {
                description: self,
                initial: admission.initial,
                finish: finish.0,
            },
        )))
    }
}
