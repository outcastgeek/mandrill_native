use serde_json::json;
extern crate effect as fx;
#[path = "support/campaign_report.rs"]
mod campaign_report;
#[allow(dead_code)]
#[path = "support/scope_memory.rs"]
mod scope_memory;

use effect::workflow::{
    EncodedWorkflowOutcome, MemoryWorkflowEngine, WorkflowActivityId, WorkflowDefinitionId,
    WorkflowEngine, WorkflowEngineError, WorkflowHandle, WorkflowOutcomeKind, WorkflowRegistration,
    WorkflowRunId, WorkflowStatus, WorkflowVersion,
};
use effect::{Effect, Exit, JsonValue, KeyDomain, KeyNamespace, KeySegment, StableKey};
use futures_executor::block_on;
use std::num::NonZeroU32;
use std::sync::Arc;

struct CampaignDomain;
impl KeyDomain for CampaignDomain {
    const TAG: &'static str = "workflow-campaign";
}

struct RaceEnvironment {
    engine: Arc<MemoryWorkflowEngine>,
}

impl effect::workflow::HasWorkflowEngine for RaceEnvironment {
    type Engine = MemoryWorkflowEngine;

    fn workflow_engine(&self) -> Arc<Self::Engine> {
        Arc::clone(&self.engine)
    }
}

impl effect::HasTaskSpawner for RaceEnvironment {
    type Tasks = Self;

    fn task_spawner(&self) -> &Self::Tasks {
        self
    }
}

impl effect::TaskSpawner for RaceEnvironment {
    fn spawn(&self, task: effect::ScheduledTask) -> Result<(), effect::Defect> {
        std::thread::Builder::new()
            .spawn(move || block_on(task))
            .map(|_| ())
            .map_err(effect::Defect::from_io)
    }
}

#[test]
/// Verify durable races record before returning and replay without executing branches again.
fn durable_race_records_before_return_and_replays_without_rerunning_branches() -> Result<(), String>
{
    use effect::workflow::{DurableBranch, DurableRace, WorkflowRaceId};
    use std::num::NonZeroUsize;
    use std::sync::atomic::{AtomicUsize, Ordering};

    let namespace = KeyNamespace::<CampaignDomain>::new("durable-race")
        .map_err(|error| format!("{error:?}"))?;
    let run_id = WorkflowRunId::from_stable(key(&namespace, 0)?);
    let race_id = WorkflowRaceId::from_stable(key(&namespace, 1)?);
    let definition =
        WorkflowDefinitionId::new("durable-race").map_err(|error| format!("{error:?}"))?;
    let version = WorkflowVersion::new(NonZeroU32::MIN);
    let engine = Arc::new(MemoryWorkflowEngine::new());
    run(&engine.register(WorkflowRegistration {
        id: definition.clone(),
        version,
        compatibility: Arc::from(&b"v1"[..]),
    }))?
    .map_err(|error| format!("register: {error:?}"))?;
    run(&engine.start(
        WorkflowHandle {
            run: run_id.clone(),
            definition,
            version,
        },
        Arc::from(&b""[..]),
    ))?
    .map_err(|error| format!("start: {error:?}"))?;

    let size = NonZeroUsize::MIN.saturating_add(63);
    let calls = Arc::new(AtomicUsize::new(0));
    let branch = |index, value: &'static str| -> Result<_, String> {
        let activity = effect::activity_definition! {
            id: WorkflowActivityId::from_stable(key(&namespace, index)?),
            success: effect::json_string(),
            error: effect::json_string(),
            limits: effect::ParseLimits {
                bytes: size, nodes: size, depth: size, collection: size, issues: size,
            },
        };
        let calls = Arc::clone(&calls);
        Ok(DurableBranch::new(activity, move || {
            calls.fetch_add(1, Ordering::SeqCst);
            let body: Effect<Result<String, String>, (), RaceEnvironment> =
                effect::effect_sync! { body: move || Ok(value.to_owned()), };
            body
        }))
    };
    let left = branch(2, "left")?;
    let right = branch(3, "right")?;
    let left_id = left.id().clone();
    let right_id = right.id().clone();
    let scopes =
        scope_memory::ScopeMemory::prepare_parallel(4, 2).map_err(|error| error.to_string())?;
    let storage = scopes
        .construction(|error| {
            std::panic::resume_unwind(Box::new(format!("race capacity refused: {error}")))
        })
        .map_err(|error| error.to_string())?;
    let program = DurableRace::first(
        &storage,
        &scopes.execution,
        run_id.clone(),
        race_id.clone(),
        NonZeroU32::MIN,
        left,
        right,
    );
    let env = Arc::new(RaceEnvironment {
        engine: Arc::clone(&engine),
    });
    let execute = || {
        let frames = scopes
            .frames
            .try_clone()
            .map_err(|error| error.to_string())?;
        match block_on(program.clone().run_with_frames(Arc::clone(&env), frames)) {
            Exit::Success(Ok(value)) => Ok(value),
            other @ (Exit::Success(_)
            | Exit::Fail(_)
            | Exit::Die(_)
            | Exit::Interrupted
            | Exit::FinalizationFailed(_)) => Err(format!("race exit: {other:?}")),
        }
    };
    let winner = execute()?;
    let recorded = run(&engine.inspect_race(run_id, race_id))?
        .map_err(|error| format!("inspect race: {error:?}"))?
        .ok_or("race returned before its winner was recorded")?;
    assert_eq!(
        recorded.winner,
        if winner == "left" { left_id } else { right_id }
    );
    let first_run_calls = calls.load(Ordering::SeqCst);
    assert!(first_run_calls > 0);
    assert_eq!(execute()?, winner);
    assert_eq!(calls.load(Ordering::SeqCst), first_run_calls);
    Ok(())
}

