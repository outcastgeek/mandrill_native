//! Real `effect::{request_resolver, schedule, service, job}` workflows:
//! - `schedule_eval`: `schedule!` macro + `Schedule::step` + `ScheduleDecision`
//! - `resolver_batch_dedup`: `PreparedResolverIndex` + `request_resolver!` + `effect_scope!` + `service!`
//! - `service_job_exec`: `service!`, `effect_try_blocking!`, and `effect_try_cpu!`

use crate::abi::MandrillStatus;
use crate::engines_b::{exact_region_demand, prepare_engine_region};
use crate::engines_b_abi::MandrillServiceJobMode;
use crate::ffi::{BridgeResult, RegionalVec, map_memory_status};
use crate::memory::{BASE_ALIGNMENT, run_frames_work_layout};
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use crate::tokio_ops::{await_with_prepared_timeout, map_clock_err};
use effect::memory::{Bytes, PreparedMemory, RegionAllocator, RegionId, RunFrames};
use effect::{
    Cancellation, Defect, Effect, EffectConstruction, EffectEnvironment, Exit, HasRequestScope,
    KeyDomain, KeyNamespace, KeySegment, PanicMessageOverflow, PreparedCleanupConfig,
    PreparedCleanupPool, PreparedPanicConfig, PreparedPanicPool, PreparedResolverCapacity,
    PreparedResolverIndex, PreparedScopeAdmissionError, PreparedScopeLimits, PreparedScopePool,
    Request, RequestGroup, RequestKey, RequestResolverError, RequestScope, Schedule,
    ScheduleDecision, StableKey, effect, effect_fail, effect_scope, effect_sync,
    effect_try_blocking, effect_try_cpu, effect_try_future, request_resolver, schedule, service,
};
use effect_server::partition_demand::{
    frame_pool_demand, layout_envelope, prepared_cleanup_pool_demand, prepared_panic_pool_demand,
    run_frames_demand,
};
use effect_tokio::TokioTasks;
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::time::Duration;

const RESOLVER_REGION: RegionId = RegionId::named("mandrill.engines_b.resolver");
const MAX_BATCH_KEYS: usize = 256;
const MAX_KEY_LEN: usize = 4_096;
const RESOLVER_SCOPE_LIMITS: PreparedScopeLimits = PreparedScopeLimits {
    finalizers: 8,
    segments: 4,
};
const RESOLVER_PANIC_CFG: PreparedPanicConfig = PreparedPanicConfig {
    slots: 16,
    bytes_per_message: Bytes::new(128),
    overflow: PanicMessageOverflow::Utf8Prefix,
};

struct MandrillResolverDomain;

impl KeyDomain for MandrillResolverDomain {
    const TAG: &'static str = "mandrill.resolver";
}

#[derive(EffectEnvironment)]
#[effect_environment(
    cancellation = cancellation,
    task_spawner(provider = TokioTasks, get = &self.inner.tasks),
)]
struct ResolverEnv {
    cancellation: Cancellation,
    inner: Arc<MandrillRuntimeEnv>,
    request_scope: RequestScope,
    recorded: Arc<RegionalVec<Vec<u8>>>,
}

impl HasRequestScope for ResolverEnv {
    fn request_scope(&self) -> &RequestScope {
        &self.request_scope
    }
}

