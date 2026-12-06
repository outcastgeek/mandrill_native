//! Runtime-sized traversal of prepared synchronous leaves. Each index uses
//! the existing scoped Fork and protected Join; there is no task submission
//! or receipt implementation here.
use super::super::resource::Closing;
use super::super::scoped;
use super::{
    AssertUnwindSafe, Budget, ChildFiber, Consume, Context, Continuation, Defect, Demand,
    Description, DriveContext, Environment, Exit, Finish, Fork, FramePool, FrameReservation,
    Future, HasPreparedProvider, Join, JoinAdmission, MemoryError, Mutex, Once, Pending,
    PhantomData, Pin, Poll, PollContext, PreparedMemory, PreparedRunContext, PreparedScope,
    Publication, RegionId, ResultStore, Slot, SlotPool, Spec, Step, Transition, catch_unwind,
    output_origin_reserve, output_origin_shape, poll_drive, ready,
};
use crate::memory::{FixedVector, SlotLease};
use crate::{
    PreparedCleanupAccumulator, PreparedCleanupConfig, PreparedScopeLimits, PreparedScopePool,
};
use std::any::TypeId;

/// Callback constructing the concrete provider job.
type JobFn<J, A, E, R> = fn(J, &R) -> Exit<A, E>;
/// Typed callback constructing the operation input.
type InputFn<I, J, E> = fn(&I, usize) -> Result<J, E>;
/// Typed callback transferring a value into retained backing.
type PutFn<I, A, E> = fn(&mut I, usize, A) -> Result<(), E>;

/// Project the selected traversal item from its retained input.
fn item<J, A, E, R>(
    input: J,
    job: JobFn<J, A, E, R>,
) -> impl Description<Value = A, Error = E, Env = R, Storage = ()>
where
    J: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    ready(move |environment| job(input, environment))
}

/// Ownership of one checked-out execution or construction lane.
struct Lane<A: Send + 'static, E: Send + 'static> {
    /// Transition held for the runtime to drive next.
    step: Step,
    /// Operation result retained for its next consumer.
    result: Slot<Exit<A, E>>,
    /// Typed polling callback paired with the retained future.
    poll: PollContext,
    /// Whether this state has finished processing.
    done: bool,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Provisioned lane backing selected for concurrent operations.
type Lanes<A, E> = FixedVector<'static, Lane<A, E>>;

/// Checked-out traversal lanes returned to their pool after retirement.
struct ActiveLanes<A: Send + 'static, E: Send + 'static>(
    /// Exclusive lease of the traversal lane table.
    SlotLease<'static, Lanes<A, E>>,
);
impl<A: Send + 'static, E: Send + 'static> Drop for ActiveLanes<A, E> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        // Restore affine receipts in any abandoned Join before the enclosing
        // scope's close/abandon owner retires. Leave no live Step in a free slot.
        self.0.clear();
    }
}

/// Actual externally provisioned traversal controls and child scopes.
///
/// Root
/// graph plans must separately size their context/listener and diagnostic
/// budgets for the simultaneous children (these frames are not root frames).
pub struct PreparedTraversalPool<A: Send + 'static, E: Send + 'static> {
    /// Provisioned lanes available to the runtime owner.
    lanes: SlotPool<'static, Lanes<A, E>>,
    /// Frame pool selected for this operation.
    frames: FramePool<'static>,
    /// Provisioned backing for scopes opened by this operation.
    scopes: PreparedScopePool<E>,
    /// Scope backing available to child operations.
    child_scopes: PreparedScopePool<E>,
    /// Selected storage and execution contract.
    contract: TypeId,
}

