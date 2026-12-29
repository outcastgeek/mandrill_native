//! Regional `crates/effect::workflow` engine (`PreparedMemoryWorkflowEngine` +
//! `workflow!` / `activity!` / `WorkflowCompensation` + LIFO saga compensation
//! + deterministic replay idempotency + clean shutdown).

use crate::abi::MandrillStatus;
use crate::engines_a::{exact_payload_demand, prepare_engine_region};
use crate::engines_a_abi::MandrillWorkflowRunStatus;
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, map_defect_status, map_memory_status};
use crate::memory::{BASE_ALIGNMENT, run_frames_work_layout};
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner, status_name};
use core::fmt::Write as _;
use effect::memory::{Bytes, FramePool, Memory, MemoryError, PreparedMemory, RegionId, RunFrames};
use effect::workflow::{
    ActivityRunError, CompensationRunError, HasWorkflowEngine, PreparedMemoryWorkflowEngine,
    PreparedWorkflowCapacity, PreparedWorkflowError, TypedWorkflowDefinition, WorkflowActivityId,
    WorkflowCompensation, WorkflowCompensationId, WorkflowDefinitionId, WorkflowEngineError,
    WorkflowRunError, WorkflowRunId, WorkflowRunResult, WorkflowShutdownPolicy, WorkflowVersion,
};
use effect::{
    Effect, EffectConstruction, Exit, KeyDomain, KeyNamespace, KeySegment, LogLevel,
    PanicMessageOverflow, ParseLimits, PreparedCleanupConfig, PreparedCleanupPool,
    PreparedPanicConfig, PreparedPanicPool, PreparedScopeLimits, PreparedScopePool, StableKey,
    activity, activity_definition, effect, effect_for_each, effect_map, effect_provide_some,
    effect_scope, effect_sync, json_string, workflow,
};
use effect_tracing::SinkFieldValue;
use effect_server::partition_demand::{
    PartitionDemand, frame_pool_demand, layout_envelope, prepared_cleanup_pool_demand,
    prepared_panic_pool_demand, run_frames_demand,
};
use std::alloc::Layout;
use std::convert::Infallible;
use std::num::{NonZeroU32, NonZeroUsize};
use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};

const WF_REGION: RegionId = RegionId::named("mandrill.engines_a.workflow");
const MAX_WORKFLOW_STEPS: u32 = 64;
const MAX_WORKFLOW_HISTORY: u32 = 4096;
const WF_FRAME_BYTES: usize = 32_768;
const WF_SCOPE_COUNT: usize = 4;
const WF_SCOPE_LIMITS: PreparedScopeLimits = PreparedScopeLimits {
    finalizers: 8,
    segments: 4,
};
const WF_PANIC_CFG: PreparedPanicConfig = PreparedPanicConfig {
    slots: 32,
    bytes_per_message: Bytes::new(128),
    overflow: PanicMessageOverflow::Utf8Prefix,
};

struct WorkflowDomain;

impl KeyDomain for WorkflowDomain {
    const TAG: &'static str = "mandrill.engines_a.workflow";
}

struct WorkflowEnv(Arc<PreparedMemoryWorkflowEngine>);

impl HasWorkflowEngine for WorkflowEnv {
    type Engine = PreparedMemoryWorkflowEngine;

    fn workflow_engine(&self) -> Arc<Self::Engine> {
        Arc::clone(&self.0)
    }
}

#[derive(Debug)]
enum WorkflowBodyErr {
    Memory(MemoryError),
    Engine(PreparedWorkflowError),
    Codec,
    ActivityMismatch,
    Compensation,
}

impl WorkflowBodyErr {
    fn from_activity(err: ActivityRunError<PreparedWorkflowError, Infallible>) -> Self {
        match err {
            ActivityRunError::Engine(e) => Self::Engine(e),
            ActivityRunError::Body(never) => match never {},
            ActivityRunError::Codec(_) => Self::Codec,
            ActivityRunError::RecordedActivityMismatch | ActivityRunError::InputConsumed => {
                Self::ActivityMismatch
            }
        }
    }