/// Evaluate one retry/backoff step strictly via `schedule!` + `Schedule::step`.
///
/// Allows `attempt < max_attempts` with exponential delay `base_delay_ms * 2^attempt`
/// (fail-closed on overflow) and stops when `attempt >= max_attempts`.
pub fn schedule_eval(
    attempt: u32,
    max_attempts: u32,
    base_delay_ms: u64,
) -> BridgeResult<(bool, u64)> {
    let policy: Schedule<u32, u32> = schedule! {
        state: (attempt, max_attempts, base_delay_ms),
        step: |state, _input, _elapsed, _sample| {
            let (cur, max, base_ms) = *state;
            if cur >= max {
                Ok((cur, None))
            } else {
                let factor = 1_u64
                    .checked_shl(cur)
                    .ok_or_else(|| Defect::new("schedule backoff shift overflow"))?;
                let delay_ms = base_ms
                    .checked_mul(factor)
                    .ok_or_else(|| Defect::new("schedule backoff delay overflow"))?;
                let next_attempt = cur.saturating_add(1);
                Ok((
                    cur,
                    Some((Duration::from_millis(delay_ms), (next_attempt, max, base_ms))),
                ))
            }
        },
    };
    match policy.step(&attempt, Duration::ZERO, None) {
        ScheduleDecision::Continue { delay, .. } => {
            let ms = u64::try_from(delay.as_millis())
                .map_err(|_| (MandrillStatus::InvalidArg, "schedule delay_ms overflow"))?;
            Ok((true, ms))
        }
        ScheduleDecision::Stop(_) => Ok((false, 0)),
        ScheduleDecision::Invalid(_) => {
            Err((MandrillStatus::InvalidArg, "schedule backoff arithmetic overflow"))
        }
    }
}

fn unpack_keys(packed: &[u8]) -> BridgeResult<Vec<Vec<u8>>> {
    let Some((head, _)) = packed.split_first_chunk::<4>() else {
        return Err((MandrillStatus::InvalidArg, "keys_packed missing u32 count header"));
    };
    let count = usize::try_from(u32::from_le_bytes(*head))
        .map_err(|_| (MandrillStatus::InvalidArg, "keys_packed count overflow"))?;
    if count > MAX_BATCH_KEYS {
        return Err((MandrillStatus::InvalidConfig, "resolver batch exceeds 256 keys"));
    }
    let mut cursor = 4_usize;
    let mut keys = Vec::with_capacity(count);
    for _ in 0..count {
        let len_end = cursor
            .checked_add(4)
            .ok_or((MandrillStatus::InvalidArg, "keys_packed length offset overflow"))?;
        let len_slice = packed
            .get(cursor..len_end)
            .ok_or((MandrillStatus::InvalidArg, "keys_packed truncated entry length"))?;
        let len_arr: [u8; 4] = len_slice
            .try_into()
            .map_err(|_| (MandrillStatus::InvalidArg, "keys_packed truncated entry length"))?;
        let key_len = usize::try_from(u32::from_le_bytes(len_arr))
            .map_err(|_| (MandrillStatus::InvalidArg, "keys_packed entry length overflow"))?;
        if key_len > MAX_KEY_LEN {
            return Err((MandrillStatus::InvalidArg, "resolver key exceeds 4096 bytes"));
        }
        let data_end = len_end
            .checked_add(key_len)
            .ok_or((MandrillStatus::InvalidArg, "keys_packed data offset overflow"))?;
        let data = packed
            .get(len_end..data_end)
            .ok_or((MandrillStatus::InvalidArg, "keys_packed truncated key bytes"))?;
        keys.push(data.to_vec());
        cursor = data_end;
    }
    if cursor != packed.len() {
        return Err((MandrillStatus::InvalidArg, "keys_packed has trailing bytes"));
    }
    Ok(keys)
}

fn pack_keys(keys: &[Vec<u8>]) -> BridgeResult<Vec<u8>> {
    let count = u32::try_from(keys.len())
        .map_err(|_| (MandrillStatus::InternalDefect, "packed key count overflow"))?;
    let mut out = Vec::new();
    out.extend_from_slice(&count.to_le_bytes());
    for key in keys {
        let len = u32::try_from(key.len())
            .map_err(|_| (MandrillStatus::InternalDefect, "packed key length overflow"))?;
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(key);
    }
    Ok(out)
}

struct ResolverScopeParts {
    index: PreparedResolverIndex<Vec<u8>, Vec<u8>, MandrillStatus>,
    construction: EffectConstruction<ResolverEnv, RequestResolverError<MandrillStatus>>,
    scope_pool: PreparedScopePool<RequestResolverError<MandrillStatus>>,
    run_frames: RunFrames,
}