impl<A: Send + 'static, E: Send + 'static> PreparedTraversalPool<A, E> {
    /// Provision the exact frame types for the caller's parent accumulator,
    /// child input, provider and interpreter root output type. `items` is
    /// the selected batch capacity, not the worker count. Count both active
    /// batches and completed batches whose output origins are still retained
    /// in `runs`; a returned lane slot does not recycle an output origin.
    pub fn prepare<I, J, R, K, V>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        runs: usize,
        items: usize,
        cleanup: &PreparedCleanupConfig<E>,
    ) -> Result<Self, MemoryError>
    where
        I: Send + 'static,
        J: Send + 'static,
        K: Send + 'static,
        R: HasPreparedProvider<A, E, K>,
        V: Send + 'static,
    {
        let demand = Self::demand::<I, J, R, K, V>(items)?;
        let jobs = runs
            .checked_mul(items)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let frames = memory.frames(
            region,
            runs.checked_mul(demand.frames_per_run)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            demand.frame_layout,
        )?;
        let scopes = crate::effect_scope! {
            prepare_pool;
            memory: memory, metadata: region, scopes: runs,
            limits: PreparedScopeLimits { finalizers: items, segments: 0 },
            callbacks: frames.try_clone()?,
        }?
        .with_cleanup(cleanup.try_clone()?);
        let child_scopes = crate::effect_scope! {
            prepare_pool;
            memory: memory, metadata: region, scopes: jobs,
            limits: PreparedScopeLimits { finalizers: 0, segments: 0 },
            callbacks: frames.try_clone()?,
        }?
        .with_cleanup(cleanup.try_clone()?);
        Ok(Self {
            lanes: memory.slots(region, runs, |_| {
                FixedVector::prepare(memory.allocator(region)?, items)
            })?,
            frames,
            scopes,
            child_scopes,
            contract: TypeId::of::<(I, J, R, K, V)>(),
        })
    }

    /// Per-traversal external frame and diagnostic demand at full capacity.
    pub fn demand<I, J, R, K, V>(items: usize) -> Result<Demand, MemoryError>
    where
        I: Send + 'static,
        J: Send + 'static,
        K: Send + 'static,
        R: HasPreparedProvider<A, E, K>,
        V: Send + 'static,
    {
        let lane = lane_shape::<J, A, E, R, K, V, _>(&item::<J, A, E, R>)?;
        let mut demand = Closing::<Traverse<I, J, A, E, R, K>, V>::shape(items)?
            .add(Demand::cell::<Wait<I, A, E, V>>(false))?
            .add(Demand::cleanup(1))?
            .add(Demand::panic_sites(1))?
            .add(Demand::panic_sites(3))?;
        for _ in 0..items {
            demand = demand.add(lane)?;
        }
        Ok(demand)
    }
}

/// Repeated prepared CPU/blocking leaves. Input projection and result insertion
/// are synchronous ownership transfers, not independently submitted work.
pub struct Traverse<I, J, A: Send + 'static, E: Send + 'static, R, K> {
    /// Input retained until the operation can consume it.
    input: I,
    /// Number of records or observed operations.
    count: usize,
    /// Callback that selects the next operation from the supplied input.
    select: fn(&R) -> &PreparedTraversalPool<A, E>,
    /// Callback that transfers the retained value out of its owner.
    take: InputFn<I, J, E>,
    /// Concrete job retained until provider submission.
    job: JobFn<J, A, E, R>,
    /// Callback that transfers a value into the retained owner.
    put: PutFn<I, A, E>,
    /// Configured number of entries or records supported by this backing.
    capacity: fn(MemoryError) -> E,
    /// Kind of operation represented by this record.
    kind: PhantomData<fn() -> K>,
}

/// Construct bounded prepared traversal using the explicitly selected provider and callbacks.
#[must_use]
pub fn traverse_on<I, J, A, E, R, K>(
    input: I,
    count: usize,
    select: fn(&R) -> &PreparedTraversalPool<A, E>,
    take: InputFn<I, J, E>,
    job: JobFn<J, A, E, R>,
    put: PutFn<I, A, E>,
    capacity: fn(MemoryError) -> E,
) -> Traverse<I, J, A, E, R, K>
where
    I: Send + 'static,
    J: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
{
    Traverse {
        input,
        count,
        select,
        take,
        job,
        put,
        capacity,
        kind: PhantomData,
    }
}

/// Concrete per-invocation reservations for traverse execution.
pub struct Admission<N: Description, V: Send + 'static> {
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, Entry<N, V>>,
    /// Environment retained for the duration of this operation.
    environment: Environment<N::Env>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
}
/// Owns the description or value retained at this entry point.
struct Entry<N: Description, V: Send + 'static> {
    /// Record referenced by this owner.
    node: N,
    /// Environment retained for the duration of this operation.
    environment: Environment<N::Env>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<N::Value, N::Error>,
}