    fn from_comp_activity(
        err: ActivityRunError<
            PreparedWorkflowError,
            CompensationRunError<PreparedWorkflowError, Infallible>,
        >,
    ) -> Self {
        match err {
            ActivityRunError::Engine(e) => Self::Engine(e),
            ActivityRunError::Body(comp_err) => match comp_err {
                CompensationRunError::Engine(e)
                | CompensationRunError::UncertainCompletion { source: e, .. } => Self::Engine(e),
                CompensationRunError::Body(never) => match never {},
                CompensationRunError::Codec(_) => Self::Codec,
                CompensationRunError::RecordedCompensationMismatch
                | CompensationRunError::InputConsumed => Self::Compensation,
            },
            ActivityRunError::Codec(_) => Self::Codec,
            ActivityRunError::RecordedActivityMismatch | ActivityRunError::InputConsumed => {
                Self::ActivityMismatch
            }
        }
    }
}

const fn map_engine_error(err: &WorkflowEngineError) -> MandrillStatus {
    match err {
        WorkflowEngineError::EngineShutdown => MandrillStatus::Closed,
        WorkflowEngineError::MissingRun => MandrillStatus::NotFound,
        WorkflowEngineError::InputConsumed => MandrillStatus::InternalDefect,
        WorkflowEngineError::DefinitionConflict
        | WorkflowEngineError::RunConflict
        | WorkflowEngineError::DefinitionMismatch
        | WorkflowEngineError::TerminalRun
        | WorkflowEngineError::ActivityConflict
        | WorkflowEngineError::ActivityAttemptConflict
        | WorkflowEngineError::SignalConflict
        | WorkflowEngineError::CompensationConflict
        | WorkflowEngineError::RaceConflict
        | WorkflowEngineError::RaceWinnerMissing
        | WorkflowEngineError::ChildConflict
        | WorkflowEngineError::ExecutionExhausted
        | WorkflowEngineError::StateConflict
        | WorkflowEngineError::InvalidTransition
        | WorkflowEngineError::MigrationConflict => MandrillStatus::Conflict,
    }
}

const fn map_prepared_wf_error(err: &PreparedWorkflowError) -> MandrillStatus {
    match err {
        PreparedWorkflowError::Engine(e) => map_engine_error(e),
        PreparedWorkflowError::Memory(m) => map_memory_status(*m),
    }
}

const fn map_body_error(err: &WorkflowBodyErr) -> MandrillStatus {
    match err {
        WorkflowBodyErr::Memory(m) => map_memory_status(*m),
        WorkflowBodyErr::Engine(e) => map_prepared_wf_error(e),
        WorkflowBodyErr::Codec => MandrillStatus::ProtocolError,
        WorkflowBodyErr::ActivityMismatch | WorkflowBodyErr::Compensation => {
            MandrillStatus::InternalDefect
        }
    }
}

const fn map_run_error(
    err: &WorkflowRunError<PreparedWorkflowError, WorkflowBodyErr>,
) -> MandrillStatus {
    match err {
        WorkflowRunError::Engine(e)
        | WorkflowRunError::Recovery { source: e, .. }
        | WorkflowRunError::UncertainCompletion { source: e, .. } => map_prepared_wf_error(e),
        WorkflowRunError::Body(b) => map_body_error(b),
        WorkflowRunError::Codec(_) => MandrillStatus::ProtocolError,
        WorkflowRunError::RecoveryTransitionMismatch { .. }
        | WorkflowRunError::StartedRunMismatch
        | WorkflowRunError::RunningTransitionMismatch
        | WorkflowRunError::RecordedCompletionMismatch
        | WorkflowRunError::InputConsumed
        | WorkflowRunError::UnregisteredSuspension => MandrillStatus::InternalDefect,
    }
}