/// Constructs a stable workflow identity from one unsigned segment.
fn key(
    namespace: &KeyNamespace<CampaignDomain>,
    segment: u64,
) -> Result<StableKey<CampaignDomain>, String> {
    StableKey::new(namespace, [KeySegment::Unsigned(segment)])
        .map_err(|error| format!("stable identity: {error:?}"))
}

/// Drives the workflow operation and keeps application errors distinct from fixture failures.
fn run<A: Send + 'static, E: Send + 'static>(
    program: &Effect<A, E>,
) -> Result<Result<A, E>, String> {
    match block_on(program.run(Arc::new(()))) {
        Exit::Success(value) => Ok(Ok(value)),
        Exit::Fail(error) => Ok(Err(error)),
        Exit::Die(defect) => Err(format!("workflow defect: {defect:?}")),
        Exit::Interrupted => Err("workflow interrupted".into()),
        Exit::FinalizationFailed(_) => Err("workflow finalization failed".into()),
    }
}

/// Looks up an unsigned workflow campaign setting by its configuration path.
fn number(config: &JsonValue, path: &[&str]) -> Result<u64, String> {
    path.iter()
        .try_fold(config, |value, field| {
            value
                .get(*field)
                .ok_or_else(|| format!("campaign field: {field}"))
        })?
        .as_u64()
        .ok_or_else(|| format!("campaign integer: {path:?}"))
}

/// Advances the seeded xorshift generator used to choose workflow operations.
const fn next(state: &mut u64) -> u64 {
    *state ^= *state << 13;
    *state ^= *state >> 7;
    *state ^= *state << 17;
    *state
}

/// Shared immutable parameters for running a seeded workflow history.
struct WorkflowSeedContext<'a> {
    namespace: &'a KeyNamespace<CampaignDomain>,
    definition: &'a WorkflowDefinitionId,
    version: WorkflowVersion,
    input: &'a Arc<[u8]>,
    outcome: &'a EncodedWorkflowOutcome,
    base_seed: u64,
    transitions: u64,
}

/// Shared engine and run parameters for one workflow history operation.
struct WorkflowStepContext<'a> {
    engine: &'a MemoryWorkflowEngine,
    namespace: &'a KeyNamespace<CampaignDomain>,
    handle: &'a WorkflowHandle,
    input: &'a Arc<[u8]>,
    outcome: &'a EncodedWorkflowOutcome,
}