fn prepare_resolver_memory_and_parts(
    alloc: effect::memory::RegionAllocator<'static>,
    count: usize,
    max_key_bytes: usize,
) -> BridgeResult<(PreparedMemory<'static>, ResolverScopeParts)> {
    let map_mem = |e| (map_memory_status(e), "resolver regional preparation refused");
    let cap = PreparedResolverCapacity {
        pending: count.max(1),
        invocations: 2,
        requests_per_batch: count.max(1),
        key_bytes: max_key_bytes,
        group_bytes: 128,
        retained_values: count.saturating_mul(2).max(4),
        cleanup_copies: count.saturating_mul(4).max(16),
        cleanup_retained: 4,
        child_cancellation_listeners: 4,
    };
    let resolver_payload =
        PreparedResolverIndex::<Vec<u8>, Vec<u8>, MandrillStatus>::storage_bytes(cap)
            .map_err(map_mem)?;
    let base_layout = Layout::from_size_align(8_192, BASE_ALIGNMENT)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid resolver frame layout"))?;
    let layout =
        layout_envelope(&[base_layout, run_frames_work_layout().map_err(map_mem)?]).map_err(map_mem)?;
    let scope_demand = RESOLVER_SCOPE_LIMITS
        .pool_demand::<RequestResolverError<MandrillStatus>>(2)
        .map_err(map_mem)?;
    let resolver_allocs = 32_usize.saturating_add(count.saturating_mul(4));
    let total_demand = exact_region_demand(resolver_payload, resolver_allocs, BASE_ALIGNMENT)
        .and_then(|d| d.checked_add(frame_pool_demand(32, layout)?))
        .and_then(|d| d.checked_add(frame_pool_demand(32, layout)?))
        .and_then(|d| d.checked_add(run_frames_demand(64, layout, 16, layout, 16, 16, 16, 4)?))
        .and_then(|d| {
            d.checked_add(prepared_cleanup_pool_demand::<
                RequestResolverError<MandrillStatus>,
            >(16, 8)?)
        })
        .and_then(|d| d.checked_add(prepared_panic_pool_demand(RESOLVER_PANIC_CFG)?))
        .and_then(|d| {
            d.checked_add(exact_region_demand(
                scope_demand.storage_payload,
                scope_demand.allocation_requests,
                BASE_ALIGNMENT,
            )?)
        })
        .map_err(map_mem)?;
    let mem = prepare_engine_region(alloc, RESOLVER_REGION, total_demand)?;
    let parts = prepare_resolver_parts(&mem, cap, layout)?;
    Ok((mem, parts))
}

fn prepare_resolver_parts(
    mem: &PreparedMemory<'static>,
    cap: PreparedResolverCapacity,
    layout: Layout,
) -> BridgeResult<ResolverScopeParts> {
    let map_mem = |e| (map_memory_status(e), "resolver scope parts preparation refused");
    let index = PreparedResolverIndex::prepare(mem, RESOLVER_REGION, cap).map_err(map_mem)?;
    let recipes = mem.frames(RESOLVER_REGION, 32, layout).map_err(map_mem)?;
    let run_frames = RunFrames::new(
        mem.frames(RESOLVER_REGION, 64, layout).map_err(map_mem)?,
        mem.frames(RESOLVER_REGION, 16, layout).map_err(map_mem)?,
    )
    .and_then(|rf| rf.with_cancellation(mem, RESOLVER_REGION, 16, 16))
    .and_then(|rf| {
        rf.with_child_cancellation_groups(
            mem,
            RESOLVER_REGION,
            16,
            16,
            NonZeroUsize::MIN.saturating_add(3),
            NonZeroUsize::MIN.saturating_add(15),
        )
    })
    .map_err(map_mem)?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<RequestResolverError<MandrillStatus>>::prepare(
            mem,
            RESOLVER_REGION,
            16,
            8,
        )
        .map_err(map_mem)?,
        mem.frames(
            RESOLVER_REGION,
            16,
            PreparedCleanupPool::<RequestResolverError<MandrillStatus>>::frame_layout(),
        )
        .map_err(map_mem)?,
    );
    let panics =
        PreparedPanicPool::prepare(mem, RESOLVER_REGION, RESOLVER_PANIC_CFG).map_err(map_mem)?;
    let scope_pool = effect_scope! {
        prepare_pool;
        memory: mem,
        metadata: RESOLVER_REGION,
        scopes: 2,
        limits: RESOLVER_SCOPE_LIMITS,
        callbacks: mem.frames(RESOLVER_REGION, 32, layout).map_err(map_mem)?,
        cleanup: cleanup,
        panic_diagnostics: panics,
    }
    .map_err(map_mem)?;
    let construction = effect! {
        construction;
        pool: &recipes,
        on_capacity: RequestResolverError::Memory,
    }
    .map_err(map_mem)?;
    Ok(ResolverScopeParts {
        index,
        construction,
        scope_pool,
        run_frames,
    })
}