const fn workflow_parse_limits() -> ParseLimits {
    let bytes = NonZeroUsize::MIN.saturating_add(16_383);
    let small = NonZeroUsize::MIN.saturating_add(1023);
    ParseLimits {
        bytes,
        depth: small,
        nodes: small,
        collection: small,
        issues: small,
    }
}

fn build_workflow_capacity(
    max_steps: u32,
    max_history: u32,
) -> BridgeResult<PreparedWorkflowCapacity> {
    if max_steps == 0 || max_steps > MAX_WORKFLOW_STEPS {
        return Err((
            MandrillStatus::InvalidConfig,
            "workflow max_steps must be in 1..=64",
        ));
    }
    if max_history == 0 || max_history > MAX_WORKFLOW_HISTORY {
        return Err((
            MandrillStatus::InvalidConfig,
            "workflow max_history must be in 1..=4096",
        ));
    }
    let steps = usize::try_from(max_steps)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, "invalid max_steps"))?;
    let runs = usize::try_from(max_history)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, "invalid max_history"))?;
    let activities = steps
        .checked_add(2)
        .ok_or((MandrillStatus::InvalidConfig, "workflow activities overflow"))?;
    let bytes_per_run = steps.get().saturating_add(4).saturating_mul(4096);
    Ok(PreparedWorkflowCapacity {
        definitions: NonZeroUsize::MIN.saturating_add(3),
        runs,
        activities_per_run: activities,
        children_per_run: NonZeroUsize::MIN,
        signals_per_run: NonZeroUsize::MIN,
        compensations_per_run: steps,
        races_per_run: NonZeroUsize::MIN,
        pages: NonZeroUsize::MIN.saturating_add(1),
        records_per_page: activities,
        bytes_per_identity: Bytes::new(256),
        bytes_per_payload: Bytes::new(4096),
        bytes_per_run: Bytes::new(bytes_per_run),
    })
}

fn compute_workflow_demand(
    cap: PreparedWorkflowCapacity,
) -> BridgeResult<(PartitionDemand, Layout)> {
    let map_mem = |e| (map_memory_status(e), "workflow regional storage calculation failed");
    let engine_payload = cap.storage_bytes().map_err(map_mem)?;
    let engine_allocs = cap
        .runs
        .get()
        .saturating_mul(5)
        .saturating_add(cap.pages.get())
        .saturating_add(64);
    let engine_demand =
        exact_payload_demand(engine_payload, engine_allocs, BASE_ALIGNMENT).map_err(map_mem)?;
    let base_layout = Layout::from_size_align(WF_FRAME_BYTES, BASE_ALIGNMENT)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid workflow frame layout"))?;
    let layout =
        layout_envelope(&[base_layout, run_frames_work_layout().map_err(map_mem)?])
            .map_err(map_mem)?;
    let scope_demand = WF_SCOPE_LIMITS
        .pool_demand::<WorkflowBodyErr>(WF_SCOPE_COUNT)
        .map_err(map_mem)?;
    let total = engine_demand
        .checked_add(frame_pool_demand(64, layout).map_err(map_mem)?)
        .and_then(|d| d.checked_add(frame_pool_demand(32, layout)?))
        .and_then(|d| d.checked_add(run_frames_demand(256, layout, 64, layout, 32, 16, 32, 8)?))
        .and_then(|d| d.checked_add(prepared_cleanup_pool_demand::<WorkflowBodyErr>(32, 16)?))
        .and_then(|d| d.checked_add(prepared_panic_pool_demand(WF_PANIC_CFG)?))
        .and_then(|d| {
            d.checked_add(exact_payload_demand(
                scope_demand.storage_payload,
                scope_demand.allocation_requests,
                BASE_ALIGNMENT,
            )?)
        })
        .map_err(map_mem)?;
    Ok((total, layout))
}

