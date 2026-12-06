//! Recorded bounded parallelism and races.

use super::{
    ActivityRunError, HasWorkflowEngine, RecordedRace, WorkflowActivity, WorkflowActivityId,
    WorkflowEngine, WorkflowRaceId, WorkflowRunId,
};
use crate::internal::runtime;
use crate::memory::MetadataLock;
use crate::{Effect, Exit, HasTaskSpawner};
use crate::{
    effect, effect_for_each_concurrent, effect_map, effect_map_error, effect_provide_some,
    effect_race, effect_sync, effect_try_sync, service,
};
use std::num::{NonZeroU32, NonZeroUsize};
use std::sync::Arc;

/// Type alias for engine error in workflow durable parallel.
///
/// # Type parameters
/// - `R`: Environment type.
type EngineError<R> = <<R as HasWorkflowEngine>::Engine as WorkflowEngine>::Error;
/// Type alias for branch body in workflow durable parallel.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
/// - `BodyError`: Error produced by the registered workflow body.
/// - `R`: Environment type.
type BranchBody<A, E, BodyError, R> = dyn Fn() -> Effect<Result<A, E>, BodyError, R> + Send + Sync;
/// Type alias for branch results in workflow durable parallel.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
type BranchResults<A, E> = Vec<Result<A, E>>;

/// One replayable branch in a bounded fan-out. The activity identity is
/// stable across reconstruction; the body is registered code, not state.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
/// - `BodyError`: Error produced by the registered workflow body.
/// - `R`: Environment type.
pub struct DurableBranch<A, E, BodyError, R>
where
    A: Send + 'static,
    E: Send + 'static,
    BodyError: Send + 'static,
    R: Send + Sync + 'static,
{
    activity: WorkflowActivity<A, E>,
    body: Arc<BranchBody<A, E, BodyError, R>>,
}