/// Retains an admitted batch of work or notifications through processing.
struct Batch<N: Description, A: Send + 'static, V: Send + 'static> {
    /// Provisioned lanes available to the runtime owner.
    lanes: ActiveLanes<A, N::Error>,
    /// Future retained until the active step can make progress.
    pending: FrameReservation<'static, Wait<N::Value, A, N::Error, V>>,
    /// Frame pool selected for this operation.
    frames: FramePool<'static>,
    /// Provisioned backing for child operations.
    child_storage: scoped::Storage<(), N::Error>,
    /// Scope authority retained through this operation.
    scope: PreparedScope<N::Error>,
    /// State and controls for driving scope closure.
    closing: Closing<N, V>,
    /// Outcome or diagnostic recorded separately from the primary result.
    secondary: crate::CleanupFailures<N::Error>,
}

/// Construct the exit used when a traversal lane or item is missing.
fn missing<A, E>() -> Exit<A, E> {
    Exit::Die(Defect::from(
        crate::LibraryDefect::MissingInterpreterOutcome,
    ))
}

/// Map a lane admission refusal to the traversal's capacity error.
fn capacity_exit<A, E>(
    map: fn(MemoryError) -> E,
    error: MemoryError,
    panic: &mut Option<crate::PreparedPanicReservation>,
) -> Exit<A, E> {
    match catch_unwind(AssertUnwindSafe(|| map(error))) {
        Ok(error) => Exit::Fail(error),
        Err(payload) => Exit::Die(super::super::super::panic_defect(panic.take(), payload)),
    }
}

/// Retire an unconsumed traversal input.
fn discard_input<I, E>(
    input: I,
    outcome: Exit<I, E>,
    panic: &mut Option<crate::PreparedPanicReservation>,
) -> Exit<I, E> {
    match catch_unwind(AssertUnwindSafe(|| drop(input))) {
        Ok(()) => outcome,
        Err(payload) => Exit::Die(super::super::super::panic_defect(panic.take(), payload)),
    }
}

/// Retire a traversal input whose operation cannot be admitted.
fn refuse_input<I: Send + 'static, E: Send + 'static>(
    input: I,
    error: MemoryError,
    capacity: fn(MemoryError) -> E,
    panic: &mut Option<crate::PreparedPanicReservation>,
    finish: Finish<I, E>,
) -> Step {
    let outcome = capacity_exit(capacity, error, panic);
    let outcome = discard_input(input, outcome, panic);
    finish.call(outcome).unwrap_or(Step::Done)
}

/// Bounded set of admitted child traversal operations.
type TraversalBatch<I, J, A, E, R, K, V> = Batch<Traverse<I, J, A, E, R, K>, A, V>;
/// Concrete admission controls needed to start traversal.
type TraversalAdmission<I, J, A, E, R, K, V> =
    Result<TraversalBatch<I, J, A, E, R, K, V>, MemoryError>;

/// Callbacks paired with a checked-out lane for typed access or release.
struct LaneCallbacks<I, J, A, E, R> {
    /// Callback that transfers the retained value out of its owner.
    take: InputFn<I, J, E>,
    /// Concrete job retained until provider submission.
    job: JobFn<J, A, E, R>,
    /// Configured number of entries or records supported by this backing.
    capacity: fn(MemoryError) -> E,
}
impl<I, J, A, E, R> Copy for LaneCallbacks<I, J, A, E, R> {}
impl<I, J, A, E, R> Clone for LaneCallbacks<I, J, A, E, R> {
    /// Duplicate the retained handle.
    fn clone(&self) -> Self {
        *self
    }
}