fn prepare_workflow_scopes(
    prepared: &PreparedMemory<'static>,
    layout: Layout,
) -> BridgeResult<(FramePool<'static>, PreparedScopePool<WorkflowBodyErr>, RunFrames)> {
    let recipes = prepared
        .frames(WF_REGION, 64, layout)
        .map_err(|e| (map_memory_status(e), "workflow recipe frames refused"))?;
    let callbacks = prepared
        .frames(WF_REGION, 32, layout)
        .map_err(|e| (map_memory_status(e), "workflow callback frames refused"))?;
    let run_frames = RunFrames::new(
        prepared
            .frames(WF_REGION, 256, layout)
            .map_err(|e| (map_memory_status(e), "workflow run work frames refused"))?,
        prepared
            .frames(WF_REGION, 64, layout)
            .map_err(|e| (map_memory_status(e), "workflow run cleanup frames refused"))?,
    )
    .and_then(|rf| rf.with_cancellation(prepared, WF_REGION, 32, 16))
    .and_then(|rf| {
        rf.with_child_cancellation_groups(
            prepared,
            WF_REGION,
            32,
            16,
            NonZeroUsize::MIN.saturating_add(7),
            NonZeroUsize::MIN.saturating_add(31),
        )
    })
    .map_err(|e| (map_memory_status(e), "workflow run cancellation pool refused"))?;
    let cleanup_pool = PreparedCleanupPool::<WorkflowBodyErr>::prepare(prepared, WF_REGION, 32, 16)
        .map_err(|e| (map_memory_status(e), "workflow cleanup pool refused"))?;
    let cleanup_frames = prepared
        .frames(
            WF_REGION,
            32,
            PreparedCleanupPool::<WorkflowBodyErr>::frame_layout(),
        )
        .map_err(|e| (map_memory_status(e), "workflow cleanup frames refused"))?;
    let panics = PreparedPanicPool::prepare(prepared, WF_REGION, WF_PANIC_CFG)
        .map_err(|e| (map_memory_status(e), "workflow panic pool refused"))?;
    let scopes = effect_scope! {
        prepare_pool;
        memory: prepared,
        metadata: WF_REGION,
        scopes: WF_SCOPE_COUNT,
        limits: WF_SCOPE_LIMITS,
        callbacks: callbacks,
        cleanup: PreparedCleanupConfig::new(cleanup_pool, cleanup_frames),
        panic_diagnostics: panics,
    }
    .map_err(|e| (map_memory_status(e), "workflow scope pool prepare refused"))?;
    Ok((recipes, scopes, run_frames))
}

fn make_activity_id(
    ns: &KeyNamespace<WorkflowDomain>,
    fallback: &StableKey<WorkflowDomain>,
    label: &str,
) -> WorkflowActivityId {
    let key = StableKey::new(ns, [KeySegment::Text(Arc::from(label))])
        .unwrap_or_else(|_| fallback.clone());
    WorkflowActivityId::from_stable(key)
}

fn make_comp_id(
    ns: &KeyNamespace<WorkflowDomain>,
    fallback: &StableKey<WorkflowDomain>,
    step: u32,
) -> WorkflowCompensationId {
    let key = StableKey::new(ns, [KeySegment::Unsigned(u64::from(step))])
        .unwrap_or_else(|_| fallback.clone());
    WorkflowCompensationId::from_stable(key)
}

fn build_lifo_compensation_effect(
    run_id: WorkflowRunId,
    completed_steps: &[u32],
    comp_ns: KeyNamespace<WorkflowDomain>,
    fallback: StableKey<WorkflowDomain>,
    limits: ParseLimits,
) -> Effect<
    Result<String, String>,
    CompensationRunError<PreparedWorkflowError, Infallible>,
    WorkflowEnv,