const fn map_scope_admission_err(err: &PreparedScopeAdmissionError) -> MandrillStatus {
    match err {
        PreparedScopeAdmissionError::Memory(m) => map_memory_status(*m),
        PreparedScopeAdmissionError::Defect(_) => MandrillStatus::InternalDefect,
    }
}

struct DedupProgramArgs {
    construction: EffectConstruction<ResolverEnv, RequestResolverError<MandrillStatus>>,
    index: PreparedResolverIndex<Vec<u8>, Vec<u8>, MandrillStatus>,
    requests: Vec<Request<Vec<u8>, Vec<u8>, MandrillStatus>>,
    resolver_env: Arc<ResolverEnv>,
    frames_init: RunFrames,
    frames_resolve: RunFrames,
    record_alloc: RegionAllocator<'static>,
    record_cap: usize,
}

fn unwrap_resolver_exit<T>(
    exit: Exit<T, RequestResolverError<MandrillStatus>>,
) -> Result<T, RequestResolverError<MandrillStatus>> {
    match exit {
        Exit::Success(val) => Ok(val),
        Exit::Fail(err) => Err(err),
        Exit::Interrupted => Err(RequestResolverError::Closed),
        Exit::Die(_) | Exit::FinalizationFailed(_) => Err(RequestResolverError::Uncompleted),
    }
}

fn build_dedup_program(
    scope_pool: &PreparedScopePool<RequestResolverError<MandrillStatus>>,
    args: DedupProgramArgs,
) -> Result<Effect<usize, RequestResolverError<MandrillStatus>, ResolverEnv>, MandrillStatus> {
    let DedupProgramArgs {
        construction,
        index,
        requests,
        resolver_env,
        frames_init,
        frames_resolve,
        record_alloc,
        record_cap,
    } = args;
    effect_scope! {
        admitted_pool;
        pool: scope_pool,
        body: move |prepared_scope| {
            let scope = match effect_scope! {
                from_prepared;
                scope: prepared_scope,
                storage: &construction,
            } {
                Ok(s) => s,
                Err(e) => return effect_fail! { error: RequestResolverError::Memory(e) },
            };
            let recorded = Arc::clone(&resolver_env.recorded);
            let resolver_eff = request_resolver! {
                scope: scope,
                memory: index,
                on_capacity: RequestResolverError::Memory,
                run: move |_group, batch: Vec<Vec<u8>>| {
                    let rec = Arc::clone(&recorded);
                    let alloc = record_alloc.try_clone();
                    effect_sync! {
                        once;
                        body: move || {
                            if let Ok(a) = alloc {
                                for item in &batch {
                                    let _ = rec.push_in(
                                        &a,
                                        record_cap,
                                        item.clone(),
                                        "resolver recorded batch",
                                    );
                                }
                            }
                            batch.into_iter().map(Exit::Success).collect::<Vec<_>>()
                        },
                    }
                },
            };
            effect_try_future! {
                once;
                body: move |_cancel| async move {
                    let resolver = unwrap_resolver_exit(
                        effect! {
                            run_with_frames;
                            program: &resolver_eff,
                            environment: Arc::clone(&resolver_env),
                            frames: frames_init,
                        }
                        .await,
                    )?;
                    let many_eff = resolver.resolve_many(requests);
                    let results = unwrap_resolver_exit(
                        effect! {
                            run_with_frames;
                            program: &many_eff,
                            environment: resolver_env,
                            frames: frames_resolve,
                        }
                        .await,
                    )?;
                    Ok(results.len())
                },
                on_error: core::convert::identity,
            }
        },
    }
    .map_err(|err| map_scope_admission_err(&err))
}