/// Reserve the backing needed to drive the admitted traversal batch.
fn reserve_batch<I, J, A, E, R, K, V>(
    pool: &PreparedTraversalPool<A, E>,
    count: usize,
    context: &PreparedRunContext<V, E>,
) -> TraversalAdmission<I, J, A, E, R, K, V>
where
    I: Send + 'static,
    J: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
    V: Send + 'static,
{
    if pool.contract != TypeId::of::<(I, J, R, K, V)>() {
        return Err(MemoryError::UnsupportedRunContract);
    }
    let lanes = ActiveLanes(pool.lanes.try_checkout()?);
    if count > lanes.0.capacity() {
        return Err(MemoryError::NoSlot);
    }
    let owner = pool.scopes.checkout()?;
    let owner = match &context.root.panic_pool {
        Some(pool) => owner.with_panic_diagnostics(pool.try_clone()?)?,
        None => owner,
    };
    let frames = pool.frames.try_clone()?;
    let scope = owner.handle()?;
    let secondary = owner.reserve_cleanup_buffer()?;
    Ok(Batch::<Traverse<I, J, A, E, R, K>, A, V> {
        lanes,
        pending: frames.reserve()?,
        child_storage: scoped::Storage::for_leaf(pool.child_scopes.try_clone()?),
        scope,
        closing: Closing::reserve(owner, &frames, context, &context.protected()?)?
            .guard_publication(context)?,
        frames,
        secondary,
    })
}
impl<I, J, A, E, R, K, V> Consume<(), Step> for Entry<Traverse<I, J, A, E, R, K>, V>
where
    I: Send + 'static,
    J: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let Self {
            node,
            environment,
            context,
            finish,
        } = self;
        let Traverse {
            input,
            count,
            select,
            take,
            job,
            put,
            capacity,
            ..
        } = node;
        if count == 0 && !context.is_cancelled() {
            return finish.call(Exit::Success(input)).unwrap_or(Step::Done);
        }
        let mut panic = match context.reserve_panic() {
            Ok(panic) => panic,
            Err(error) => {
                return refuse_input(input, error, capacity, &mut None, finish);
            }
        };
        if context.is_cancelled() {
            let outcome = discard_input(input, Exit::Interrupted, &mut panic);
            return finish.call(outcome).unwrap_or(Step::Done);
        }
        let pool = catch_unwind(AssertUnwindSafe(|| {
            environment.with(|env| {
                let pool = select(env);
                reserve_batch::<I, J, A, E, R, K, V>(pool, count, &context)
            })
        }));
        let Batch {
            mut lanes,
            pending,
            frames,
            child_storage,
            scope,
            closing,
            secondary,
        } = match pool {
            Ok(Ok(Ok(batch))) => batch,
            Ok(Ok(Err(error))) => {
                return refuse_input(input, error, capacity, &mut panic, finish);
            }
            Ok(Err(defect)) => {
                let outcome = discard_input(input, Exit::Die(defect), &mut panic);
                return finish.call(outcome).unwrap_or(Step::Done);
            }
            Err(payload) => {
                let defect = super::super::super::panic_defect(panic.take(), payload);
                let outcome = discard_input(input, Exit::Die(defect), &mut panic);
                return finish.call(outcome).unwrap_or(Step::Done);
            }
        };
        let finish = closing.continuation(finish);
        // Construct only inert Steps until all actual provider submissions,
        // child scopes, results and observers have been reserved successfully.
        let admit = catch_unwind(AssertUnwindSafe(|| {
            admit_batch_lanes::<I, J, A, E, R, K, V>(
                &input,
                count,
                &mut lanes,
                LaneCallbacks {
                    take,
                    job,
                    capacity,
                },
                (&frames, &child_storage, &scope),
                &environment,
                &context,
            )
        }));
        match admit {
            Ok(Ok(())) => Step::Composed(Pending::prepared(
                pending,
                Wait {
                    lanes,
                    input: Some(input),
                    context,
                    finish: Some(finish),
                    put,
                    secondary: Some(secondary),
                    panic,
                },
            )),
            Ok(Err(error)) => {
                let outcome = rollback(lanes, input, Exit::Fail(error), secondary, panic);
                finish.call(outcome).unwrap_or(Step::Done)
            }
            Err(payload) => {
                let defect = super::super::super::panic_defect(panic.take(), payload);
                let outcome = rollback(lanes, input, Exit::Die(defect), secondary, panic);
                finish.call(outcome).unwrap_or(Step::Done)
            }
        }
    }
}