> {
    let mut rev_items: Vec<(u32, u32)> = Vec::with_capacity(completed_steps.len());
    for (idx, &step) in completed_steps.iter().rev().enumerate() {
        let order = u32::try_from(idx.saturating_add(1)).unwrap_or(u32::MAX);
        rev_items.push((order, step));
    }
    let step_fn = move |(order_raw, step): (u32, u32)| {
        let order = NonZeroU32::new(order_raw).unwrap_or(NonZeroU32::MIN);
        let comp = WorkflowCompensation {
            identity: make_comp_id(&comp_ns, &fallback, step),
            order,
            success: json_string(),
            error: json_string(),
            limits,
        };
        let body_fn = move |_cid: WorkflowCompensationId| {
            effect_sync! {
                body: move || {
                    let mut buf = StackFmt::<16>::new();
                    let _ = write!(buf, "{step}");
                    Ok::<String, String>(buf.as_str().to_owned())
                },
            }
        };
        workflow! {
            compensate;
            compensation: comp,
            run: run_id.clone(),
            body: body_fn,
        }
    };
    let batch = effect_for_each! {
        values: rev_items,
        body: step_fn,
    };
    effect_map! {
        program: batch,
        map: |results: Vec<Result<String, String>>| {
            let mut joined = String::new();
            for (idx, item) in results.into_iter().enumerate() {
                if idx > 0 {
                    joined.push(',');
                }
                match item {
                    Ok(s) | Err(s) => joined.push_str(&s),
                }
            }
            Ok(joined)
        },
    }
}

struct SagaRunSpec {
    run_id: WorkflowRunId,
    total_steps: u32,
    fail_step: u32,
    limits: ParseLimits,
    exec_counter: Arc<AtomicU32>,
    construction: EffectConstruction<WorkflowEnv, WorkflowBodyErr>,
    scopes: PreparedScopePool<WorkflowBodyErr>,
}

/// Outcome of one `mandrill_workflow_run` invocation.
pub struct WorkflowRunOutcome {
    pub(crate) status: MandrillWorkflowRunStatus,
    pub(crate) exec_count: u32,
    pub(crate) result: String,
}

/// Owned regional `PreparedMemoryWorkflowEngine` + prepared scope/recipe storage.
///
/// Field declaration order guarantees every regional pool drops BEFORE `_memory`.
pub struct WorkflowHandle {
    engine: Arc<PreparedMemoryWorkflowEngine>,
    recipes: FramePool<'static>,
    scopes: PreparedScopePool<WorkflowBodyErr>,
    run_frames: RunFrames,
    run_ns: KeyNamespace<WorkflowDomain>,
    act_ns: KeyNamespace<WorkflowDomain>,
    comp_ns: KeyNamespace<WorkflowDomain>,
    fallback_key: StableKey<WorkflowDomain>,
    def_id: WorkflowDefinitionId,
    max_steps: u32,
    reserved_bytes: u64,
    _memory: Memory<'static>,
}

impl WorkflowHandle {
    /// Prepare a regional `PreparedMemoryWorkflowEngine` and its durable scope backing.
    pub(crate) fn create(
        alloc: effect::memory::RegionAllocator<'static>,
        max_steps: u32,
        max_history: u32,
    ) -> BridgeResult<Self> {
        let cap = build_workflow_capacity(max_steps, max_history)?;
        let (total, layout) = compute_workflow_demand(cap)?;
        let prepared = prepare_engine_region(
            alloc,
            WF_REGION,
            total,
            "workflow region preparation refused",
        )?;
        let reserved_bytes = u64::try_from(prepared.report().reserved.get()).unwrap_or(u64::MAX);
        let engine = workflow! {
            prepare_engine;
            memory: &prepared,
            region: WF_REGION,
            capacity: cap,
        }
        .map_err(|e| (map_memory_status(e), "PreparedMemoryWorkflowEngine prepare refused"))?;
        let (recipes, scopes, run_frames) = prepare_workflow_scopes(&prepared, layout)?;
        let run_ns = KeyNamespace::<WorkflowDomain>::new("runs")
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid workflow run namespace"))?;
        let act_ns = KeyNamespace::<WorkflowDomain>::new("activities")
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid workflow act namespace"))?;
        let comp_ns = KeyNamespace::<WorkflowDomain>::new("compensations")
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid workflow comp namespace"))?;
        let fallback_key = StableKey::new(&act_ns, [KeySegment::Unsigned(0)])
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid workflow fallback key"))?;
        let def_id = WorkflowDefinitionId::new("mandrill.engines_a.saga")
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid workflow definition id"))?;
        Ok(Self {
            engine: Arc::new(engine),
            recipes,
            scopes,
            run_frames,
            run_ns,
            act_ns,
            comp_ns,
            fallback_key,
            def_id,
            max_steps,
            reserved_bytes,
            _memory: prepared.seal(),
        })
    }