const fn map_resolver_error(
    err: &RequestResolverError<MandrillStatus>,
) -> (MandrillStatus, &'static str) {
    match err {
        RequestResolverError::Memory(m) => (map_memory_status(*m), "resolver memory refusal"),
        RequestResolverError::Closed => (MandrillStatus::Closed, "resolver closed"),
        RequestResolverError::ConflictingGroup(_) => {
            (MandrillStatus::Conflict, "conflicting resolver request group")
        }
        RequestResolverError::RequestFailed(_)
        | RequestResolverError::BatchFailed(_)
        | RequestResolverError::CardinalityMismatch { .. }
        | RequestResolverError::WrongEnvironment
        | RequestResolverError::InputConsumed
        | RequestResolverError::Uncompleted => {
            (MandrillStatus::InternalDefect, "resolver batch execution failed")
        }
    }
}

/// Deduplicate a packed key batch through `effect::RequestResolver` + `PreparedResolverIndex`
/// inside an ephemeral per-call regional `PreparedMemory` (0 bytes retained after return).
pub fn resolver_batch_dedup(
    rt: &MandrillRuntimeInner,
    keys_packed: &[u8],
) -> BridgeResult<(usize, Vec<u8>)> {
    let raw_keys = unpack_keys(keys_packed)?;
    if raw_keys.is_empty() {
        return Ok((0, pack_keys(&[])?));
    }
    let map_key = |_| (MandrillStatus::InvalidArg, "invalid resolver key");
    let ns_key = KeyNamespace::<MandrillResolverDomain>::new("k").map_err(map_key)?;
    let ns_grp = KeyNamespace::<MandrillResolverDomain>::new("g").map_err(map_key)?;
    let group =
        RequestGroup::from_stable(StableKey::new(&ns_grp, [KeySegment::Unsigned(1)]).map_err(map_key)?);
    let mut requests = Vec::with_capacity(raw_keys.len());
    let mut max_key_bytes: usize = 128;
    for key in raw_keys {
        let stable =
            StableKey::new(&ns_key, [KeySegment::Binary(Arc::from(key.as_slice()))]).map_err(map_key)?;
        let encoded_len = stable.as_bytes().len().saturating_add(16);
        if encoded_len > max_key_bytes {
            max_key_bytes = encoded_len;
        }
        requests.push(Request::new(RequestKey::from_stable(stable), group.clone(), key));
    }
    let alloc = crate::memory::clone_region_alloc(
        &rt.engines_b.alloc,
        "batch resolver allocator clone refused",
    )?;
    let record_cap = requests.len().max(1);
    let record_alloc = crate::memory::clone_region_alloc(
        &rt.engines_b.alloc,
        "batch resolver recorded allocator clone refused",
    )?;
    let (mem, parts) = prepare_resolver_memory_and_parts(
        alloc,
        requests.len(),
        max_key_bytes,
    )?;
    let sealed = mem.seal();
    let recorded = Arc::new(RegionalVec::<Vec<u8>>::new());
    let run_res = run_dedup_with_timeout(rt, parts, requests, Arc::clone(&recorded), record_alloc, record_cap);
    sealed.close();
    let packed_res = match run_res {
        Ok(_) => recorded.with_slice(|unique| Ok((unique.len(), pack_keys(unique)?))),
        Err(err) => Err(err),
    };
    recorded.clear_and_release();
    packed_res
}