/// Admit the traversal lanes before starting any child.
fn admit_batch_lanes<I, J, A, E, R, K, V>(
    input: &I,
    count: usize,
    lanes: &mut ActiveLanes<A, E>,
    callbacks: LaneCallbacks<I, J, A, E, R>,
    backing: (
        &FramePool<'static>,
        &scoped::Storage<(), E>,
        &PreparedScope<E>,
    ),
    environment: &Environment<R>,
    context: &PreparedRunContext<V, E>,
) -> Result<(), E>
where
    I: Send + 'static,
    J: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
    V: Send + 'static,
{
    let LaneCallbacks {
        take,
        job,
        capacity,
    } = callbacks;
    let (frames, child_storage, scope) = backing;
    for index in 0..count {
        let input = take(input, index)?;
        let lane = admit_lane::<_, K, V>(
            item(input, job),
            frames,
            child_storage,
            scope,
            environment,
            context,
        )
        .map_err(capacity)?;
        lanes
            .0
            .push(lane)
            .map_err(|_| capacity(MemoryError::NoSlot))?;
    }
    Ok::<_, E>(())
}
/// Release the traversal admissions already reserved for a refused batch.
fn rollback<I: Send + 'static, A: Send + 'static, E: Send + 'static>(
    mut lanes: ActiveLanes<A, E>,
    input: I,
    failure: Exit<I, E>,
    secondary: crate::CleanupFailures<E>,
    panic: Option<crate::PreparedPanicReservation>,
) -> Exit<I, E> {
    let mut errors = PreparedCleanupAccumulator::from_reserved(failure, secondary);
    while let Some(mut lane) = lanes.0.pop() {
        let panic = lane.panic.take();
        if let Err(payload) = catch_unwind(AssertUnwindSafe(|| drop(lane))) {
            let defect = super::super::super::panic_defect(panic, payload);
            errors.append_cleanup(Exit::Die(defect));
        }
    }
    if let Err(payload) = catch_unwind(AssertUnwindSafe(|| drop(input))) {
        let defect = super::super::super::panic_defect(panic, payload);
        errors.append_cleanup(Exit::Die(defect));
    }
    errors.finish()
}

/// Child outcome recorded by the traversal join.
type JoinItem<N, K> = Join<<N as Spec>::Value, <N as Spec>::Error, Budget<N, K>, <N as Spec>::Env>;
/// Publishes the child handle after dispatch settles.
struct AfterFork<N: Description, K: Send + 'static, V: Send + 'static>
where
    N::Env: HasPreparedProvider<N::Value, N::Error, K>,
{
    /// State used to observe and settle a child result.
    join: JoinAdmission<N::Value, N::Error, Budget<N, K>, V>,
    /// Operation result retained for its next consumer.
    result: Finish<N::Value, N::Error>,
}
impl<N, K, V> Consume<Exit<ChildFiber<N, K>, N::Error>, Step> for AfterFork<N, K, V>
where
    N: Description,
    K: Send + 'static,
    V: Send + 'static,
    N::Env: HasPreparedProvider<N::Value, N::Error, K>,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, exit: Exit<ChildFiber<N, K>, N::Error>) -> Step {
        match exit.into_failure() {
            Ok(fiber) => {
                fiber
                    .join::<N::Env>()
                    .dispatch(self.join, Continuation(self.result))
                    .0
            }
            Err(failure) => self.result.call(failure).unwrap_or(Step::Done),
        }
    }
}

/// Compute the per-child frame demand required by one traversal lane.
fn lane_shape<J, A, E, R, K, V, N>(
    _: &impl FnOnce(J, JobFn<J, A, E, R>) -> N,
) -> Result<Demand, MemoryError>
where
    J: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    N: Description<Value = A, Error = E, Env = R, Storage = ()>,
    K: Send + 'static,
    V: Send + 'static,
{
    Fork::<N, K>::shape::<V>()?
        .add(JoinItem::<N, K>::shape::<V>()?)?
        .add(Demand::panic_sites(1))?
        .add(Demand::cell::<AfterFork<N, K, V>>(true))?
        .add(Demand::cell::<ResultStore<N::Value, N::Error>>(true))?
        .add(Environment::<Mutex<Option<Exit<N::Value, N::Error>>>>::demand::<V, N::Error>())
}