    #[must_use]
    pub(crate) const fn reserved_bytes(&self) -> u64 {
        self.reserved_bytes
    }

    /// Deterministically interrupt and shut down the workflow engine before release.
    pub(crate) fn shutdown(&self) {
        let _ = self.engine.shutdown(WorkflowShutdownPolicy::ForceInterrupt);
    }

    /// Execute or idempotently replay a multi-step durable workflow with LIFO compensation on `fail_step`.
    pub(crate) fn run(
        &self,
        rt: &MandrillRuntimeInner,
        run_id_str: &str,
        payload_str: &str,
        fail_step: u32,
    ) -> BridgeResult<WorkflowRunOutcome> {
        if run_id_str.trim().is_empty() {
            return Err((MandrillStatus::InvalidArg, "workflow run_id must be non-empty"));
        }
        if fail_step > self.max_steps {
            return Err((
                MandrillStatus::InvalidArg,
                "workflow fail_step exceeds max_steps",
            ));
        }
        let total_steps = if fail_step > 0 {
            fail_step
        } else {
            self.max_steps.min(2)
        };
        let run_key = StableKey::new(&self.run_ns, [KeySegment::Text(Arc::from(run_id_str))])
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid workflow run_id key"))?;
        let run_id = WorkflowRunId::from_stable(run_key);
        let exec_counter = Arc::new(AtomicU32::new(0));
        let construction = effect! {
            construction;
            pool: &self.recipes,
            on_capacity: WorkflowBodyErr::Memory,
        }
        .map_err(|e| (map_memory_status(e), "workflow construction pool refused"))?;
        let scopes = self
            .scopes
            .try_clone()
            .map_err(|e| (map_memory_status(e), "workflow scope pool clone refused"))?;
        let definition = self.build_definition(SagaRunSpec {
            run_id: run_id.clone(),
            total_steps,
            fail_step,
            limits: workflow_parse_limits(),
            exec_counter: Arc::clone(&exec_counter),
            construction,
            scopes,
        });
        let wf_env = Arc::new(WorkflowEnv(Arc::clone(&self.engine)));
        let run_eff = workflow! {
            run;
            workflow: definition,
            run: run_id,
            input: payload_str.to_owned(),
        };
        let eff = effect_provide_some! {
            shared;
            program: run_eff,
            project: move |_: &MandrillRuntimeEnv| Arc::clone(&wf_env),
        };
        let run_frames = self
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "workflow run_frames clone refused"))?;
        let exit = rt.env.block_on_with_frames(&eff, run_frames);
        let run_result = decode_workflow_exit(&rt.env, fail_step, exit)?;
        let (status, result) = classify_run_result(run_result);
        if matches!(
            status,
            MandrillWorkflowRunStatus::CompletedErr | MandrillWorkflowRunStatus::Abandoned
        ) {
            observe_workflow_uncertain(&rt.env, fail_step, "compensated_or_abandoned");
        }
        Ok(WorkflowRunOutcome {
            status,
            exec_count: exec_counter.load(Ordering::Relaxed),
            result,
        })
    }

    fn build_definition(
        &self,
        spec: SagaRunSpec,
    ) -> TypedWorkflowDefinition<String, String, String, WorkflowBodyErr, WorkflowEnv> {
        let act_ns = self.act_ns.clone();
        let comp_ns = self.comp_ns.clone();
        let fallback = self.fallback_key.clone();
        let run_id = spec.run_id;
        let total_steps = spec.total_steps;
        let fail_step = spec.fail_step;
        let limits = spec.limits;
        let exec_counter = spec.exec_counter;
        workflow! {
            name: self.def_id.clone(),
            version: WorkflowVersion::new(NonZeroU32::MIN),
            payload: json_string(),
            success: json_string(),
            error: json_string(),
            compatibility: Arc::from(&b"mandrill-saga-v1"[..]),
            limits: limits,
            storage: spec.construction,
            scopes: spec.scopes,
            run: |input: String| {
                let act_ns = act_ns.clone();
                let comp_ns = comp_ns.clone();
                let fallback = fallback.clone();
                let run_id = run_id.clone();
                let exec_counter = Arc::clone(&exec_counter);
                let mut completed_steps = [0_u32; MAX_WORKFLOW_STEPS as usize];
                let mut completed_len = 0_usize;
                let mut current = input;
                let mut failed_at: Option<u32> = None;
                for step in 1..=total_steps {
                    let step_durable = build_step_activity_inner(&StepActivityArgs {
                        act_ns: &act_ns,
                        fallback: &fallback,
                        run_id: &run_id,
                        step,
                        fail_step,
                        prev: &current,
                        limits,
                        exec_counter: &exec_counter,
                    });
                    match step_durable? {
                        Ok(next_val) => {
                            current = next_val;
                            if let Some(slot) = completed_steps.get_mut(completed_len) {
                                *slot = step;
                                completed_len += 1;
                            }
                        }
                        Err(_) => {
                            failed_at = Some(step);
                            break;
                        }
                    }
                }
                if let Some(failed_step) = failed_at {
                    let comp_durable = build_rollback_activity(
                        &act_ns,
                        &comp_ns,
                        &fallback,
                        &run_id,
                        completed_steps,
                        completed_len,
                        limits,
                    );
                    let comp_summary = match comp_durable? {
                        Ok(s) | Err(s) => s,
                    };
                    let mut err_msg =
                        String::with_capacity(32_usize.saturating_add(comp_summary.len()));
                    let _ = write!(
                        err_msg,
                        "failed:step={failed_step};compensated={comp_summary}"
                    );
                    return Err(err_msg);
                }
                Ok(current)
            },
        }
    }
}