/// Executes one seeded workflow history against the replay and transition model.
fn run_workflow_seed(
    ctx: &WorkflowSeedContext<'_>,
    seed: u64,
    operations: &mut [u64; 6],
) -> Result<(), String> {
    let WorkflowSeedContext {
        namespace,
        definition,
        version,
        input,
        outcome,
        base_seed,
        transitions,
    } = *ctx;
    let engine = MemoryWorkflowEngine::new();
    run(&engine.register(WorkflowRegistration {
        id: definition.clone(),
        version,
        compatibility: Arc::from(&b"campaign-compatible"[..]),
    }))?
    .map_err(|error| format!("register definition: {error:?}"))?;
    let handle = WorkflowHandle {
        run: WorkflowRunId::from_stable(key(namespace, seed)?),
        definition: definition.clone(),
        version,
    };
    let first = run(&engine.start(handle.clone(), Arc::clone(input)))?
        .map_err(|error| format!("start run: {error:?}"))?;
    assert_eq!(first.status, WorkflowStatus::Ready);
    let mut expected_status = WorkflowStatus::Ready;
    let mut activity_count = 0_usize;
    let mut generator = base_seed.wrapping_add(seed).max(1);
    let step_ctx = WorkflowStepContext {
        engine: &engine,
        namespace,
        handle: &handle,
        input,
        outcome,
    };

    for step in 0..transitions {
        step_workflow_operation(
            &step_ctx,
            step,
            next(&mut generator) % operations.len() as u64,
            &mut expected_status,
            &mut activity_count,
            operations,
        )?;
        let snapshot = run(&engine.inspect(handle.run.clone()))?
            .map_err(|error| format!("inspect run: {error:?}"))?
            .ok_or("run no longer present")?;
        assert_eq!(snapshot.status, expected_status);
        assert_eq!(snapshot.activities.len(), activity_count);
    }
    let completed = run(&engine.complete(handle.run.clone(), outcome.clone()))?
        .map_err(|error| format!("complete run: {error:?}"))?;
    assert_eq!(completed.status, WorkflowStatus::Completed(outcome.clone()));
    assert_eq!(completed.activities.len(), activity_count);
    let replay = run(&engine.complete(handle.run, outcome.clone()))?
        .map_err(|error| format!("completion replay: {error:?}"))?;
    assert_eq!(replay, completed);
    Ok(())
}

/// Applies one activity recording, replay, or conflict check against the workflow engine.
fn step_activity_operation(
    ctx: &WorkflowStepContext<'_>,
    step: u64,
    choice: u64,
    activity_count: &mut usize,
    operations: &mut [u64; 6],
) -> Result<(), String> {
    let WorkflowStepContext {
        engine,
        namespace,
        handle,
        input,
        outcome,
    } = *ctx;
    let activity = WorkflowActivityId::from_stable(key(namespace, step)?);
    match choice {
        3 => {
            let record = run(&engine.record_activity(
                handle.run.clone(),
                activity.clone(),
                NonZeroU32::MIN,
                Arc::clone(input),
                outcome.clone(),
            ))?
            .map_err(|error| format!("record activity: {error:?}"))?;
            assert_eq!(record.identity, activity);
            *activity_count += 1;
            operations[3] += 1;
        }
        4 => {
            let record = run(&engine.record_activity(
                handle.run.clone(),
                activity.clone(),
                NonZeroU32::MIN,
                Arc::clone(input),
                outcome.clone(),
            ))?
            .map_err(|error| format!("record activity: {error:?}"))?;
            let replay = run(&engine.record_activity(
                handle.run.clone(),
                activity,
                NonZeroU32::MIN,
                Arc::clone(input),
                outcome.clone(),
            ))?
            .map_err(|error| format!("activity replay: {error:?}"))?;
            assert_eq!(record, replay);
            *activity_count += 1;
            operations[4] += 1;
        }
        5 => {
            run(&engine.record_activity(
                handle.run.clone(),
                activity.clone(),
                NonZeroU32::MIN,
                Arc::clone(input),
                outcome.clone(),
            ))?
            .map_err(|error| format!("record activity: {error:?}"))?;
            let conflict = run(&engine.record_activity(
                handle.run.clone(),
                activity,
                NonZeroU32::MIN,
                Arc::from(&b"other"[..]),
                outcome.clone(),
            ))?;
            assert!(matches!(
                conflict,
                Err(WorkflowEngineError::ActivityConflict)
            ));
            *activity_count += 1;
            operations[5] += 1;
        }
        _ => return Err("operation outside configured set".into()),
    }
    Ok(())
}