/// Reserve the control, provider, and child backing for one traversal lane.
fn admit_lane<N, K, V>(
    program: N,
    frames: &FramePool<'static>,
    storage: &scoped::Storage<(), N::Error>,
    scope: &PreparedScope<N::Error>,
    environment: &Environment<N::Env>,
    context: &PreparedRunContext<V, N::Error>,
) -> Result<Lane<N::Value, N::Error>, MemoryError>
where
    N: Description<Storage = ()>,
    K: Send + 'static,
    V: Send + 'static,
    N::Env: HasPreparedProvider<N::Value, N::Error, K>,
{
    let permit = crate::effect_scope_acquire! { reserve_permit; scope: scope }?;
    let fork = Fork::<N, K>::reserve(frames, storage, environment, context)?;
    // Parent interruption cancels children via their Fork contexts, but
    // does not withdraw the joins that prove accepted children have settled.
    let protected = context.protected()?;
    let join = JoinItem::<N, K>::reserve(frames, &(), environment, &protected)?;
    let result = Slot::prepare(frames, context)?;
    let finish = Once::prepared(
        frames.reserve()?,
        ResultStore {
            result: result.try_clone()?,
            selected: None,
        },
    );
    let start = permit
        .fork_on::<N, K>(program)
        .dispatch(
            fork,
            Continuation(Once::prepared(
                frames.reserve()?,
                AfterFork::<N, K, V> {
                    join,
                    result: finish,
                },
            )),
        )
        .0;
    Ok(Lane {
        step: start,
        result,
        poll: context.poll_context(),
        done: false,
        panic: context.reserve_panic()?,
    })
}

/// Append cleanup failures while retaining the primary exit.
fn append_cleanup<I, E: Send + 'static>(
    errors: &mut PreparedCleanupAccumulator<I, E>,
    outcome: Exit<(), E>,
    panic: &mut Option<crate::PreparedPanicReservation>,
) {
    let appended = catch_unwind(AssertUnwindSafe(|| errors.append_cleanup(outcome)));
    if let Err(payload) = appended {
        let defect = super::super::super::panic_defect(panic.take(), payload);
        errors.append_cleanup(Exit::Die(defect));
    }
}

/// Owns the state needed to suspend until a notification arrives.
struct Wait<I: Send + 'static, A: Send + 'static, E: Send + 'static, V: Send + 'static> {
    /// Provisioned lanes available to the runtime owner.
    lanes: ActiveLanes<A, E>,
    /// Input retained until the operation can consume it.
    input: Option<I>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, E>,
    /// Continuation that receives the completed operation outcome.
    finish: Option<Finish<I, E>>,
    /// Callback that transfers a value into the retained owner.
    put: PutFn<I, A, E>,
    /// Outcome or diagnostic recorded separately from the primary result.
    secondary: Option<crate::CleanupFailures<E>>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<I: Send, A: Send, E: Send, V: Send> Unpin for Wait<I, A, E, V> {}
impl<I: Send, A: Send, E: Send, V: Send> Future for Wait<I, A, E, V> {
    /// Value returned when the operation completes.
    type Output = Step;
    /// Poll the active state, retaining unfinished work for the next wake.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Step> {
        let this = self.get_mut();
        let mut pending = false;
        for lane in this.lanes.0.as_mut_slice() {
            if !lane.done {
                match poll_drive(
                    &mut lane.step,
                    &this.context,
                    &mut lane.poll,
                    Publication::Continue,
                    &mut || (),
                    cx,
                ) {
                    Poll::Pending => {}
                    Poll::Ready(result) => {
                        if let Err(defect) = result {
                            // Existing slot replacement/take handles both prior
                            // output retirement and authority failure reporting.
                            drop(lane.result.put(Exit::Die(defect)));
                        }
                        lane.done = true;
                    }
                }
            }
            pending |= !lane.done;
        }
        if pending {
            this.context.acknowledge_clock();
            return Poll::Pending;
        }
        let (Some(mut input), Some(finish), Some(secondary)) =
            (this.input.take(), this.finish.take(), this.secondary.take())
        else {
            return Poll::Ready(Step::Done);
        };
        let mut secondary = Some(secondary);
        let mut errors = None::<PreparedCleanupAccumulator<I, E>>;
        for (index, lane) in this.lanes.0.as_mut_slice().iter_mut().enumerate() {
            let result = match lane.result.take() {
                Ok(Some(exit)) => exit,
                Ok(None) => missing(),
                Err(defect) => Exit::Die(defect),
            };
            let outcome = match result.into_failure::<()>() {
                Ok(value) if errors.is_none() => {
                    match catch_unwind(AssertUnwindSafe(|| (this.put)(&mut input, index, value))) {
                        Ok(Ok(())) => continue,
                        Ok(Err(error)) => Exit::Fail(error),
                        Err(payload) => Exit::Die(super::super::super::panic_defect(
                            lane.panic.take(),
                            payload,
                        )),
                    }
                }
                Ok(value) => match catch_unwind(AssertUnwindSafe(|| drop(value))) {
                    Ok(()) => continue,
                    Err(payload) => Exit::Die(super::super::super::panic_defect(
                        lane.panic.take(),
                        payload,
                    )),
                },
                Err(failure) => failure,
            };
            if let Some(errors) = &mut errors {
                if !matches!(&outcome, Exit::Interrupted) {
                    append_cleanup(errors, outcome, &mut lane.panic);
                }
            } else if let (Err(failure), Some(secondary)) =
                (outcome.into_failure(), secondary.take())
            {
                let mut accumulator = PreparedCleanupAccumulator::from_reserved(failure, secondary);
                // Flush inherited cleanup while the accumulator and enclosing
                // close continuation are still held across any destructor panic.
                append_cleanup(&mut accumulator, Exit::Success(()), &mut lane.panic);
                errors = Some(accumulator);
            } else {
                return Poll::Ready(finish.call(missing()).unwrap_or(Step::Done));
            }
        }
        this.lanes.0.clear();
        let outcome = match errors {
            Some(mut errors) => {
                if let Err(payload) = catch_unwind(AssertUnwindSafe(|| drop(input))) {
                    let defect = super::super::super::panic_defect(this.panic.take(), payload);
                    errors.append_cleanup(Exit::Die(defect));
                }
                errors.finish()
            }
            None => Exit::Success(input),
        };
        let outcome = match catch_unwind(AssertUnwindSafe(|| this.context.publish(outcome))) {
            Ok(exit) => exit,
            Err(payload) => Exit::Die(super::super::super::panic_defect(
                this.panic.take(),
                payload,
            )),
        };
        Poll::Ready(finish.call(outcome).unwrap_or(Step::Done))
    }
}