fn run_dedup_with_timeout(
    rt: &MandrillRuntimeInner,
    parts: ResolverScopeParts,
    requests: Vec<Request<Vec<u8>, Vec<u8>, MandrillStatus>>,
    recorded: Arc<RegionalVec<Vec<u8>>>,
    record_alloc: RegionAllocator<'static>,
    record_cap: usize,
) -> BridgeResult<usize> {
    let timeout_sleep = rt
        .env
        .prepared_clock
        .reserve_sleep(Duration::from_secs(5))
        .map_err(|err| (map_clock_err(&err), "resolver timeout sleep refused"))?;
    let env_inner = Arc::clone(&rt.env);
    let ResolverScopeParts {
        index,
        construction,
        scope_pool,
        run_frames,
    } = parts;
    let eff: Effect<usize, MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
        once;
        body: move |cancel| async move {
            let inner_cancel = cancel.try_clone().map_err(map_memory_status)?;
            let frames_init = run_frames.try_clone().map_err(map_memory_status)?;
            let frames_resolve = run_frames.try_clone().map_err(map_memory_status)?;
            let resolver_env = Arc::new(ResolverEnv {
                cancellation: inner_cancel,
                inner: env_inner,
                request_scope: RequestScope::new(),
                recorded,
            });
            let program = build_dedup_program(
                &scope_pool,
                DedupProgramArgs {
                    construction,
                    index,
                    requests,
                    resolver_env: Arc::clone(&resolver_env),
                    frames_init,
                    frames_resolve,
                    record_alloc,
                    record_cap,
                },
            )?;
            let run_fut = effect! {
                run_with_frames;
                program: &program,
                environment: resolver_env,
                frames: run_frames,
            };
            let exit = await_with_prepared_timeout(run_fut, timeout_sleep, cancel).await?;
            match exit {
                Exit::Success(n) => Ok(n),
                Exit::Fail(err) => Err(map_resolver_error(&err).0),
                Exit::Interrupted => Err(MandrillStatus::Cancelled),
                Exit::Die(_) | Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
            }
        },
        on_error: core::convert::identity,
    };
    rt.run_sync_effect(&eff, "resolver batch dedup failed")
}

/// Execute a typed `service!` projection or `effect::job` (`effect_try_blocking!` / `effect_try_cpu!`)
/// strictly through `MandrillRuntimeInner::run_sync_effect`.
pub fn service_job_exec(
    rt: &MandrillRuntimeInner,
    mode: MandrillServiceJobMode,
    payload: &[u8],
) -> BridgeResult<Vec<u8>> {
    let owned = payload.to_vec();
    match mode {
        MandrillServiceJobMode::ServiceSync => {
            let eff: Effect<Vec<u8>, MandrillStatus, MandrillRuntimeEnv> = service! {
                env: move |env: &MandrillRuntimeEnv| {
                    if env.runtime_instance_id == 0 {
                        Vec::new()
                    } else {
                        owned.clone()
                    }
                },
            };
            rt.run_sync_effect(&eff, "service_job_exec service")
        }
        MandrillServiceJobMode::BlockingJob => {
            let eff: Effect<Vec<u8>, MandrillStatus, MandrillRuntimeEnv> = effect_try_blocking! {
                body: move |cancel| {
                    if cancel.is_requested() {
                        Err(MandrillStatus::Cancelled)
                    } else {
                        Ok(owned.clone())
                    }
                },
                on_error: core::convert::identity,
            };
            rt.run_sync_effect(&eff, "service_job_exec blocking")
        }
        MandrillServiceJobMode::CpuJob => {
            if rt.env.rayon_cpu.as_ref().is_none() {
                return Err((MandrillStatus::SubsystemDisabled, "RayonCpu disabled"));
            }
            let eff: Effect<Vec<u8>, MandrillStatus, MandrillRuntimeEnv> = effect_try_cpu! {
                body: move |cancel| {
                    if cancel.is_requested() {
                        Err(MandrillStatus::Cancelled)
                    } else {
                        Ok(owned.clone())
                    }
                },
                on_error: core::convert::identity,
            };
            rt.run_sync_effect(&eff, "service_job_exec cpu")
        }
    }
}