fn observe_workflow_uncertain(env: &MandrillRuntimeEnv, fail_step: u32, status: &'static str) {
    env.otel_emit_borrowed(
        LogLevel::Warn,
        "effect::workflow",
        "workflow.activity.uncertain",
        &[
            ("fail_step", SinkFieldValue::I64(i64::from(fail_step))),
            ("status", SinkFieldValue::Str(status)),
        ],
    );
}

fn decode_workflow_exit(
    env: &MandrillRuntimeEnv,
    fail_step: u32,
    exit: Exit<
        WorkflowRunResult<String, String>,
        WorkflowRunError<PreparedWorkflowError, WorkflowBodyErr>,
    >,
) -> BridgeResult<WorkflowRunResult<String, String>> {
    match exit {
        Exit::Success(res) => Ok(res),
        Exit::Fail(err) => {
            let st = map_run_error(&err);
            if matches!(
                err,
                WorkflowRunError::UncertainCompletion { .. }
                    | WorkflowRunError::Recovery { .. }
                    | WorkflowRunError::Body(
                        WorkflowBodyErr::Compensation | WorkflowBodyErr::ActivityMismatch
                    )
            ) {
                observe_workflow_uncertain(env, fail_step, status_name(st));
            }
            Err((st, "workflow run failed"))
        }
        Exit::Interrupted => Err((MandrillStatus::Cancelled, "workflow run cancelled")),
        Exit::Die(d) => Err((map_defect_status(&d), "workflow run defect")),
        Exit::FinalizationFailed(_) => {
            Err((MandrillStatus::InternalDefect, "workflow run finalization failed"))
        }
    }
}