impl<I, J, A, E, R, K> Description for Traverse<I, J, A, E, R, K>
where
    I: Send + 'static,
    J: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
{
}
impl<I, J, A, E, R, K> Spec for Traverse<I, J, A, E, R, K>
where
    I: Send + 'static,
    J: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: Send + 'static,
{
    /// Success value produced by this description.
    type Value = I;
    /// Expected failure type carried by this description.
    type Error = E;
    /// Environment required by this description.
    type Env = R;
    /// Reusable provisioned backing required by this description.
    type Storage = ();
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = Admission<Self, V>;
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        _: &PreparedMemory<'static>,
        _: RegionId,
        _: usize,
        _: &FramePool<'static>,
        _: Option<&PreparedCleanupConfig<E>>,
    ) -> Result<(), MemoryError> {
        if <R as HasPreparedProvider<A, E, K>>::CONSTRUCTION_KEY.is_some() {
            return Err(MemoryError::UnsupportedRunContract);
        }
        Ok(())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        Ok(0)
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        Demand::cell::<Entry<Self, V>>(false).add(output_origin_shape::<R, V, E>())
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &(),
        env: &Environment<R>,
        context: &PreparedRunContext<V, E>,
        _: &PreparedScope<E>,
        _: &PreparedRunContext<V, E>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        Self::reserve(frames, storage, env, context)
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        (): &(),
        env: &Environment<R>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        // Loop origin groups redirect persistent reservations to their parent
        // pool. A runtime-sized batch cannot charge those frames to the loop's
        // fixed shape. Refuse before any indexed input is taken.
        if context.origin_group.is_some() {
            return Err(MemoryError::UnsupportedRunContract);
        }
        let origin = output_origin_reserve(frames, env, context)?;
        let admission = Admission {
            entry: frames.reserve()?,
            environment: env.try_clone()?,
            context: context.try_clone()?,
        };
        origin
            .attach(env.try_clone()?)
            .map_err(|(error, _)| error)?;
        Ok(admission)
    }
    /// Start the description with its matching admission and result continuation.
    fn dispatch<V: Send + 'static>(
        self,
        admission: Self::Admission<V>,
        finish: Continuation<I, E>,
    ) -> Transition {
        Transition(Step::More(Once::prepared(
            admission.entry,
            Entry {
                node: self,
                environment: admission.environment,
                context: admission.context,
                finish: finish.0,
            },
        )))
    }
}