impl<A, E, BodyError, R> Clone for DurableBranch<A, E, BodyError, R>
where
    A: Send + 'static,
    E: Send + 'static,
    BodyError: Send + 'static,
    R: Send + Sync + 'static,
{
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        Self {
            activity: self.activity.clone(),
            body: Arc::clone(&self.body),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// The recorded delay and attempt limits for a replayable retry.
pub struct DurableRetryPolicy {
    /// The maximum permitted attempts. Type: `NonZeroU32`.
    pub max_attempts: NonZeroU32,
    /// A fixed decision is replayable without evaluating arbitrary ambient
    /// state between attempts.
    pub retry_domain_errors: bool,
}

#[derive(Debug)]
/// An attempt, schedule, or engine failure in a durable retry.
///
/// # Type parameters
/// - `EngineError`: Error returned by the workflow engine.
/// - `BodyError`: Error produced by the registered workflow body.
pub enum DurableRetryError<EngineError, BodyError> {
    /// A branch failed during parallel or race coordination.
    Branch {
        /// Identity of the registered workflow activity. Type: `WorkflowActivityId`.
        activity: WorkflowActivityId,
        /// The underlying failure or provider cause. Type: `ActivityRunError<EngineError, BodyError>`.
        source: ActivityRunError<EngineError, BodyError>,
    },
    /// No further attempt can be allocated without exceeding its range.
    AttemptExhausted,
}

/// A replayable retry description whose decisions are recorded by the workflow engine.
pub struct DurableRetry;

impl DurableRetry {
    /// Execute or describe one run using the supplied environment and inputs.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Additional bound: `Send + 'static`.
    /// - `E`: Domain-error type. Additional bound: `Send + 'static`.
    /// - `BodyError`: Error produced by the registered workflow body. Additional bound: `Send + 'static`.
    /// - `R`: Environment type. Additional bound: `HasWorkflowEngine + Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `run` (`WorkflowRunId`): Stable identity of the workflow run being inspected or changed.
    /// - `branch` (`DurableBranch<A, E, BodyError, R>`): The branch supplied to this operation.
    /// - `policy` (`DurableRetryPolicy`): The caller-supplied behavior policy.
    ///
    /// # Returns
    /// Type: `Effect<Result<A, E>, DurableRetryError<EngineError<R>, BodyError>, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn run<A, E, BodyError, R>(
        run: WorkflowRunId,
        branch: DurableBranch<A, E, BodyError, R>,
        policy: DurableRetryPolicy,
    ) -> Effect<Result<A, E>, DurableRetryError<EngineError<R>, BodyError>, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        BodyError: Send + 'static,
        R: HasWorkflowEngine + Send + Sync + 'static,
    {
        retry_step(run, branch, policy, NonZeroU32::MIN)
    }
}

///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `BodyError`: Error produced by the registered workflow body. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `HasWorkflowEngine + Send + Sync + 'static`.
///
/// # Parameters
/// - `run` (`WorkflowRunId`): Stable identity of the workflow run being inspected or changed.
/// - `branch` (`DurableBranch<A, E, BodyError, R>`): The branch supplied to this operation.
/// - `policy` (`DurableRetryPolicy`): The caller-supplied behavior policy.
/// - `attempt` (`NonZeroU32`): Ordinal execution or delivery attempt being recorded.
///
/// # Returns
/// Type: `Effect<Result<A, E>, DurableRetryError<EngineError<R>, BodyError>, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
fn retry_step<A, E, BodyError, R>(
    run: WorkflowRunId,
    branch: DurableBranch<A, E, BodyError, R>,
    policy: DurableRetryPolicy,
    attempt: NonZeroU32,
) -> Effect<Result<A, E>, DurableRetryError<EngineError<R>, BodyError>, R>
where
    A: Send + 'static,
    E: Send + 'static,
    BodyError: Send + 'static,
    R: HasWorkflowEngine + Send + Sync + 'static,
{
    {
        let __dsl_factory = move || {
            let run = run.clone();
            let branch = branch.clone();
            let next_branch = branch.clone();
            let activity = branch.id().clone();
            {
                let __dsl_program = effect_map_error! {
                program: branch
                .into_effect(run.clone(), attempt), map: move |source| DurableRetryError::Branch {
                    activity: activity.clone(),
                    source,
                }, };
                effect! {
                    let __dsl_program = __dsl_program.clone(); let next_branch = next_branch.clone(); let run = run.clone(); let result = __dsl_program?; match result {
                    Err(_) if policy.retry_domain_errors && attempt < policy.max_attempts => {
                        let next = attempt.get().checked_add(1).and_then(NonZeroU32::new);
                        next.map_or_else(|| { effect_try_sync! { once; body: { let __dsl_result = Err(DurableRetryError::AttemptExhausted); /* SchemaIssue retains prepared children; boxing would allocate. */ #[allow(clippy::result_large_err)] move || __dsl_result }, on_error: ::core::convert::identity, } }, |next| { retry_step(run.clone(), next_branch.clone(), policy, next) })
                    }
                    other => effect_sync! { once; body: move || other, },
                }? }
            }
        };
        effect! { __dsl_factory()? }
    }
}

impl<A, E, BodyError, R> DurableBranch<A, E, BodyError, R>
where
    A: Send + 'static,
    E: Send + 'static,
    BodyError: Send + 'static,
    R: Send + Sync + 'static,
{
    #[must_use]
    /// Construct a `DurableBranch` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `BodyError`: Error produced by the registered workflow body.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `activity` (`WorkflowActivity<A, E>`): The activity supplied to this operation.
    /// - `body` (`impl Fn() -> Effect<Result<A, E>, BodyError, R> + Send + Sync + 'static`): Application callback or effect executed inside the owning scope.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(
        activity: WorkflowActivity<A, E>,
        body: impl Fn() -> Effect<Result<A, E>, BodyError, R> + Send + Sync + 'static,
    ) -> Self {
        Self {
            activity,
            body: Arc::new(body),
        }
    }

    #[must_use]
    /// Return the stable identity associated with this value.
    ///
    /// # Type parameters
    /// - `A`: Application value type.
    /// - `E`: Domain-error type.
    /// - `BodyError`: Error produced by the registered workflow body.
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `&WorkflowActivityId`.
    pub const fn id(&self) -> &WorkflowActivityId {
        &self.activity.id
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `run` (`WorkflowRunId`): Stable identity of the workflow run being inspected or changed.
    /// - `attempt` (`NonZeroU32`): Ordinal execution or delivery attempt being recorded.
    ///
    /// # Returns
    /// Type: `Effect<Result<A, E>, ActivityRunError<EngineError<R>, BodyError>, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn into_effect(
        self,
        run: WorkflowRunId,
        attempt: NonZeroU32,
    ) -> Effect<Result<A, E>, ActivityRunError<EngineError<R>, BodyError>, R>
    where
        R: HasWorkflowEngine,
    {
        let body = Arc::clone(&self.body);
        self.activity.run(run, attempt, move || body())
    }
}

/// A replayable composition that runs durable branches under an explicit bound.
pub struct DurableParallel;

#[derive(Debug)]
/// A branch or coordination failure in durable parallel execution.
///
/// # Type parameters
/// - `EngineError`: Error returned by the workflow engine.
/// - `BodyError`: Error produced by the registered workflow body.
pub enum DurableParallelError<EngineError, BodyError> {
    /// A branch failed during parallel or race coordination.
    Branch {
        /// Identity of the registered workflow activity. Type: `WorkflowActivityId`.
        activity: WorkflowActivityId,
        /// The underlying failure or provider cause. Type: `ActivityRunError<EngineError, BodyError>`.
        source: ActivityRunError<EngineError, BodyError>,
    },
}

impl DurableParallel {
    /// Execute every durable branch under the supplied retry policy.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Additional bound: `Send + 'static`.
    /// - `E`: Domain-error type. Additional bound: `Send + 'static`.
    /// - `BodyError`: Error produced by the registered workflow body. Additional bound: `Send + 'static`.
    /// - `R`: Environment type. Additional bound: `HasWorkflowEngine + HasTaskSpawner + Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `run` (`WorkflowRunId`): Stable identity of the workflow run being inspected or changed.
    /// - `concurrency` (`NonZeroUsize`): Positive bound on independently admitted work.
    /// - `policy` (`DurableRetryPolicy`): The caller-supplied behavior policy.
    /// - `branches` (`Vec<DurableBranch<A, E, BodyError, R>>`): The branches supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<BranchResults<A, E>, DurableRetryError<EngineError<R>, BodyError>, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn all_retry<A, E, BodyError, R>(
        storage: &crate::EffectConstruction<R, DurableRetryError<EngineError<R>, BodyError>>,
        execution: &crate::PreparedScopedExecution<DurableRetryError<EngineError<R>, BodyError>>,
        run: WorkflowRunId,
        concurrency: NonZeroUsize,
        policy: DurableRetryPolicy,
        branches: Vec<DurableBranch<A, E, BodyError, R>>,
    ) -> Effect<BranchResults<A, E>, DurableRetryError<EngineError<R>, BodyError>, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        BodyError: Send + 'static,
        R: HasWorkflowEngine + HasTaskSpawner + Send + Sync + 'static,
    {
        effect_for_each_concurrent! {
            storage: storage, execution: execution, concurrency: concurrency, values: branches,
            body: move |branch: &DurableBranch<A, E, BodyError, R>| {
                DurableRetry::run(run.clone(), branch.clone(), policy)
            },
        }
    }

    /// Run bounded branches through the user's task-spawning capability.
    /// Each terminal domain outcome is recorded by its activity before it is
    /// included in the aggregate. Failures of the engine/body remain typed.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Additional bound: `Send + 'static`.
    /// - `E`: Domain-error type. Additional bound: `Send + 'static`.
    /// - `BodyError`: Error produced by the registered workflow body. Additional bound: `Send + 'static`.
    /// - `R`: Environment type. Additional bound: `HasWorkflowEngine + HasTaskSpawner + Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `run` (`WorkflowRunId`): Stable identity of the workflow run being inspected or changed.
    /// - `attempt` (`NonZeroU32`): Ordinal execution or delivery attempt being recorded.
    /// - `concurrency` (`NonZeroUsize`): Positive bound on independently admitted work.
    /// - `branches` (`Vec<DurableBranch<A, E, BodyError, R>>`): The branches supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<BranchResults<A, E>, DurableParallelError<EngineError<R>, BodyError>, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn all<A, E, BodyError, R>(
        storage: &crate::EffectConstruction<R, DurableParallelError<EngineError<R>, BodyError>>,
        execution: &crate::PreparedScopedExecution<DurableParallelError<EngineError<R>, BodyError>>,
        run: WorkflowRunId,
        attempt: NonZeroU32,
        concurrency: NonZeroUsize,
        branches: Vec<DurableBranch<A, E, BodyError, R>>,
    ) -> Effect<BranchResults<A, E>, DurableParallelError<EngineError<R>, BodyError>, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        BodyError: Send + 'static,
        R: HasWorkflowEngine + HasTaskSpawner + Send + Sync + 'static,
    {
        effect_for_each_concurrent! {
            storage: storage, execution: execution, concurrency: concurrency, values: branches,
            body: move |branch: &DurableBranch<A, E, BodyError, R>| {
                let activity = branch.id().clone();
                effect_map_error! {
                    program: branch.clone()
                    .into_effect(run.clone(), attempt), map: move |source| DurableParallelError::Branch {
                        activity: activity.clone(),
                        source,
                    }, }
            },
        }
    }
}

#[derive(Debug)]
/// A branch or coordination failure in a durable race.
///
/// # Type parameters
/// - `EngineError`: Error returned by the workflow engine.
/// - `BodyError`: Error produced by the registered workflow body.
pub enum DurableRaceError<EngineError, BodyError> {
    /// A branch failed during parallel or race coordination.
    Branch {
        /// Identity of the registered workflow activity. Type: `WorkflowActivityId`.
        activity: WorkflowActivityId,
        /// The underlying failure or provider cause. Type: `ActivityRunError<EngineError, BodyError>`.
        source: ActivityRunError<EngineError, BodyError>,
    },
    /// The workflow engine rejected or could not complete the operation. Retains the `EngineError` detail.
    Engine(EngineError),
    /// The winning branch may have committed; its record could not be confirmed.
    UncertainWinner {
        /// Stable identity of the recorded workflow race. Type: `WorkflowRaceId`.
        race: WorkflowRaceId,
        /// The underlying failure or provider cause. Type: `EngineError`.
        source: EngineError,
    },
    /// The recorded winner differs from the value produced during replay.
    RecordedWinnerMismatch,
    /// The recorded race winner is absent from this definition.
    RecordedWinnerUnknown,
    /// The recorded attempt differs from the value produced during replay.
    RecordedAttemptMismatch,
    /// An owned input was already consumed.
    InputConsumed,
}

/// A replayable race whose winning branch is recorded for later reconstruction.
pub struct DurableRace;

impl DurableRace {
    /// Replays a recorded winner without restarting the losing branch. For a
    /// fresh race, each branch records its own result before selection and the
    /// winner is committed before it is reported to the caller.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Additional bound: `Send + 'static`.
    /// - `E`: Domain-error type. Additional bound: `Send + 'static`.
    /// - `BodyError`: Error produced by the registered workflow body. Additional bound: `Send + 'static`.
    /// - `R`: Environment type. Additional bound: `HasWorkflowEngine + HasTaskSpawner + Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `run` (`WorkflowRunId`): Stable identity of the workflow run being inspected or changed.
    /// - `race` (`WorkflowRaceId`): Stable identity or definition of the durable race.
    /// - `attempt` (`NonZeroU32`): Ordinal execution or delivery attempt being recorded.
    /// - `left` (`DurableBranch<A, E, BodyError, R>`): The left supplied to this operation.
    /// - `right` (`DurableBranch<A, E, BodyError, R>`): Right-hand operation composed with this one.
    ///
    /// # Returns
    /// Type: `Effect<Result<A, E>, DurableRaceError<EngineError<R>, BodyError>, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn first<A, E, BodyError, R>(
        storage: &crate::EffectConstruction<R, DurableRaceError<EngineError<R>, BodyError>>,
        execution: &crate::PreparedScopedExecution<DurableRaceError<EngineError<R>, BodyError>>,
        run: WorkflowRunId,
        race: WorkflowRaceId,
        attempt: NonZeroU32,
        left: DurableBranch<A, E, BodyError, R>,
        right: DurableBranch<A, E, BodyError, R>,
    ) -> Effect<Result<A, E>, DurableRaceError<EngineError<R>, BodyError>, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        BodyError: Send + 'static,
        R: HasWorkflowEngine + HasTaskSpawner + Send + Sync + 'static,
    {
        let left_id = left.id().clone();
        let right_id = right.id().clone();
        let left_program = effect_map! {
        program: effect_map_error! {
        program: left
        .into_effect(run.clone(), attempt), map: {
            let id = left_id.clone();
            move |source| DurableRaceError::Branch {
                activity: id.clone(),
                source,
            }
        }, }, map: {
            let id = left_id.clone();
            move |result| (id.clone(), result)
        }, };
        let right_program = effect_map! {
        program: effect_map_error! {
        program: right
        .into_effect(run.clone(), attempt), map: {
            let id = right_id.clone();
            move |source| DurableRaceError::Branch {
                activity: id.clone(),
                source,
            }
        }, }, map: {
            let id = right_id.clone();
            move |result| (id.clone(), result)
        }, };
        let selected_race = effect_race! {storage:storage,execution:execution,program:left_program.clone(),right:right_program.clone(),};
        let retain = effect! { retain_construction; storage: storage, };
        {
            let __dsl_program = service! { env: |env: &R| env.workflow_engine(), };
            effect! {
                let __dsl_program = __dsl_program.clone(); let left_id = left_id.clone(); let left_program = left_program.clone(); let selected_race=selected_race.clone(); let race = race.clone(); let right_id = right_id.clone(); let right_program = right_program.clone(); let run = run.clone(); let retain = retain.clone(); let engine = __dsl_program?; {
                let selected_race=selected_race.clone();
                let left = left_program.clone();
                let right = right_program.clone();
                let run = run.clone();
                let race = race.clone();
                let left_id = left_id.clone();
                let right_id = right_id.clone();
                {
                    let __dsl_program = effect_provide_some! {
                    program: effect_map_error! {
                    program: engine
                    .inspect_race(run.clone(), race.clone()), map: DurableRaceError::Engine, }, project: |_: &R| (), }; effect! {
                        let __dsl_program = __dsl_program.clone(); let engine = engine.clone(); let left = left.clone(); let selected_race=selected_race.clone(); let left_id = left_id.clone(); let race = race.clone(); let right = right.clone(); let right_id = right_id.clone(); let run = run.clone(); let retain = retain.clone(); let recorded = __dsl_program?; match recorded {
                        Some(recorded) if recorded.attempt != attempt => {
                            effect_try_sync! { once; body: { let __dsl_result = Err(DurableRaceError::RecordedAttemptMismatch); /* SchemaIssue retains prepared children; boxing would allocate. */ #[allow(clippy::result_large_err)] move || __dsl_result }, on_error: ::core::convert::identity, }
                        }
                        Some(recorded) if recorded.winner == left_id => {
                            effect_map! { program: left, map: |(_, result)| result, }
                        }
                        Some(recorded) if recorded.winner == right_id => {
                            effect_map! { program: right, map: |(_, result)| result, }
                        }
                        Some(_) => {
                            effect_try_sync! { once; body: { let __dsl_result = Err(DurableRaceError::RecordedWinnerUnknown); /* SchemaIssue retains prepared children; boxing would allocate. */ #[allow(clippy::result_large_err)] move || __dsl_result }, on_error: ::core::convert::identity, }
                        }
                        None => {
                            let engine = Arc::clone(&engine);
                            let run = run.clone();
                            let race = race.clone();
                            {
                                let __dsl_program = selected_race.clone(); effect! {
                                let __dsl_program = __dsl_program.clone(); let engine = engine.clone(); let race = race.clone(); let run = run.clone(); let retain = retain.clone(); let selected = retain?; let (winner , result) = __dsl_program.clone()?; {
                                    let record = RecordedRace {
                                        identity: race.clone(),
                                        winner,
                                        attempt,
                                    };
                                    let result = MetadataLock::new(Some(result));
                                    let race_on_error = race.clone();
                                    let expected = record.clone();
                                    {
                                        let recording = effect_provide_some! {
                                        program: effect_map_error! {
                                        program: engine
                                        .record_race(run.clone(), record), map: move |source| DurableRaceError::UncertainWinner {
                                            race: race_on_error.clone(),
                                            source,
                                        }, }, project: |_: &R| (), };
                                        recording.fold_exit_with_storage(&selected, move |outcome, _, _, finish| {
                                            let outcome = match outcome.into_failure() {
                                                Ok(stored) if stored == expected => result.with(Option::take)
                                                    .map_or(Exit::Fail(DurableRaceError::InputConsumed), Exit::Success),
                                                Ok(_) => Exit::Fail(DurableRaceError::RecordedWinnerMismatch),
                                                Err(failure) => failure,
                                            };
                                            runtime::finish(finish, outcome)
                                        })
                                    }
                                }? } }
                        }
                    }? } }
            }? }
        }
    }
}