fn classify_run_result(res: WorkflowRunResult<String, String>) -> (MandrillWorkflowRunStatus, String) {
    match res {
        WorkflowRunResult::Completed(Ok(s)) => (MandrillWorkflowRunStatus::CompletedOk, s),
        WorkflowRunResult::Completed(Err(s)) => (MandrillWorkflowRunStatus::CompletedErr, s),
        WorkflowRunResult::Suspended => (MandrillWorkflowRunStatus::Suspended, String::new()),
        WorkflowRunResult::Cancelled => (MandrillWorkflowRunStatus::Cancelled, String::new()),
        WorkflowRunResult::Busy => (MandrillWorkflowRunStatus::Busy, String::new()),
        WorkflowRunResult::Ready => (MandrillWorkflowRunStatus::Ready, String::new()),
        WorkflowRunResult::Abandoned => (MandrillWorkflowRunStatus::Abandoned, String::new()),
    }
}

struct StepActivityArgs<'a> {
    act_ns: &'a KeyNamespace<WorkflowDomain>,
    fallback: &'a StableKey<WorkflowDomain>,
    run_id: &'a WorkflowRunId,
    step: u32,
    fail_step: u32,
    prev: &'a str,
    limits: ParseLimits,
    exec_counter: &'a Arc<AtomicU32>,
}

fn build_step_activity_inner(
    args: &StepActivityArgs<'_>,
) -> effect::workflow::Durable<Result<String, String>, WorkflowBodyErr, WorkflowEnv> {
    let mut id_buf = StackFmt::<32>::new();
    let _ = write!(id_buf, "step-{}", args.step);
    let act_def = activity_definition! {
        id: make_activity_id(args.act_ns, args.fallback, id_buf.as_str()),
        success: json_string(),
        error: json_string(),
        limits: args.limits,
    };
    let prev = args.prev.to_owned();
    let counter = Arc::clone(args.exec_counter);
    let step = args.step;
    let fail_step = args.fail_step;
    let body_fn = move || {
        let prev = prev.clone();
        let counter = Arc::clone(&counter);
        effect_sync! {
            body: move || {
                counter.fetch_add(1, Ordering::Relaxed);
                if fail_step == step {
                    let mut err_buf = StackFmt::<32>::new();
                    let _ = write!(err_buf, "step-{step}-failed");
                    Err(err_buf.as_str().to_owned())
                } else {
                    let mut out = String::with_capacity(prev.len().saturating_add(16));
                    let _ = write!(out, "{prev}:s{step}");
                    Ok(out)
                }
            },
        }
    };
    workflow! {
        map_error;
        program: activity! {
            description: act_def,
            run: args.run_id.clone(),
            attempt: NonZeroU32::MIN,
            body: body_fn,
        },
        map: WorkflowBodyErr::from_activity,
    }
}

fn build_rollback_activity(
    act_ns: &KeyNamespace<WorkflowDomain>,
    comp_ns: &KeyNamespace<WorkflowDomain>,
    fallback: &StableKey<WorkflowDomain>,
    run_id: &WorkflowRunId,
    completed_steps: [u32; MAX_WORKFLOW_STEPS as usize],
    completed_len: usize,
    limits: ParseLimits,
) -> effect::workflow::Durable<Result<String, String>, WorkflowBodyErr, WorkflowEnv> {
    let comp_act_def = activity_definition! {
        id: make_activity_id(act_ns, fallback, "compensate-lifo"),
        success: json_string(),
        error: json_string(),
        limits: limits,
    };
    let comp_run = run_id.clone();
    let comp_ns_inner = comp_ns.clone();
    let fallback_inner = fallback.clone();
    let comp_body_fn = move || {
        let slice = completed_steps.get(..completed_len).unwrap_or(&[]);
        build_lifo_compensation_effect(
            comp_run.clone(),
            slice,
            comp_ns_inner.clone(),
            fallback_inner.clone(),
            limits,
        )
    };
    workflow! {
        map_error;
        program: activity! {
            description: comp_act_def,
            run: run_id.clone(),
            attempt: NonZeroU32::MIN,
            body: comp_body_fn,
        },
        map: WorkflowBodyErr::from_comp_activity,
    }
}