/// Applies one workflow history operation and verifies the transition or replay invariant.
fn step_workflow_operation(
    ctx: &WorkflowStepContext<'_>,
    step: u64,
    choice: u64,
    expected_status: &mut WorkflowStatus,
    activity_count: &mut usize,
    operations: &mut [u64; 6],
) -> Result<(), String> {
    let WorkflowStepContext {
        engine,
        handle,
        input,
        ..
    } = *ctx;
    match choice {
        0 => {
            let next_status = match expected_status {
                WorkflowStatus::Ready => WorkflowStatus::Running,
                WorkflowStatus::Running => WorkflowStatus::Suspended,
                WorkflowStatus::Suspended => WorkflowStatus::Ready,
                WorkflowStatus::Completed(_)
                | WorkflowStatus::Cancelled
                | WorkflowStatus::Abandoned => {
                    return Err("terminal status before completion".into());
                }
            };
            let snapshot = run(&engine.transition(
                handle.run.clone(),
                run(&engine.inspect(handle.run.clone()))?
                    .map_err(|error| format!("inspect: {error:?}"))?
                    .ok_or("missing run")?
                    .checkpoint(),
                next_status.clone(),
            ))?
            .map_err(|error| format!("transition: {error:?}"))?;
            assert_eq!(snapshot.status, next_status);
            *expected_status = next_status;
            operations[0] += 1;
        }
        1 => {
            let replay = run(&engine.start(handle.clone(), Arc::clone(input)))?
                .map_err(|error| format!("start replay: {error:?}"))?;
            assert_eq!(replay.status, *expected_status);
            assert_eq!(replay.activities.len(), *activity_count);
            operations[1] += 1;
        }
        2 => {
            let conflict = run(&engine.start(handle.clone(), Arc::from(&b"other"[..])))?;
            assert!(matches!(conflict, Err(WorkflowEngineError::RunConflict)));
            operations[2] += 1;
        }
        3..=5 => step_activity_operation(ctx, step, choice, activity_count, operations)?,
        _ => return Err("operation outside configured set".into()),
    }
    Ok(())
}

#[test]
/// Verify configured workflow histories agree with replay and lifecycle transition models.
fn configured_workflow_histories_match_replay_and_transition_model() -> Result<(), String> {
    let configured = std::env::var_os("EFFECT_CAMPAIGN_CONFIG")
        .map(std::fs::read_to_string)
        .transpose()
        .map_err(|error| format!("campaign configuration: {error}"))?
        .unwrap_or_else(|| include_str!("feature_campaigns.json").to_owned());
    let config: JsonValue =
        serde_json::from_str(&configured).map_err(|error| format!("campaign JSON: {error}"))?;
    let seeds = number(&config, &["campaigns", "workflow", "seeds"])?;
    let transitions = number(&config, &["campaigns", "workflow", "transitions"])?;
    let base_seed = number(&config, &["seed"])?;
    let namespace = KeyNamespace::<CampaignDomain>::new("workflow")
        .map_err(|error| format!("namespace: {error:?}"))?;
    let definition =
        WorkflowDefinitionId::new("campaign").map_err(|error| format!("definition: {error:?}"))?;
    let version = WorkflowVersion::new(NonZeroU32::MIN);
    let input: Arc<[u8]> = Arc::from(&b"workflow-input"[..]);
    let outcome = EncodedWorkflowOutcome {
        kind: WorkflowOutcomeKind::Succeeded,
        payload: Arc::from(&b"workflow-output"[..]),
    };
    let mut operations = [0_u64; 6];

    let seed_ctx = WorkflowSeedContext {
        namespace: &namespace,
        definition: &definition,
        version,
        input: &input,
        outcome: &outcome,
        base_seed,
        transitions,
    };
    for seed in 0..seeds {
        run_workflow_seed(&seed_ctx, seed, &mut operations)?;
    }

    assert!(operations.iter().all(|count| *count > 0));
    campaign_report::completed(
        "workflow",
        &json!({
            "seeds": seeds,
            "transitions": transitions,
            "operations": operations,
        }),
    )?;
    Ok(())
}
