//! Cohesive R12 `crates/effect_server_web` subsystems backed by `REGION_WEB`:
//! - `OutputCacheSubsystem`: `FiniteOutputPolicy::validate` + `OutputCacheDefinition`
//!   + scoped `DependentReadThrough` (`dependent_read_through!` macro) with monotonic invalidation
//! - `MaintenanceSubsystem`: `Maintenance::prepare` in `REGION_WEB` + `MaintenanceRejection` headers
//! - `AvailabilitySubsystem`: `availability!` macro + `PreparedAvailability` in `REGION_WEB`
//! - `DiagnosticsSubsystem`: `OperationTracker` + `snapshot_process`
//! - `PrometheusSubsystem`: labeled counters/gauges/histograms + `LoopbackExposure` +
//!   `with_prepared_prometheus_host` (`PreparedMetricsOutput` in `REGION_WEB`).

use crate::abi::{
    MandrillAdmissionClass, MandrillAvailabilityConfig, MandrillAvailabilityProbeSpec,
    MandrillDiagnosticsSnapshot, MandrillMaintenanceMode, MandrillOutputCacheConfig,
    MandrillOutputCacheStats, MandrillProbeRole, MandrillPrometheusHostConfig,
    MandrillSignalState, MandrillStatus,
};
use crate::effect_ops::parse_json_value;
use crate::ffi::{BridgeResult, map_memory_status, read_slice_utf8};
use crate::memory::REGION_WEB;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner, TrackedTask};
use effect::memory::{Bytes, MemoryError, MetadataLock, PreparedMemory, RunFrames};
use effect::{
    CacheCapacity, Cancellation, Deferred, DependencyCacheError, Effect, EffectConstruction,
    EffectEnvironment, Exit, JsonValue, PanicMessageOverflow, PreparedCacheCapacity,
    PreparedCacheRefusals, PreparedCleanupConfig, PreparedCleanupPool, PreparedPanicConfig,
    PreparedPanicPool, PreparedScopeLimits, PreparedScopedExecution, SharedValue, effect,
    effect_fail, effect_future, effect_scope, effect_sync,
};
use effect_server::native::bytes::Bytes as HttpBytes;
use effect_server::native::http::{self, HeaderMap, HeaderName, Method, StatusCode};
use effect_server::partition_demand::{
    frame_pool_demand, layout_envelope, prepared_cleanup_pool_demand, prepared_panic_pool_demand,
    run_frames_demand,
};
use effect_server::{
    BodyPolicy, HostPolicy, HttpProtocols, PreparedHostCapacity, PreparedHostExecutionDemand,
    PreparedRequestControlCapacity, ServerError, ServerHost, reply, server,
};
use effect_server_web::admission::{
    AdmissionClass, Maintenance, MaintenanceMode, RetryAfter,
};
use effect_server_web::availability::{
    Availability, AvailabilityError, AvailabilityPaths, AvailabilityScopes, CollectionFailure,
    PreparedAvailability, ProbeDeadlines, ProbeFailure, ProbeRole, SignalState,
};
use effect_server_web::cache::{
    DependentReadThrough, LoadAdmission, PreparedDependentReadThroughStorage, Retain, Retention,
};
use effect_server_web::diagnostics::{Measurement, OperationTracker, snapshot_process};
use effect_server_web::management::prometheus::{
    Encoder, Gauge, GaugeVec, Histogram, HistogramOpts, HistogramVec, IntCounter, IntCounterVec,
    Opts, Registry, TextEncoder,
};
use effect_server_web::management::{
    LoopbackExposure, PreparedMetricsOutput, prometheus_host_execution_demand,
    with_prepared_prometheus_host,
};
use effect_server_web::output_cache::{FiniteOutputPolicy, OutputCacheDefinition};
use effect_server_web::{WebError, availability, dependent_read_through, web};
use effect_tokio::{TokioClock, TokioTasks};
use std::alloc::Layout;
use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::num::{NonZeroU64, NonZeroUsize};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, UNIX_EPOCH};

const WEB_SCOPE_LIMITS: PreparedScopeLimits = PreparedScopeLimits {
    finalizers: 4,
    segments: 0,
};

const AVAILABILITY_SCOPE_LIMITS: PreparedScopeLimits = PreparedScopeLimits {
    finalizers: 8,
    segments: 2,
};

const WEB_PANIC_CFG: PreparedPanicConfig = PreparedPanicConfig {
    slots: 16,
    bytes_per_message: Bytes::new(128),
    overflow: PanicMessageOverflow::Utf8Prefix,
};

// ===========================================================================
// 1. OutputCache & DependentReadThrough (`effect_server_web::{output_cache, cache}`)
// ===========================================================================

#[derive(Clone, PartialEq, Eq)]
struct OutputCacheKey {
    policy: Arc<str>,
    path: String,
    query: Option<String>,
    vary_values: Vec<(String, Vec<String>)>,
}

/// Cached finite HTTP response stored inside regional `DependentReadThrough`.
#[derive(Clone)]
pub struct CachedHttpResponse {
    pub status: u16,
    pub content_type: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

struct LiveOutputCache {
    policy: FiniteOutputPolicy,
    _definition: OutputCacheDefinition,
    max_dependencies: NonZeroUsize,
    cache: DependentReadThrough<OutputCacheKey, String, CachedHttpResponse, WebError, MandrillRuntimeEnv>,
    run_frames: RunFrames,
    close_signal: Cancellation,
    join_handle: Option<TrackedTask>,
}

/// Partition-isolated regional `OutputCache` + `DependentReadThrough` subsystem.
pub struct OutputCacheSubsystem {
    env: Arc<MandrillRuntimeEnv>,
    live: MetadataLock<Option<LiveOutputCache>>,
    hits: AtomicU64,
    misses: AtomicU64,
    bypasses: AtomicU64,
    invalidations: AtomicU64,
    entries_approx: AtomicU64,
    generation: AtomicU64,
}

impl OutputCacheSubsystem {
    #[must_use]
    pub const fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        Self {
            env,
            live: MetadataLock::new(None),
            hits: AtomicU64::new(0),
            misses: AtomicU64::new(0),
            bypasses: AtomicU64::new(0),
            invalidations: AtomicU64::new(0),
            entries_approx: AtomicU64::new(0),
            generation: AtomicU64::new(0),
        }
    }

    /// Validate and provision a regional `OutputCache` + `DependentReadThrough` in `REGION_WEB`.
    ///
    /// # Safety
    /// Slices inside `cfg` must be valid for reads.
    pub unsafe fn configure(
        &self,
        rt: &MandrillRuntimeInner,
        cfg: &MandrillOutputCacheConfig,
    ) -> BridgeResult<()> {
        // SAFETY: caller guarantees slices in `cfg` are valid.
        let (policy, max_deps) = unsafe { parse_output_cache_policy(cfg)? };
        let definition = OutputCacheDefinition::new(vec![policy.clone()])
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid OutputCacheDefinition"))?;
        if rt.memory.allocator(REGION_WEB).is_err() {
            return Err((MandrillStatus::SubsystemDisabled, "REGION_WEB is disabled"));
        }
        let old = self.live.with(Option::take);
        if let Some(prev) = old {
            stop_output_cache(&self.env, prev);
        }
        let next = open_output_cache_actor(rt, policy, definition, max_deps)?;
        self.live.with(|slot| {
            *slot = Some(next);
        });
        self.hits.store(0, Ordering::Release);
        self.misses.store(0, Ordering::Release);
        self.bypasses.store(0, Ordering::Release);
        self.invalidations.store(0, Ordering::Release);
        self.entries_approx.store(0, Ordering::Release);
        let _ = self.generation.fetch_add(1, Ordering::AcqRel);
        Ok(())
    }

    #[must_use]
    pub fn stats(&self) -> MandrillOutputCacheStats {
        MandrillOutputCacheStats {
            hits: self.hits.load(Ordering::Acquire),
            misses: self.misses.load(Ordering::Acquire),
            bypasses: self.bypasses.load(Ordering::Acquire),
            invalidations: self.invalidations.load(Ordering::Acquire),
            entries: self.entries_approx.load(Ordering::Acquire),
            generation: self.generation.load(Ordering::Acquire),
        }
    }

    pub fn invalidate_dependency(&self, dep: &str) -> BridgeResult<()> {
        if dep.trim().is_empty() {
            return Err((MandrillStatus::InvalidArg, "empty cache dependency key"));
        }
        let handle = self.live.with(|slot| {
            slot.as_ref()
                .map(|l| (l.cache.try_clone(), l.run_frames.try_clone()))
        });
        let Some((cache_res, frames_res)) = handle else {
            return Err((MandrillStatus::NotFound, "output cache not configured"));
        };
        let cache =
            cache_res.map_err(|e| (map_memory_status(e), "output cache handle clone refused"))?;
        let frames =
            frames_res.map_err(|e| (map_memory_status(e), "output cache frames clone refused"))?;
        let eff = dependent_read_through! {
            invalidate_dependency;
            cache: cache,
            dependency: dep.to_owned(),
        };
        match self.env.block_on_with_frames(&eff, frames) {
            Exit::Success(()) => {
                let _ = self.invalidations.fetch_add(1, Ordering::AcqRel);
                let _ = self.generation.fetch_add(1, Ordering::AcqRel);
                Ok(())
            }
            Exit::Fail(_) => Err((MandrillStatus::InternalDefect, "cache invalidation failed")),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "cache invalidation cancelled")),
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "cache invalidation defect"))
            }
        }
    }

    pub async fn lookup_request_async(
        &self,
        method: &Method,
        path: &str,
        query: Option<&str>,
        headers: &HeaderMap,
    ) -> Option<CachedHttpResponse> {
        let handle = self.live.with(|slot| {
            slot.as_ref()
                .map(|l| (l.policy.clone(), l.cache.try_clone(), l.run_frames.try_clone()))
        })?;
        let (policy, cache_res, frames_res) = handle;
        if !is_request_cache_eligible(&policy, method, query, headers) {
            let _ = self.bypasses.fetch_add(1, Ordering::AcqRel);
            return None;
        }
        let key = build_output_key(&policy, path, query, headers)?;
        let cache = cache_res.ok()?;
        let frames = frames_res.ok()?;
        let eff = cache.try_get(key);
        let exit = effect! {
            run_with_frames;
            program: eff,
            environment: Arc::clone(&self.env),
            frames: frames,
        }
        .await;
        match exit {
            Exit::Success(Some(shared)) => {
                if let Ok(resp) = shared.with(Clone::clone) {
                    let _ = self.hits.fetch_add(1, Ordering::AcqRel);
                    return Some(resp);
                }
                None
            }
            Exit::Success(None)
            | Exit::Fail(_)
            | Exit::Interrupted
            | Exit::Die(_)
            | Exit::FinalizationFailed(_) => None,
        }
    }

    pub async fn store_response_async(
        &self,
        method: &Method,
        path: &str,
        query: Option<&str>,
        req_headers: &HeaderMap,
        resp: &CachedHttpResponse,
    ) {
        let handle = self.live.with(|slot| {
            slot.as_ref().map(|l| {
                (
                    l.policy.clone(),
                    l.max_dependencies,
                    l.cache.try_clone(),
                    l.run_frames.try_clone(),
                )
            })
        });
        let Some((policy, max_deps, cache_res, frames_res)) = handle else {
            return;
        };
        if !is_request_cache_eligible(&policy, method, query, req_headers)
            || !is_response_cache_eligible(&policy, resp)
        {
            let _ = self.bypasses.fetch_add(1, Ordering::AcqRel);
            return;
        }
        let Some(key) = build_output_key(&policy, path, query, req_headers) else {
            let _ = self.bypasses.fetch_add(1, Ordering::AcqRel);
            return;
        };
        let (Ok(cache), Ok(frames)) = (cache_res, frames_res) else {
            return;
        };
        let deps = collect_response_dependencies(policy.name.as_ref(), path, &resp.headers, max_deps);
        let eff = cache.set(key, resp.clone(), deps);
        let exit = effect! {
            run_with_frames;
            program: eff,
            environment: Arc::clone(&self.env),
            frames: frames,
        }
        .await;
        if matches!(exit, Exit::Success(())) {
            let _ = self.misses.fetch_add(1, Ordering::AcqRel);
            let max_e = u64::try_from(policy.entries.get()).unwrap_or(u64::MAX);
            let cur = self.entries_approx.load(Ordering::Acquire);
            if cur < max_e {
                let _ = self.entries_approx.fetch_add(1, Ordering::AcqRel);
            }
        }
    }

    pub fn shutdown(&self) {
        let live = self.live.with(Option::take);
        if let Some(l) = live {
            stop_output_cache(&self.env, l);
        }
    }
}

unsafe fn parse_output_cache_policy(
    cfg: &MandrillOutputCacheConfig,
) -> BridgeResult<(FiniteOutputPolicy, NonZeroUsize)> {
    // SAFETY: caller guarantees slices in `cfg` are valid.
    let name_raw = unsafe { read_slice_utf8(cfg.name).map_err(|st| (st, "invalid cache name"))? };
    // SAFETY: caller guarantees slices in `cfg` are valid.
    let vary_raw =
        unsafe { read_slice_utf8(cfg.vary_headers).map_err(|st| (st, "invalid vary_headers"))? };
    let vary_query = match cfg.vary_query {
        0 => false,
        1 => true,
        _ => return Err((MandrillStatus::InvalidConfig, "vary_query must be 0 or 1")),
    };
    let to_nz_u64 = |v: u64, msg: &'static str| {
        usize::try_from(v)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, msg))
    };
    let to_nz_u32 = |v: u32, msg: &'static str| {
        usize::try_from(v)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, msg))
    };
    if cfg.retain_ms == 0 {
        return Err((MandrillStatus::InvalidConfig, "retain_ms must be > 0"));
    }
    let mut vary_headers = Vec::new();
    for item in vary_raw.split(',').map(str::trim).filter(|s| !s.is_empty()) {
        let hn = HeaderName::from_bytes(item.as_bytes())
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid Vary header name"))?;
        vary_headers.push(hn);
    }
    let max_deps = to_nz_u32(cfg.max_dependencies, "max_dependencies must be > 0")?;
    let policy = FiniteOutputPolicy {
        name: Arc::from(name_raw),
        response_bytes: to_nz_u64(cfg.response_bytes, "response_bytes must be > 0")?,
        key_bytes: to_nz_u64(cfg.key_bytes, "key_bytes must be > 0")?,
        entries: to_nz_u32(cfg.entries, "entries must be > 0")?,
        maximum_active: to_nz_u32(cfg.maximum_active, "maximum_active must be > 0")?,
        retain: Duration::from_millis(cfg.retain_ms),
        vary_headers: vary_headers.into(),
        vary_query,
    }
    .validate()
    .map_err(|_| (MandrillStatus::InvalidConfig, "FiniteOutputPolicy rejected"))?;
    Ok((policy, max_deps))
}

const fn build_output_cache_capacity(policy: &FiniteOutputPolicy) -> PreparedCacheCapacity {
    let entries = policy
        .entries
        .saturating_add(policy.maximum_active.get())
        .saturating_add(4);
    let lookups = policy.maximum_active.saturating_add(4);
    let keys = entries.saturating_add(lookups.get()).saturating_add(4);
    let values = entries
        .saturating_add(policy.maximum_active.get())
        .saturating_add(4);
    let cleanup_outcomes = policy.maximum_active.saturating_add(lookups.get()).saturating_add(4);
    let maintenance_outcomes = lookups.saturating_add(4);
    let errors = cleanup_outcomes.saturating_mul(NonZeroUsize::MIN.saturating_add(5));
    PreparedCacheCapacity {
        retention: CacheCapacity::Bounded(policy.entries),
        active: policy.maximum_active,
        lookups,
        diagnostics: lookups,
        observers: policy
            .maximum_active
            .saturating_mul(NonZeroUsize::MIN.saturating_add(1))
            .saturating_add(4),
        keys,
        entries,
        values,
        errors,
        cleanup_outcomes,
        maintenance_outcomes,
        cleanup_entries: 4,
    }
}

fn await_actor_startup<H: Send + 'static>(
    env: &Arc<MandrillRuntimeEnv>,
    ready: &Deferred<H, (MandrillStatus, &'static str)>,
    stop_signal: &Cancellation,
    join_handle: &TrackedTask,
    timeout_msg: &'static str,
    cancel_msg: &'static str,
    defect_msg: &'static str,
) -> BridgeResult<H> {
    let wait_res = env
        .cancellation
        .try_clone()
        .map_err(|e| (map_memory_status(e), "actor startup cancel clone failed"))
        .and_then(|wait_cancel| {
            env.block_on_timeout(Duration::from_secs(3), env.await_deferred(ready, wait_cancel))
                .map_err(|_| (MandrillStatus::Timeout, timeout_msg))
        })
        .and_then(|exit| match exit {
            Exit::Success(val) => Ok(val),
            Exit::Fail(err) => Err(err),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, cancel_msg)),
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, defect_msg))
            }
        });
    match wait_res {
        Ok(val) => Ok(val),
        Err(err) => {
            let _ = stop_signal.request();
            let timeout = Duration::from_millis(u64::from(env.policy.teardown_drain_timeout_ms));
            env.join_task_sync(join_handle, timeout);
            Err(err)
        }
    }
}

fn open_output_cache_actor(
    rt: &MandrillRuntimeInner,
    policy: FiniteOutputPolicy,
    definition: OutputCacheDefinition,
    max_deps: NonZeroUsize,
) -> BridgeResult<LiveOutputCache> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "output cache REGION_WEB refused");
    let cap = build_output_cache_capacity(&policy);
    let dep_values = policy
        .entries
        .saturating_mul(max_deps)
        .saturating_add(max_deps.get().saturating_mul(2));
    let writers = policy.maximum_active.saturating_add(2);
    let dep_storage = PreparedDependentReadThroughStorage::<
        OutputCacheKey,
        String,
        CachedHttpResponse,
        WebError,
    >::prepare(&rt.memory, REGION_WEB, cap, dep_values, writers, max_deps)
    .map_err(map_mem)?;
    let (storage, execution, run_frames) = prepare_output_cache_scope(&rt.memory)?;
    let retain = Retain::new(Retention::Bounded(policy.entries), Some(policy.retain))
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid cache Retain"))?;
    let ready = Deferred::<
        DependentReadThrough<OutputCacheKey, String, CachedHttpResponse, WebError, MandrillRuntimeEnv>,
        (MandrillStatus, &'static str),
    >::new();
    let close_signal = Cancellation::try_new().map_err(map_mem)?;
    let lifecycle = build_output_cache_lifecycle(
        OutputCacheLifecycleArgs {
            storage,
            execution,
            retain,
            max_active: policy.maximum_active,
            max_deps,
            dep_storage,
        },
        ready.clone(),
        close_signal.try_clone().map_err(map_mem)?,
    );
    let actor_frames = run_frames.try_clone().map_err(map_mem)?;
    let env_task = Arc::clone(&rt.env);
    let ready_err = ready.clone();
    let (trace_hi, trace_lo, span_id) = rt.env.current_trace_ids();
    let inflight = crate::event_ring::InFlightGuard::begin_actor(
        Arc::clone(&rt.env),
        crate::event_ring::InFlightMeta {
            op_id: rt.env.next_actor_op_id(),
            subsystem: "web",
            label: "output_cache_actor",
            resource_id: 0,
            trace_id_hi: trace_hi,
            trace_id_lo: trace_lo,
            span_id,
        },
    );
    let join_handle = rt.env.spawn_tracked_handle(async move {
        let _inflight = inflight;
        let exit = effect! {
            run_with_frames;
            program: lifecycle,
            environment: Arc::clone(&env_task),
            frames: actor_frames,
        }
        .await;
        let msg = match exit {
            Exit::Success(()) => (MandrillStatus::Closed, "output cache actor exited early"),
            Exit::Fail(_) => (MandrillStatus::InternalDefect, "output cache scope failed"),
            Exit::Interrupted => (MandrillStatus::Cancelled, "output cache actor interrupted"),
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                (MandrillStatus::InternalDefect, "output cache actor defect")
            }
        };
        let _ = env_task.complete_deferred_now(&ready_err, Exit::Fail(msg));
    });
    let cache = await_actor_startup(
        &rt.env,
        &ready,
        &close_signal,
        &join_handle,
        "timed out opening output cache",
        "output cache interrupted",
        "output cache open defect",
    )?;
    Ok(LiveOutputCache {
        policy,
        _definition: definition,
        max_dependencies: max_deps,
        cache,
        run_frames,
        close_signal,
        join_handle: Some(join_handle),
    })
}

type OutputCacheError = SharedValue<DependencyCacheError<WebError>>;
type OutputCacheHandle = DependentReadThrough<
    OutputCacheKey,
    String,
    CachedHttpResponse,
    WebError,
    MandrillRuntimeEnv,
>;
type OutputCacheScopeStorage = (
    EffectConstruction<MandrillRuntimeEnv, OutputCacheError>,
    PreparedScopedExecution<OutputCacheError>,
    RunFrames,
);
type OutputCacheReady = Deferred<OutputCacheHandle, (MandrillStatus, &'static str)>;

fn prepare_output_cache_scope(
    memory: &PreparedMemory<'static>,
) -> BridgeResult<OutputCacheScopeStorage> {
    type CacheErr = SharedValue<DependencyCacheError<WebError>>;
    let map_mem = |e: MemoryError| (map_memory_status(e), "output cache scope memory refused");
    let base_layout = Layout::from_size_align(6144, 64)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid cache frame layout"))?;
    let layout = layout_envelope(&[base_layout, TokioClock::sleep_frame_layout()]).map_err(map_mem)?;
    let recipes = memory.frames(REGION_WEB, 32, layout).map_err(map_mem)?;
    let run_frames = RunFrames::new(
        memory.frames(REGION_WEB, 64, layout).map_err(map_mem)?,
        memory.frames(REGION_WEB, 16, layout).map_err(map_mem)?,
    )
    .and_then(|rf| rf.with_cancellation(memory, REGION_WEB, 16, 8))
    .and_then(|rf| {
        rf.with_child_cancellation_groups(
            memory,
            REGION_WEB,
            16,
            8,
            NonZeroUsize::MIN.saturating_add(3),
            NonZeroUsize::MIN.saturating_add(7),
        )
    })
    .map_err(map_mem)?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<CacheErr>::prepare(memory, REGION_WEB, 16, 8).map_err(map_mem)?,
        memory
            .frames(
                REGION_WEB,
                16,
                PreparedCleanupPool::<CacheErr>::frame_layout(),
            )
            .map_err(map_mem)?,
    );
    let panics = PreparedPanicPool::prepare(memory, REGION_WEB, WEB_PANIC_CFG).map_err(map_mem)?;
    let pool = effect_scope! {
        prepare_pool;
        memory: memory,
        metadata: REGION_WEB,
        scopes: 4,
        limits: WEB_SCOPE_LIMITS,
        callbacks: memory.frames(REGION_WEB, 12, layout).map_err(map_mem)?,
        cleanup: cleanup,
        panic_diagnostics: panics,
    }
    .map_err(map_mem)?;
    let execution = effect_scope! {
        prepare_execution;
        scopes: &pool,
        frames: &run_frames,
    }
    .map_err(map_mem)?;
    let storage = effect! {
        construction;
        pool: &recipes,
        on_capacity: |e| SharedValue::new(DependencyCacheError::Memory(e)),
    }
    .map_err(map_mem)?;
    Ok((storage, execution, run_frames))
}

struct OutputCacheLifecycleArgs {
    storage: EffectConstruction<MandrillRuntimeEnv, SharedValue<DependencyCacheError<WebError>>>,
    execution: PreparedScopedExecution<SharedValue<DependencyCacheError<WebError>>>,
    retain: Retain,
    max_active: NonZeroUsize,
    max_deps: NonZeroUsize,
    dep_storage: PreparedDependentReadThroughStorage<
        OutputCacheKey,
        String,
        CachedHttpResponse,
        WebError,
    >,
}

fn hold_output_cache_handle(
    cache_handle: &OutputCacheHandle,
    ready: OutputCacheReady,
    close_signal: Option<Cancellation>,
) -> Effect<(), OutputCacheError, MandrillRuntimeEnv> {
    let cloned = cache_handle.try_clone();
    effect_future! {
        exit_with_context;
        body: move |env: Arc<MandrillRuntimeEnv>, _ctx| {
            let ready = ready.clone();
            let close_signal = close_signal.as_ref().and_then(|c| c.try_clone().ok());
            let cloned = cloned
                .as_ref()
                .map_err(|e| *e)
                .and_then(DependentReadThrough::try_clone);
            async move {
                match cloned {
                    Ok(h) => {
                        let _ = env.complete_deferred_now(&ready, Exit::Success(h));
                        if let Some(c) = close_signal {
                            let _ = c.cancelled().await;
                        }
                        Exit::Success(())
                    }
                    Err(e) => {
                        let _ = env.complete_deferred_now(
                            &ready,
                            Exit::Fail((map_memory_status(e), "cache clone failed")),
                        );
                        Exit::Fail(SharedValue::new(DependencyCacheError::Memory(e)))
                    }
                }
            }
        },
    }
}

fn build_output_cache_lifecycle(
    args: OutputCacheLifecycleArgs,
    ready: OutputCacheReady,
    close_signal: Cancellation,
) -> Effect<(), OutputCacheError, MandrillRuntimeEnv> {
    let OutputCacheLifecycleArgs {
        storage,
        execution,
        retain,
        max_active,
        max_deps,
        dep_storage,
    } = args;
    let refusals = PreparedCacheRefusals::new(
        |e| SharedValue::new(DependencyCacheError::Memory(e)),
        || {
            SharedValue::new(DependencyCacheError::Load(WebError::Configuration(
                "output cache active capacity".into(),
            )))
        },
    );
    let slot = MetadataLock::new(Some((dep_storage, storage.try_clone())));
    effect_scope! {
        storage: &storage,
        execution: &execution,
        body: move |scope| {
            let ready = ready.clone();
            let close_signal = close_signal.try_clone().ok();
            let refusals = refusals.clone();
            let Some((dep_storage, Ok(inner_storage))) = slot.with(Option::take) else {
                return effect_fail! {
                    error: SharedValue::new(DependencyCacheError::Memory(MemoryError::NoSlot)),
                };
            };
            let acquired = dependent_read_through! {
                storage: &inner_storage,
                scope: scope,
                retain: retain,
                memory: dep_storage,
                refusals: refusals,
                admission: LoadAdmission::new(max_active, |_| {
                    WebError::Configuration("output cache active capacity".into())
                }),
                maximum_dependencies: max_deps,
                keys: PartialEq::eq,
                dependencies: PartialEq::eq,
                cache_failures: |_: &WebError| false,
                loader: move |_key, _writer| {
                    effect_fail! { error: WebError::Rejected("cache miss") }
                },
            };
            effect! {
                bind;
                program: acquired,
                body: move |cache_handle| {
                    hold_output_cache_handle(
                        &cache_handle,
                        ready.clone(),
                        close_signal.as_ref().and_then(|c| c.try_clone().ok()),
                    )
                },
            }
        },
    }
}

fn stop_output_cache(env: &Arc<MandrillRuntimeEnv>, mut live: LiveOutputCache) {
    let _ = live.close_signal.request();
    if let Some(join) = live.join_handle.take() {
        let timeout = Duration::from_millis(u64::from(env.policy.teardown_drain_timeout_ms));
        env.join_task_sync(&join, timeout);
    }
    drop(live);
}

fn is_request_cache_eligible(
    policy: &FiniteOutputPolicy,
    method: &Method,
    query: Option<&str>,
    headers: &HeaderMap,
) -> bool {
    matches!(*method, Method::GET | Method::HEAD)
        && (policy.vary_query || query.is_none_or(str::is_empty))
        && !headers.contains_key(http::header::AUTHORIZATION)
        && !headers.contains_key(http::header::COOKIE)
}

fn is_response_cache_eligible(policy: &FiniteOutputPolicy, resp: &CachedHttpResponse) -> bool {
    if resp.status != 200 || resp.body.len() > policy.response_bytes.get() {
        return false;
    }
    for (k, v) in &resp.headers {
        if k.eq_ignore_ascii_case("set-cookie") {
            return false;
        }
        if k.eq_ignore_ascii_case("cache-control") {
            for part in v.split(',') {
                let directive = part.trim().split('=').next().unwrap_or("");
                if directive.eq_ignore_ascii_case("no-store")
                    || directive.eq_ignore_ascii_case("private")
                    || directive.eq_ignore_ascii_case("no-cache")
                {
                    return false;
                }
            }
        }
        if k.eq_ignore_ascii_case("vary")
            && v.split(',').any(|p| p.trim() == "*")
        {
            return false;
        }
    }
    true
}

fn build_output_key(
    policy: &FiniteOutputPolicy,
    path: &str,
    query: Option<&str>,
    headers: &HeaderMap,
) -> Option<OutputCacheKey> {
    let q = if policy.vary_query {
        query.map(str::to_owned)
    } else {
        None
    };
    let mut size = policy
        .name
        .len()
        .checked_add(path.len())?
        .checked_add(q.as_ref().map_or(0, String::len))?;
    let mut vary_values = Vec::with_capacity(policy.vary_headers.len());
    for hn in policy.vary_headers.iter() {
        size = size.checked_add(hn.as_str().len())?;
        let mut vals = Vec::new();
        for hv in headers.get_all(hn) {
            let s = hv.to_str().ok()?;
            size = size.checked_add(s.len())?;
            if size > policy.key_bytes.get() {
                return None;
            }
            vals.push(s.to_owned());
        }
        vary_values.push((hn.as_str().to_owned(), vals));
    }
    if size > policy.key_bytes.get() {
        return None;
    }
    Some(OutputCacheKey {
        policy: Arc::clone(&policy.name),
        path: path.to_owned(),
        query: q,
        vary_values,
    })
}

fn collect_response_dependencies(
    policy_name: &str,
    path: &str,
    headers: &[(String, String)],
    max_deps: NonZeroUsize,
) -> Vec<String> {
    let mut deps = Vec::new();
    let limit = max_deps.get();
    for (k, v) in headers {
        if k.eq_ignore_ascii_case("x-mandrill-cache-dep") {
            for tag in v.split(',').map(str::trim).filter(|s| !s.is_empty()) {
                if deps.len() < limit && !deps.iter().any(|d| d == tag) {
                    deps.push(tag.to_owned());
                }
            }
        }
    }
    let path_dep = format!("path:{path}");
    if deps.len() < limit && !deps.iter().any(|d| d == &path_dep) {
        deps.push(path_dep);
    }
    let policy_dep = format!("policy:{policy_name}");
    if deps.len() < limit && !deps.iter().any(|d| d == &policy_dep) {
        deps.push(policy_dep);
    }
    deps
}

// ===========================================================================
// 2. Maintenance & Admission (`effect_server_web::admission`)
// ===========================================================================

struct LiveMaintenance {
    control: Maintenance,
    storage: EffectConstruction<MandrillRuntimeEnv, WebError>,
    run_frames: RunFrames,
}

/// Process-local maintenance & admission subsystem backed by `REGION_WEB`.
pub struct MaintenanceSubsystem {
    env: Arc<MandrillRuntimeEnv>,
    live: MetadataLock<Option<LiveMaintenance>>,
}

impl MaintenanceSubsystem {
    #[must_use]
    pub const fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        Self {
            env,
            live: MetadataLock::new(None),
        }
    }

    pub fn init(
        &self,
        rt: &MandrillRuntimeInner,
        initial_mode: u32,
        retry_after_secs: u64,
    ) -> BridgeResult<()> {
        let mode = parse_maintenance_mode(initial_mode)?;
        let retry = NonZeroU64::new(retry_after_secs)
            .ok_or((MandrillStatus::InvalidConfig, "retry_after_secs must be > 0"))?;
        if rt.memory.allocator(REGION_WEB).is_err() {
            return Err((MandrillStatus::SubsystemDisabled, "REGION_WEB is disabled"));
        }
        let map_mem = |e: MemoryError| (map_memory_status(e), "maintenance REGION_WEB refused");
        self.live.with(|slot| {
            *slot = None;
        });
        let control =
            Maintenance::prepare(&rt.memory, REGION_WEB, mode, RetryAfter::seconds(retry))
                .map_err(map_mem)?;
        let base_layout = Layout::from_size_align(2048, 64)
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid maintenance frame layout"))?;
        let layout = layout_envelope(&[
            base_layout,
            Effect::<(), WebError, MandrillRuntimeEnv>::sync_execution_layout().map_err(map_mem)?,
        ])
        .map_err(map_mem)?;
        let recipes = rt.memory.frames(REGION_WEB, 8, layout).map_err(map_mem)?;
        let run_frames = RunFrames::new(
            rt.memory.frames(REGION_WEB, 24, layout).map_err(map_mem)?,
            rt.memory.frames(REGION_WEB, 8, layout).map_err(map_mem)?,
        )
        .and_then(|rf| rf.with_cancellation(&rt.memory, REGION_WEB, 8, 4))
        .map_err(map_mem)?;
        let storage = effect! {
            construction;
            pool: &recipes,
            on_capacity: WebError::Memory,
        }
        .map_err(map_mem)?;
        self.live.with(|slot| {
            *slot = Some(LiveMaintenance {
                control,
                storage,
                run_frames,
            });
        });
        Ok(())
    }

    pub fn set_mode(&self, mode: u32) -> BridgeResult<()> {
        let parsed = parse_maintenance_mode(mode)?;
        let handle = self.live.with(|slot| {
            slot.as_ref().map(|m| {
                (
                    m.control.try_clone(),
                    m.storage.try_clone(),
                    m.run_frames.try_clone(),
                )
            })
        });
        let Some((ctrl_res, storage_res, frames_res)) = handle else {
            return Err((MandrillStatus::NotFound, "maintenance not initialized"));
        };
        let ctrl = ctrl_res.map_err(|e| (map_memory_status(e), "maintenance clone refused"))?;
        let storage = storage_res.map_err(|e| (map_memory_status(e), "maintenance storage refused"))?;
        let frames = frames_res.map_err(|e| (map_memory_status(e), "maintenance frames refused"))?;
        let eff = ctrl.set(&storage, parsed);
        match self.env.block_on_with_frames(&eff, frames) {
            Exit::Success(()) => Ok(()),
            Exit::Fail(WebError::Memory(m)) => {
                Err((map_memory_status(m), "maintenance set_mode memory refused"))
            }
            Exit::Fail(_) => Err((MandrillStatus::InternalDefect, "maintenance set_mode failed")),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "maintenance set_mode cancelled")),
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "maintenance set_mode defect"))
            }
        }
    }

    #[must_use]
    pub fn get_mode(&self) -> u32 {
        let mode = self.live.with(|slot| {
            slot.as_ref()
                .map_or(MaintenanceMode::Open, |m| m.control.mode())
        });
        match mode {
            MaintenanceMode::Open => MandrillMaintenanceMode::Open as u32,
            MaintenanceMode::ReadOnly => MandrillMaintenanceMode::ReadOnly as u32,
            MaintenanceMode::Draining => MandrillMaintenanceMode::Draining as u32,
        }
    }

    pub fn check(&self, admission_class: u32) -> BridgeResult<(bool, Vec<(String, String)>)> {
        let class = parse_admission_class(admission_class)?;
        let decision = self.live.with(|slot| {
            slot.as_ref()
                .map_or(Ok(()), |m| m.control.decision(class))
        });
        match decision {
            Ok(()) => Ok((true, Vec::new())),
            Err(rej) => {
                let mut map = HeaderMap::new();
                rej.headers(&mut map)
                    .map_err(|_| (MandrillStatus::InternalDefect, "maintenance headers failed"))?;
                let pairs = map
                    .iter()
                    .filter_map(|(k, v)| {
                        v.to_str()
                            .ok()
                            .map(|val| (k.as_str().to_owned(), val.to_owned()))
                    })
                    .collect();
                Ok((false, pairs))
            }
        }
    }

    pub fn check_http_request(&self, method: &Method) -> Option<HeaderMap> {
        let class = if matches!(*method, Method::GET | Method::HEAD | Method::OPTIONS) {
            AdmissionClass::Read
        } else {
            AdmissionClass::Mutation
        };
        let decision = self.live.with(|slot| {
            slot.as_ref()
                .map_or(Ok(()), |m| m.control.decision(class))
        });
        match decision {
            Ok(()) => None,
            Err(rej) => {
                let mut map = HeaderMap::new();
                let _ = rej.headers(&mut map);
                Some(map)
            }
        }
    }

    pub fn clone_control(&self) -> Option<Maintenance> {
        self.live
            .with(|slot| slot.as_ref().and_then(|m| m.control.try_clone().ok()))
    }

    pub fn shutdown(&self) {
        self.live.with(|slot| {
            *slot = None;
        });
    }
}

const fn parse_maintenance_mode(raw: u32) -> BridgeResult<MaintenanceMode> {
    if raw == MandrillMaintenanceMode::Open as u32 {
        Ok(MaintenanceMode::Open)
    } else if raw == MandrillMaintenanceMode::ReadOnly as u32 {
        Ok(MaintenanceMode::ReadOnly)
    } else if raw == MandrillMaintenanceMode::Draining as u32 {
        Ok(MaintenanceMode::Draining)
    } else {
        Err((MandrillStatus::InvalidConfig, "invalid maintenance mode"))
    }
}

const fn parse_admission_class(raw: u32) -> BridgeResult<AdmissionClass> {
    if raw == MandrillAdmissionClass::Read as u32 {
        Ok(AdmissionClass::Read)
    } else if raw == MandrillAdmissionClass::Mutation as u32 {
        Ok(AdmissionClass::Mutation)
    } else if raw == MandrillAdmissionClass::NewSession as u32 {
        Ok(AdmissionClass::NewSession)
    } else if raw == MandrillAdmissionClass::Operational as u32 {
        Ok(AdmissionClass::Operational)
    } else {
        Err((MandrillStatus::InvalidArg, "invalid admission class"))
    }
}

// ===========================================================================
// 3. Availability & Probes (`effect_server_web::availability`)
// ===========================================================================

#[derive(Clone)]
struct ProbeSpecOwned {
    name: String,
    role: ProbeRole,
    required: bool,
    state: SignalState,
    delay_ms: u32,
}

struct LiveAvailability {
    readiness: Availability<AvailabilityError, MandrillRuntimeEnv>,
    health: Option<Availability<AvailabilityError, MandrillRuntimeEnv>>,
    liveness: Option<Availability<AvailabilityError, MandrillRuntimeEnv>>,
    service: String,
    run_frames: RunFrames,
}

/// Operational probe report returned by `mandrill_web_availability_report`.
pub struct AvailabilityReportResult {
    pub http_status: u16,
    pub accepting_traffic: bool,
    pub degraded: bool,
    pub json: String,
}

/// Real `effect_server_web::availability` subsystem backed by `REGION_WEB`.
pub struct AvailabilitySubsystem {
    env: Arc<MandrillRuntimeEnv>,
    live: MetadataLock<Option<LiveAvailability>>,
}

impl AvailabilitySubsystem {
    #[must_use]
    pub const fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        Self {
            env,
            live: MetadataLock::new(None),
        }
    }

    /// Configure `Availability` + `PreparedAvailability` in `REGION_WEB`.
    ///
    /// # Safety
    /// Slices and probe array inside `cfg` must be valid for reads.
    pub unsafe fn configure(
        &self,
        rt: &MandrillRuntimeInner,
        cfg: &MandrillAvailabilityConfig,
        maintenance: &MaintenanceSubsystem,
    ) -> BridgeResult<()> {
        // SAFETY: caller guarantees `cfg` slices and array are valid.
        let parsed = unsafe { parse_availability_config(cfg)? };
        if rt.memory.allocator(REGION_WEB).is_err() {
            return Err((MandrillStatus::SubsystemDisabled, "REGION_WEB is disabled"));
        }
        self.live.with(|slot| {
            *slot = None;
        });
        let traffic = if parsed.use_maintenance_traffic_ready {
            maintenance.clone_control()
        } else {
            None
        };
        let built = build_live_availability(&rt.memory, &parsed, traffic)?;
        self.live.with(|slot| {
            *slot = Some(built);
        });
        Ok(())
    }

    pub fn report(&self, role_raw: u32) -> BridgeResult<AvailabilityReportResult> {
        let role = parse_probe_role(role_raw)?;
        self.collect_role_report(role)
    }

    pub async fn report_for_standard_path_async(
        &self,
        path: &str,
    ) -> Option<AvailabilityReportResult> {
        let paths = AvailabilityPaths::standard();
        let (_, role) = paths.entries().into_iter().find(|(p, _)| *p == path)?;
        let is_configured = self.live.with(|slot| slot.is_some());
        if !is_configured {
            return None;
        }
        self.collect_role_report_async(role).await.ok()
    }

    async fn collect_role_report_async(&self, role: ProbeRole) -> BridgeResult<AvailabilityReportResult> {
        let snapshot = self.live.with(|slot| {
            slot.as_ref().map(|a| {
                let target = match role {
                    ProbeRole::Readiness => Some(a.readiness.try_clone()),
                    ProbeRole::Health => a.health.as_ref().map(Availability::try_clone),
                    ProbeRole::Liveness => a.liveness.as_ref().map(Availability::try_clone),
                };
                (target, a.service.clone(), a.run_frames.try_clone())
            })
        });
        let Some((target_opt, service, frames_res)) = snapshot else {
            return Err((MandrillStatus::NotFound, "availability not configured"));
        };
        let Some(avail_res) = target_opt else {
            return Ok(empty_healthy_report(&service, role));
        };
        let avail = avail_res.map_err(|e| (map_memory_status(e), "availability clone refused"))?;
        let frames = frames_res.map_err(|e| (map_memory_status(e), "availability frames refused"))?;
        let reply_eff = avail.reply(role);
        let exit = effect! {
            run_with_frames;
            program: reply_eff,
            environment: Arc::clone(&self.env),
            frames: frames,
        }
        .await;
        decode_availability_exit(exit)
    }

    fn collect_role_report(&self, role: ProbeRole) -> BridgeResult<AvailabilityReportResult> {
        let snapshot = self.live.with(|slot| {
            slot.as_ref().map(|a| {
                let target = match role {
                    ProbeRole::Readiness => Some(a.readiness.try_clone()),
                    ProbeRole::Health => a.health.as_ref().map(Availability::try_clone),
                    ProbeRole::Liveness => a.liveness.as_ref().map(Availability::try_clone),
                };
                (target, a.service.clone(), a.run_frames.try_clone())
            })
        });
        let Some((target_opt, service, frames_res)) = snapshot else {
            return Err((MandrillStatus::NotFound, "availability not configured"));
        };
        let Some(avail_res) = target_opt else {
            return Ok(empty_healthy_report(&service, role));
        };
        let avail = avail_res.map_err(|e| (map_memory_status(e), "availability clone refused"))?;
        let frames = frames_res.map_err(|e| (map_memory_status(e), "availability frames refused"))?;
        let reply_eff = avail.reply(role);
        let exit = self.env.block_on_with_frames(&reply_eff, frames);
        decode_availability_exit(exit)
    }

    pub fn shutdown(&self) {
        self.live.with(|slot| {
            *slot = None;
        });
    }
}

struct ParsedAvailabilityConfig {
    service: String,
    readiness_req: Vec<ProbeSpecOwned>,
    readiness_opt: Vec<ProbeSpecOwned>,
    health_req: Vec<ProbeSpecOwned>,
    health_opt: Vec<ProbeSpecOwned>,
    liveness_req: Vec<ProbeSpecOwned>,
    liveness_opt: Vec<ProbeSpecOwned>,
    deadlines: ProbeDeadlines,
    parallelism: NonZeroUsize,
    use_maintenance_traffic_ready: bool,
}

unsafe fn parse_availability_config(
    cfg: &MandrillAvailabilityConfig,
) -> BridgeResult<ParsedAvailabilityConfig> {
    // SAFETY: caller guarantees `cfg.service` slice is valid.
    let service = unsafe { read_slice_utf8(cfg.service).map_err(|st| (st, "invalid service"))? };
    if service.is_empty() || service.chars().any(char::is_control) {
        return Err((MandrillStatus::InvalidConfig, "invalid availability service name"));
    }
    if cfg.probes_len == 0 || cfg.probes_ptr.is_null() {
        return Err((
            MandrillStatus::InvalidConfig,
            "availability requires non-empty probes",
        ));
    }
    let use_maint = match cfg.use_maintenance_traffic_ready {
        0 => false,
        1 => true,
        _ => {
            return Err((
                MandrillStatus::InvalidConfig,
                "use_maintenance_traffic_ready must be 0 or 1",
            ));
        }
    };
    let deadlines = ProbeDeadlines {
        per_probe: Duration::from_millis(cfg.per_probe_timeout_ms),
        overall: Duration::from_millis(cfg.overall_timeout_ms),
    }
    .validate()
    .map_err(|e| map_availability_err(&e))?;
    let parallelism = usize::try_from(cfg.parallelism)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, "parallelism must be > 0"))?;
    // SAFETY: caller guarantees `probes_ptr..probes_len` is valid.
    let raw_specs = unsafe { core::slice::from_raw_parts(cfg.probes_ptr, cfg.probes_len) };
    let mut parsed = ParsedAvailabilityConfig {
        service: service.to_owned(),
        readiness_req: Vec::new(),
        readiness_opt: Vec::new(),
        health_req: Vec::new(),
        health_opt: Vec::new(),
        liveness_req: Vec::new(),
        liveness_opt: Vec::new(),
        deadlines,
        parallelism,
        use_maintenance_traffic_ready: use_maint,
    };
    // SAFETY: forwarded from caller.
    unsafe { populate_parsed_probes(&mut parsed, raw_specs)? };
    Ok(parsed)
}

unsafe fn populate_parsed_probes(
    parsed: &mut ParsedAvailabilityConfig,
    raw_specs: &[MandrillAvailabilityProbeSpec],
) -> BridgeResult<()> {
    for spec in raw_specs {
        // SAFETY: forwarded from caller.
        let owned = unsafe { parse_probe_spec(spec)? };
        match (owned.role, owned.required) {
            (ProbeRole::Readiness, true) => parsed.readiness_req.push(owned),
            (ProbeRole::Readiness, false) => parsed.readiness_opt.push(owned),
            (ProbeRole::Health, true) => parsed.health_req.push(owned),
            (ProbeRole::Health, false) => parsed.health_opt.push(owned),
            (ProbeRole::Liveness, true) => parsed.liveness_req.push(owned),
            (ProbeRole::Liveness, false) => parsed.liveness_opt.push(owned),
        }
    }
    if parsed.readiness_req.is_empty() && parsed.readiness_opt.is_empty() {
        return Err((
            MandrillStatus::InvalidConfig,
            "availability requires at least one readiness probe",
        ));
    }
    if parsed.readiness_req.len() > 4
        || parsed.readiness_opt.len() > 4
        || parsed.health_req.len() > 4
        || parsed.health_opt.len() > 4
        || parsed.liveness_req.len() > 4
        || parsed.liveness_opt.len() > 4
    {
        return Err((
            MandrillStatus::InvalidConfig,
            "at most 4 required and 4 optional probes per role",
        ));
    }
    Ok(())
}

unsafe fn parse_probe_spec(spec: &MandrillAvailabilityProbeSpec) -> BridgeResult<ProbeSpecOwned> {
    // SAFETY: caller guarantees `spec.name` slice is valid.
    let name = unsafe { read_slice_utf8(spec.name).map_err(|st| (st, "invalid probe name"))? };
    let role = parse_probe_role(spec.role)?;
    let required = match spec.required {
        0 => false,
        1 => true,
        _ => return Err((MandrillStatus::InvalidConfig, "probe required must be 0 or 1")),
    };
    let state = parse_signal_state(spec.initial_state)?;
    Ok(ProbeSpecOwned {
        name: name.to_owned(),
        role,
        required,
        state,
        delay_ms: spec.simulated_delay_ms,
    })
}

const fn parse_probe_role(raw: u32) -> BridgeResult<ProbeRole> {
    if raw == MandrillProbeRole::Health as u32 {
        Ok(ProbeRole::Health)
    } else if raw == MandrillProbeRole::Readiness as u32 {
        Ok(ProbeRole::Readiness)
    } else if raw == MandrillProbeRole::Liveness as u32 {
        Ok(ProbeRole::Liveness)
    } else {
        Err((MandrillStatus::InvalidArg, "invalid ProbeRole discriminant"))
    }
}

const fn parse_signal_state(raw: u32) -> BridgeResult<SignalState> {
    if raw == MandrillSignalState::Available as u32 {
        Ok(SignalState::Available)
    } else if raw == MandrillSignalState::Unavailable as u32 {
        Ok(SignalState::Unavailable)
    } else if raw == MandrillSignalState::TimedOut as u32 {
        Ok(SignalState::TimedOut)
    } else {
        Err((MandrillStatus::InvalidConfig, "invalid SignalState discriminant"))
    }
}

fn make_probe_effect(spec: &ProbeSpecOwned) -> Effect<bool, AvailabilityError, MandrillRuntimeEnv> {
    let state = spec.state;
    let delay_ms = spec.delay_ms;
    match (state, delay_ms) {
        (SignalState::Available, 0) => effect_sync! { body { true }, },
        (SignalState::Unavailable, 0) => effect_sync! { body { false }, },
        (SignalState::TimedOut, _) => effect_future! {
            with_env;
            body: |_env: Arc<MandrillRuntimeEnv>, cancel| async move {
                let _ = cancel.cancelled().await;
                false
            },
        },
        (SignalState::Available | SignalState::Unavailable, ms) => {
            let outcome = state == SignalState::Available;
            let dur = Duration::from_millis(u64::from(ms));
            effect_future! {
                with_env;
                body: move |env: Arc<MandrillRuntimeEnv>, cancel| async move {
                    let _ = crate::runtime::timeout_on_clock(
                        &env.prepared_clock,
                        dur,
                        cancel,
                        core::future::pending::<()>(),
                    )
                    .await;
                    outcome
                },
            }
        }
    }
}

fn prepare_availability_scopes(
    memory: &PreparedMemory<'static>,
    max_probes: NonZeroUsize,
) -> BridgeResult<(
    AvailabilityScopes<AvailabilityError, MandrillRuntimeEnv>,
    PreparedAvailability<AvailabilityError>,
    RunFrames,
)> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "availability REGION_WEB refused");
    let calls = NonZeroUsize::MIN.saturating_add(1);
    let recipe_base = Layout::from_size_align(4096, 64)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid availability recipe layout"))?;
    let recipe_layout = layout_envelope(&[
        recipe_base,
        Layout::new::<AvailabilityScopes<AvailabilityError, MandrillRuntimeEnv>>(),
        TokioClock::sleep_frame_layout(),
    ])
    .map_err(map_mem)?;
    let work_base = Layout::from_size_align(6144, 64)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid availability work layout"))?;
    let work_layout = layout_envelope(&[work_base, TokioClock::sleep_frame_layout()]).map_err(map_mem)?;
    let recipe_count = AvailabilityScopes::<AvailabilityError, MandrillRuntimeEnv>::recipe_frame_count(
        calls, max_probes,
    )
    .map_err(map_mem)?
    .saturating_add(32);
    let recipes = memory.frames(REGION_WEB, recipe_count, recipe_layout).map_err(map_mem)?;
    let run_frames = RunFrames::new(
        memory.frames(REGION_WEB, 256, work_layout).map_err(map_mem)?,
        memory.frames(REGION_WEB, 64, work_layout).map_err(map_mem)?,
    )
    .and_then(|rf| rf.with_cancellation(memory, REGION_WEB, 32, 16))
    .and_then(|rf| {
        rf.with_child_cancellation_groups(
            memory,
            REGION_WEB,
            32,
            16,
            NonZeroUsize::MIN.saturating_add(15),
            NonZeroUsize::MIN.saturating_add(15),
        )
    })
    .map_err(map_mem)?;
    let coll_exec = prepare_typed_scope_exec::<CollectionFailure<AvailabilityError>>(
        memory, recipe_layout, &run_frames,
    )?;
    let probe_exec = prepare_typed_scope_exec::<ProbeFailure<AvailabilityError>>(
        memory, recipe_layout, &run_frames,
    )?;
    let storage = effect! {
        construction;
        pool: &recipes,
        on_capacity: AvailabilityError::Memory,
    }
    .map_err(map_mem)?;
    let collection_storage = effect! {
        construction;
        pool: &recipes,
        on_capacity: CollectionFailure::Memory,
    }
    .map_err(map_mem)?;
    let probe_storage = effect! {
        construction;
        pool: &recipes,
        on_capacity: ProbeFailure::Memory,
    }
    .map_err(map_mem)?;
    let workspace = PreparedAvailability::prepare(
        memory,
        REGION_WEB,
        calls,
        max_probes,
        Bytes::new(8192),
    )
    .map_err(map_mem)?;
    Ok((
        AvailabilityScopes {
            storage,
            collection_storage,
            collection_execution: coll_exec,
            probe_storage,
            probe_execution: probe_exec,
        },
        workspace,
        run_frames,
    ))
}

fn prepare_typed_scope_exec<E: Send + 'static>(
    memory: &PreparedMemory<'static>,
    layout: Layout,
    run_frames: &RunFrames,
) -> BridgeResult<PreparedScopedExecution<E>> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "availability scope memory refused");
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<E>::prepare(memory, REGION_WEB, 16, 8).map_err(map_mem)?,
        memory
            .frames(REGION_WEB, 16, PreparedCleanupPool::<E>::frame_layout())
            .map_err(map_mem)?,
    );
    let panics = PreparedPanicPool::prepare(memory, REGION_WEB, WEB_PANIC_CFG).map_err(map_mem)?;
    let pool = effect_scope! {
        prepare_pool;
        memory: memory,
        metadata: REGION_WEB,
        scopes: 8,
        limits: AVAILABILITY_SCOPE_LIMITS,
        callbacks: memory.frames(REGION_WEB, 16, layout).map_err(map_mem)?,
        cleanup: cleanup,
        panic_diagnostics: panics,
    }
    .map_err(map_mem)?;
    effect_scope! {
        prepare_execution;
        scopes: &pool,
        frames: run_frames,
    }
    .map_err(map_mem)
}

macro_rules! build_avail_probes {
    (
        $scopes:expr, $workspace:expr, $service:expr, $deadlines:expr, $parallelism:expr,
        $traffic:expr,
        $( $kind:ident ( $name:expr, $eff:expr ) ; )*
    ) => {{
        match $traffic {
            Some((maint, traffic_storage)) => availability! {
                scopes: $scopes,
                service: $service,
                errors: core::convert::identity,
                $( $kind($name, $eff); )*
                traffic_ready: web! { traffic_ready; source: maint, storage: &traffic_storage, },
                deadline: $deadlines,
                parallelism: $parallelism,
                workspace: $workspace,
            },
            None => availability! {
                scopes: $scopes,
                service: $service,
                errors: core::convert::identity,
                $( $kind($name, $eff); )*
                deadline: $deadlines,
                parallelism: $parallelism,
                workspace: $workspace,
            },
        }
    }};
}

fn build_readiness_availability(
    scopes: AvailabilityScopes<AvailabilityError, MandrillRuntimeEnv>,
    workspace: PreparedAvailability<AvailabilityError>,
    parsed: &ParsedAvailabilityConfig,
    maintenance: Option<Maintenance>,
) -> BridgeResult<Availability<AvailabilityError, MandrillRuntimeEnv>> {
    let traffic = maintenance
        .map(|m| {
            scopes
                .storage
                .try_clone()
                .map(|s| (m, s))
                .map_err(|e| (map_memory_status(e), "traffic_ready storage clone failed"))
        })
        .transpose()?;
    let req = &parsed.readiness_req;
    let opt = &parsed.readiness_opt;
    let svc = parsed.service.as_str();
    let dl = parsed.deadlines;
    let par = parsed.parallelism;
    let built = match (req.as_slice(), opt.as_slice()) {
        ([r0], []) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, readiness(r0.name.clone(), make_probe_effect(r0));),
        ([r0, r1], []) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, readiness(r0.name.clone(), make_probe_effect(r0)); readiness(r1.name.clone(), make_probe_effect(r1));),
        ([r0, r1, r2], []) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, readiness(r0.name.clone(), make_probe_effect(r0)); readiness(r1.name.clone(), make_probe_effect(r1)); readiness(r2.name.clone(), make_probe_effect(r2));),
        ([r0, r1, r2, r3], []) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, readiness(r0.name.clone(), make_probe_effect(r0)); readiness(r1.name.clone(), make_probe_effect(r1)); readiness(r2.name.clone(), make_probe_effect(r2)); readiness(r3.name.clone(), make_probe_effect(r3));),
        ([], [o0]) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, optional_readiness(o0.name.clone(), make_probe_effect(o0));),
        ([], [o0, o1]) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, optional_readiness(o0.name.clone(), make_probe_effect(o0)); optional_readiness(o1.name.clone(), make_probe_effect(o1));),
        ([r0], [o0]) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, readiness(r0.name.clone(), make_probe_effect(r0)); optional_readiness(o0.name.clone(), make_probe_effect(o0));),
        ([r0], [o0, o1]) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, readiness(r0.name.clone(), make_probe_effect(r0)); optional_readiness(o0.name.clone(), make_probe_effect(o0)); optional_readiness(o1.name.clone(), make_probe_effect(o1));),
        ([r0, r1], [o0]) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, readiness(r0.name.clone(), make_probe_effect(r0)); readiness(r1.name.clone(), make_probe_effect(r1)); optional_readiness(o0.name.clone(), make_probe_effect(o0));),
        ([r0, r1], [o0, o1]) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, readiness(r0.name.clone(), make_probe_effect(r0)); readiness(r1.name.clone(), make_probe_effect(r1)); optional_readiness(o0.name.clone(), make_probe_effect(o0)); optional_readiness(o1.name.clone(), make_probe_effect(o1));),
        _ => return build_readiness_availability_extended(scopes, workspace, parsed, traffic),
    };
    built.map_err(|e| map_availability_err(&e))
}

fn build_readiness_availability_extended(
    scopes: AvailabilityScopes<AvailabilityError, MandrillRuntimeEnv>,
    workspace: PreparedAvailability<AvailabilityError>,
    parsed: &ParsedAvailabilityConfig,
    traffic: Option<(Maintenance, EffectConstruction<MandrillRuntimeEnv, AvailabilityError>)>,
) -> BridgeResult<Availability<AvailabilityError, MandrillRuntimeEnv>> {
    let req = &parsed.readiness_req;
    let opt = &parsed.readiness_opt;
    let svc = parsed.service.as_str();
    let dl = parsed.deadlines;
    let par = parsed.parallelism;
    let built = match (req.as_slice(), opt.as_slice()) {
        ([], [o0, o1, o2]) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, optional_readiness(o0.name.clone(), make_probe_effect(o0)); optional_readiness(o1.name.clone(), make_probe_effect(o1)); optional_readiness(o2.name.clone(), make_probe_effect(o2));),
        ([], [o0, o1, o2, o3]) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, optional_readiness(o0.name.clone(), make_probe_effect(o0)); optional_readiness(o1.name.clone(), make_probe_effect(o1)); optional_readiness(o2.name.clone(), make_probe_effect(o2)); optional_readiness(o3.name.clone(), make_probe_effect(o3));),
        ([r0], [o0, o1, o2]) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, readiness(r0.name.clone(), make_probe_effect(r0)); optional_readiness(o0.name.clone(), make_probe_effect(o0)); optional_readiness(o1.name.clone(), make_probe_effect(o1)); optional_readiness(o2.name.clone(), make_probe_effect(o2));),
        ([r0, r1, r2], [o0]) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, readiness(r0.name.clone(), make_probe_effect(r0)); readiness(r1.name.clone(), make_probe_effect(r1)); readiness(r2.name.clone(), make_probe_effect(r2)); optional_readiness(o0.name.clone(), make_probe_effect(o0));),
        ([r0, r1, r2], [o0, o1]) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, readiness(r0.name.clone(), make_probe_effect(r0)); readiness(r1.name.clone(), make_probe_effect(r1)); readiness(r2.name.clone(), make_probe_effect(r2)); optional_readiness(o0.name.clone(), make_probe_effect(o0)); optional_readiness(o1.name.clone(), make_probe_effect(o1));),
        ([r0, r1, r2, r3], [o0]) => build_avail_probes!(scopes, workspace, svc, dl, par, traffic, readiness(r0.name.clone(), make_probe_effect(r0)); readiness(r1.name.clone(), make_probe_effect(r1)); readiness(r2.name.clone(), make_probe_effect(r2)); readiness(r3.name.clone(), make_probe_effect(r3)); optional_readiness(o0.name.clone(), make_probe_effect(o0));),
        _ => return Err((MandrillStatus::InvalidConfig, "unsupported readiness probe cardinality")),
    };
    built.map_err(|e| map_availability_err(&e))
}

fn build_secondary_availability(
    scopes: AvailabilityScopes<AvailabilityError, MandrillRuntimeEnv>,
    workspace: PreparedAvailability<AvailabilityError>,
    parsed: &ParsedAvailabilityConfig,
    role: ProbeRole,
) -> BridgeResult<Option<Availability<AvailabilityError, MandrillRuntimeEnv>>> {
    let (req, opt) = match role {
        ProbeRole::Health => (&parsed.health_req, &parsed.health_opt),
        ProbeRole::Liveness => (&parsed.liveness_req, &parsed.liveness_opt),
        ProbeRole::Readiness => return Ok(None),
    };
    if req.is_empty() && opt.is_empty() {
        return Ok(None);
    }
    let svc = parsed.service.as_str();
    let dl = parsed.deadlines;
    let par = parsed.parallelism;
    let no_traffic: Option<(Maintenance, EffectConstruction<MandrillRuntimeEnv, AvailabilityError>)> = None;
    let anchor = effect_sync! { body { true }, };
    let built = match (role, req.as_slice(), opt.as_slice()) {
        (ProbeRole::Health, [r0], []) => build_avail_probes!(scopes, workspace, svc, dl, par, no_traffic, optional_readiness("_anchor", anchor); health(r0.name.clone(), make_probe_effect(r0));),
        (ProbeRole::Health, [r0, r1], []) => build_avail_probes!(scopes, workspace, svc, dl, par, no_traffic, optional_readiness("_anchor", anchor); health(r0.name.clone(), make_probe_effect(r0)); health(r1.name.clone(), make_probe_effect(r1));),
        (ProbeRole::Health, [], [o0]) => build_avail_probes!(scopes, workspace, svc, dl, par, no_traffic, optional_readiness("_anchor", anchor); optional_health(o0.name.clone(), make_probe_effect(o0));),
        (ProbeRole::Health, [r0], [o0]) => build_avail_probes!(scopes, workspace, svc, dl, par, no_traffic, optional_readiness("_anchor", anchor); health(r0.name.clone(), make_probe_effect(r0)); optional_health(o0.name.clone(), make_probe_effect(o0));),
        (ProbeRole::Health, [r0, r1], [o0]) => build_avail_probes!(scopes, workspace, svc, dl, par, no_traffic, optional_readiness("_anchor", anchor); health(r0.name.clone(), make_probe_effect(r0)); health(r1.name.clone(), make_probe_effect(r1)); optional_health(o0.name.clone(), make_probe_effect(o0));),
        (ProbeRole::Liveness, [r0], []) => build_avail_probes!(scopes, workspace, svc, dl, par, no_traffic, optional_readiness("_anchor", anchor); liveness(r0.name.clone(), make_probe_effect(r0));),
        (ProbeRole::Liveness, [r0, r1], []) => build_avail_probes!(scopes, workspace, svc, dl, par, no_traffic, optional_readiness("_anchor", anchor); liveness(r0.name.clone(), make_probe_effect(r0)); liveness(r1.name.clone(), make_probe_effect(r1));),
        (ProbeRole::Liveness, [], [o0]) => build_avail_probes!(scopes, workspace, svc, dl, par, no_traffic, optional_readiness("_anchor", anchor); optional_liveness(o0.name.clone(), make_probe_effect(o0));),
        (ProbeRole::Liveness, [r0], [o0]) => build_avail_probes!(scopes, workspace, svc, dl, par, no_traffic, optional_readiness("_anchor", anchor); liveness(r0.name.clone(), make_probe_effect(r0)); optional_liveness(o0.name.clone(), make_probe_effect(o0));),
        _ => return Err((MandrillStatus::InvalidConfig, "unsupported health/liveness probe cardinality")),
    };
    built.map(Some).map_err(|e| map_availability_err(&e))
}

fn build_live_availability(
    memory: &PreparedMemory<'static>,
    parsed: &ParsedAvailabilityConfig,
    maintenance: Option<Maintenance>,
) -> BridgeResult<LiveAvailability> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "availability scope clone refused");
    let r_count = parsed
        .readiness_req
        .len()
        .saturating_add(parsed.readiness_opt.len())
        .saturating_add(usize::from(maintenance.is_some()));
    let h_count = parsed.health_req.len().saturating_add(parsed.health_opt.len());
    let l_count = parsed
        .liveness_req
        .len()
        .saturating_add(parsed.liveness_opt.len());
    let max_probes = NonZeroUsize::new(r_count.max(h_count).max(l_count).max(1))
        .unwrap_or(NonZeroUsize::MIN);
    let (scopes, workspace, run_frames) = prepare_availability_scopes(memory, max_probes)?;
    let health = build_secondary_availability(
        scopes.try_clone().map_err(map_mem)?,
        workspace.try_clone().map_err(map_mem)?,
        parsed,
        ProbeRole::Health,
    )?;
    let liveness = build_secondary_availability(
        scopes.try_clone().map_err(map_mem)?,
        workspace.try_clone().map_err(map_mem)?,
        parsed,
        ProbeRole::Liveness,
    )?;
    let readiness = build_readiness_availability(scopes, workspace, parsed, maintenance)?;
    Ok(LiveAvailability {
        readiness,
        health,
        liveness,
        service: parsed.service.clone(),
        run_frames,
    })
}

fn empty_healthy_report(service: &str, role: ProbeRole) -> AvailabilityReportResult {
    let role_name = match role {
        ProbeRole::Health => "health",
        ProbeRole::Readiness => "readiness",
        ProbeRole::Liveness => "liveness",
    };
    let json = format!(
        "{{\"service\":\"{service}\",\"role\":\"{role_name}\",\"acceptingTraffic\":true,\"degraded\":false,\"signals\":[]}}"
    );
    AvailabilityReportResult {
        http_status: 200,
        accepting_traffic: true,
        degraded: false,
        json,
    }
}

fn decode_availability_exit(
    exit: Exit<effect_server::Reply<AvailabilityError, MandrillRuntimeEnv>, AvailabilityError>,
) -> BridgeResult<AvailabilityReportResult> {
    let rep = match exit {
        Exit::Success(r) => r,
        Exit::Fail(e) => return Err(map_availability_err(&e)),
        Exit::Interrupted => return Err((MandrillStatus::Cancelled, "availability cancelled")),
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            return Err((MandrillStatus::InternalDefect, "availability report defect"));
        }
    };
    let max_bytes = NonZeroUsize::MIN.saturating_add(65_535);
    let finite = rep
        .into_finite(max_bytes)
        .map_err(|_| (MandrillStatus::InternalDefect, "availability reply not finite"))?;
    let json = String::from_utf8(finite.bytes.to_vec())
        .map_err(|_| (MandrillStatus::InternalDefect, "non-UTF-8 availability JSON"))?;
    let degraded = extract_degraded_flag(&json);
    let accepting_traffic = finite.status == StatusCode::OK;
    Ok(AvailabilityReportResult {
        http_status: finite.status.as_u16(),
        accepting_traffic,
        degraded,
        json,
    })
}

fn extract_degraded_flag(json: &str) -> bool {
    let Ok(JsonValue::Object(entries)) = parse_json_value(json, 16) else {
        return false;
    };
    entries
        .iter()
        .find(|(k, _)| k.as_str() == "degraded")
        .is_some_and(|(_, v)| matches!(v, JsonValue::Bool(true)))
}

const fn map_availability_err(err: &AvailabilityError) -> (MandrillStatus, &'static str) {
    match err {
        AvailabilityError::Definition(_) => {
            (MandrillStatus::InvalidConfig, "invalid availability definition")
        }
        AvailabilityError::ProbeDeadline(_) => (MandrillStatus::Timeout, "probe deadline expired"),
        AvailabilityError::CollectionDeadline => {
            (MandrillStatus::Timeout, "availability collection deadline expired")
        }
        AvailabilityError::Output => (MandrillStatus::InternalDefect, "availability output error"),
        AvailabilityError::Memory(m) => (map_memory_status(*m), "availability memory refused"),
    }
}

// ===========================================================================
// 4. Diagnostics (`effect_server_web::diagnostics`)
// ===========================================================================

/// Process telemetry subsystem backed by `effect_server_web::diagnostics::OperationTracker`.
pub struct DiagnosticsSubsystem {
    tracker: OperationTracker,
}

impl DiagnosticsSubsystem {
    #[must_use]
    pub fn new() -> Self {
        Self {
            tracker: OperationTracker::new(),
        }
    }

    pub fn snapshot(&self) -> BridgeResult<MandrillDiagnosticsSnapshot> {
        let snap = snapshot_process(&self.tracker)
            .map_err(|_| (MandrillStatus::IoError, "diagnostics snapshot_process failed"))?;
        let timestamp_unix_ms = snap
            .at
            .duration_since(UNIX_EPOCH)
            .ok()
            .and_then(|d| u64::try_from(d.as_millis()).ok())
            .unwrap_or(0);
        let (cpu_available, cpu_us) = match snap.cpu {
            Measurement::Available(d) => (1, u64::try_from(d.as_micros()).unwrap_or(u64::MAX)),
            Measurement::Unavailable(_) => (0, 0),
        };
        let (peak_rss_available, peak_rss_bytes) = match snap.peak_resident_bytes {
            Measurement::Available(v) => (1, v),
            Measurement::Unavailable(_) => (0, 0),
        };
        let (working_set_available, working_set_bytes) = match snap.working_set_bytes {
            Measurement::Available(v) => (1, v),
            Measurement::Unavailable(_) => (0, 0),
        };
        let gc_collections_available = match snap.gc_collections {
            Measurement::Available(_) => 1,
            Measurement::Unavailable(_) => 0,
        };
        let managed_thread_pool_available = match snap.managed_thread_pool {
            Measurement::Available(_) => 1,
            Measurement::Unavailable(_) => 0,
        };
        Ok(MandrillDiagnosticsSnapshot {
            timestamp_unix_ms,
            process_id: snap.process_id,
            cpu_available,
            cpu_us,
            peak_rss_available,
            working_set_available,
            peak_rss_bytes,
            working_set_bytes,
            active_operations: u64::try_from(snap.active_operations).unwrap_or(u64::MAX),
            gc_collections_available,
            managed_thread_pool_available,
        })
    }
}

// ===========================================================================
// 5. Management & Loopback Prometheus (`effect_server_web::management`)
// ===========================================================================

#[derive(EffectEnvironment)]
#[effect_environment(
    tokio = self.tasks.runtime().handle(),
    server_error(error = ServerError, map = core::convert::identity),
    cancellation = cancellation,
    task_spawner(provider = TokioTasks, get = tasks),
)]
struct PromHostEnv {
    cancellation: Cancellation,
    tasks: TokioTasks,
}

struct LivePromHost {
    stop_signal: Cancellation,
    join_handle: Option<TrackedTask>,
}

struct PromMetrics {
    registry: Registry,
    counters: BTreeMap<String, IntCounter>,
    counter_vecs: BTreeMap<String, (Vec<String>, IntCounterVec)>,
    gauges: BTreeMap<String, Gauge>,
    gauge_vecs: BTreeMap<String, (Vec<String>, GaugeVec)>,
    histograms: BTreeMap<String, Histogram>,
    histogram_vecs: BTreeMap<String, (Vec<String>, HistogramVec)>,
}

impl PromMetrics {
    fn new() -> Self {
        Self {
            registry: Registry::new(),
            counters: BTreeMap::new(),
            counter_vecs: BTreeMap::new(),
            gauges: BTreeMap::new(),
            gauge_vecs: BTreeMap::new(),
            histograms: BTreeMap::new(),
            histogram_vecs: BTreeMap::new(),
        }
    }
}

/// Prometheus registry (unlabeled + labeled counters/gauges/histograms) & loopback scrape host.
pub struct PrometheusSubsystem {
    env: Arc<MandrillRuntimeEnv>,
    metrics: MetadataLock<PromMetrics>,
    host: MetadataLock<Option<LivePromHost>>,
}

impl PrometheusSubsystem {
    #[must_use]
    pub fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        Self {
            env,
            metrics: MetadataLock::new(PromMetrics::new()),
            host: MetadataLock::new(None),
        }
    }

    pub fn inc_counter(&self, name: &str, help: &str, delta: u64) -> BridgeResult<()> {
        if name.is_empty() {
            return Err((MandrillStatus::InvalidArg, "empty Prometheus metric name"));
        }
        self.metrics.with(|st| {
            if let Some(counter) = st.counters.get(name) {
                counter.inc_by(delta);
                return Ok(());
            }
            let help_str = if help.is_empty() { name } else { help };
            let counter = IntCounter::with_opts(Opts::new(name, help_str))
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus metric name"))?;
            st.registry
                .register(Box::new(counter.clone()))
                .map_err(|_| (MandrillStatus::Conflict, "Prometheus metric already registered"))?;
            counter.inc_by(delta);
            let _ = st.counters.insert(name.to_owned(), counter);
            Ok(())
        })
    }

    pub fn inc_counter_labeled(
        &self,
        name: &str,
        help: &str,
        labels: &[(&str, &str)],
        delta: u64,
    ) -> BridgeResult<()> {
        if labels.is_empty() {
            return self.inc_counter(name, help, delta);
        }
        let (names, vals) = extract_metric_labels(name, labels)?;
        self.metrics.with(|st| {
            if let Some((expected, vec)) = st.counter_vecs.get(name) {
                if !labels_match(expected, &names) {
                    return Err((MandrillStatus::InvalidArg, "mismatched Prometheus label names"));
                }
                let metric = vec
                    .get_metric_with_label_values(&vals)
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus label values"))?;
                metric.inc_by(delta);
                return Ok(());
            }
            let help_str = if help.is_empty() { name } else { help };
            let vec = IntCounterVec::new(Opts::new(name, help_str), &names)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus counter vec"))?;
            st.registry
                .register(Box::new(vec.clone()))
                .map_err(|_| (MandrillStatus::Conflict, "Prometheus metric already registered"))?;
            let metric = vec
                .get_metric_with_label_values(&vals)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus label values"))?;
            metric.inc_by(delta);
            let owned_names = names.into_iter().map(str::to_owned).collect();
            let _ = st.counter_vecs.insert(name.to_owned(), (owned_names, vec));
            Ok(())
        })
    }

    pub fn set_gauge(
        &self,
        name: &str,
        help: &str,
        labels: &[(&str, &str)],
        value: f64,
    ) -> BridgeResult<()> {
        if name.is_empty() || !value.is_finite() {
            return Err((MandrillStatus::InvalidArg, "invalid Prometheus gauge name or value"));
        }
        if labels.is_empty() {
            return self.metrics.with(|st| {
                if let Some(g) = st.gauges.get(name) {
                    g.set(value);
                    return Ok(());
                }
                let help_str = if help.is_empty() { name } else { help };
                let g = Gauge::with_opts(Opts::new(name, help_str))
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus gauge name"))?;
                st.registry
                    .register(Box::new(g.clone()))
                    .map_err(|_| (MandrillStatus::Conflict, "Prometheus gauge already registered"))?;
                g.set(value);
                let _ = st.gauges.insert(name.to_owned(), g);
                Ok(())
            });
        }
        let (names, vals) = extract_metric_labels(name, labels)?;
        self.metrics.with(|st| {
            if let Some((expected, vec)) = st.gauge_vecs.get(name) {
                if !labels_match(expected, &names) {
                    return Err((MandrillStatus::InvalidArg, "mismatched Prometheus gauge labels"));
                }
                let m = vec
                    .get_metric_with_label_values(&vals)
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus gauge values"))?;
                m.set(value);
                return Ok(());
            }
            let help_str = if help.is_empty() { name } else { help };
            let vec = GaugeVec::new(Opts::new(name, help_str), &names)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus gauge vec"))?;
            st.registry
                .register(Box::new(vec.clone()))
                .map_err(|_| (MandrillStatus::Conflict, "Prometheus gauge already registered"))?;
            let m = vec
                .get_metric_with_label_values(&vals)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus gauge values"))?;
            m.set(value);
            let owned_names = names.into_iter().map(str::to_owned).collect();
            let _ = st.gauge_vecs.insert(name.to_owned(), (owned_names, vec));
            Ok(())
        })
    }

    pub fn observe_histogram(
        &self,
        name: &str,
        help: &str,
        labels: &[(&str, &str)],
        buckets: &[f64],
        value: f64,
    ) -> BridgeResult<()> {
        if name.is_empty() || !value.is_finite() {
            return Err((
                MandrillStatus::InvalidArg,
                "invalid Prometheus histogram name or value",
            ));
        }
        validate_histogram_buckets(buckets)?;
        if labels.is_empty() {
            return self.observe_histogram_unlabeled(name, help, buckets, value);
        }
        let (names, vals) = extract_metric_labels(name, labels)?;
        self.metrics.with(|st| {
            if let Some((expected, vec)) = st.histogram_vecs.get(name) {
                if !labels_match(expected, &names) {
                    return Err((
                        MandrillStatus::InvalidArg,
                        "mismatched Prometheus histogram labels",
                    ));
                }
                let m = vec
                    .get_metric_with_label_values(&vals)
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid histogram label values"))?;
                m.observe(value);
                return Ok(());
            }
            let opts = build_histogram_opts(name, help, buckets);
            let vec = HistogramVec::new(opts, &names)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus histogram vec"))?;
            st.registry
                .register(Box::new(vec.clone()))
                .map_err(|_| (MandrillStatus::Conflict, "Prometheus histogram registered"))?;
            let m = vec
                .get_metric_with_label_values(&vals)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid histogram label values"))?;
            m.observe(value);
            let owned_names = names.into_iter().map(str::to_owned).collect();
            let _ = st
                .histogram_vecs
                .insert(name.to_owned(), (owned_names, vec));
            Ok(())
        })
    }

    fn observe_histogram_unlabeled(
        &self,
        name: &str,
        help: &str,
        buckets: &[f64],
        value: f64,
    ) -> BridgeResult<()> {
        self.metrics.with(|st| {
            if let Some(h) = st.histograms.get(name) {
                h.observe(value);
                return Ok(());
            }
            let opts = build_histogram_opts(name, help, buckets);
            let h = Histogram::with_opts(opts)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus histogram"))?;
            st.registry
                .register(Box::new(h.clone()))
                .map_err(|_| (MandrillStatus::Conflict, "Prometheus histogram registered"))?;
            h.observe(value);
            let _ = st.histograms.insert(name.to_owned(), h);
            Ok(())
        })
    }

    pub fn scrape(&self) -> BridgeResult<String> {
        let families = self.metrics.with(|st| st.registry.gather());
        let mut buf = Vec::new();
        TextEncoder::new()
            .encode(&families, &mut buf)
            .map_err(|_| (MandrillStatus::InternalDefect, "Prometheus text encoding failed"))?;
        String::from_utf8(buf)
            .map_err(|_| (MandrillStatus::InternalDefect, "non-UTF-8 Prometheus output"))
    }

    /// Start an isolated loopback Prometheus exporter host via `LoopbackExposure::new` +
    /// `with_prepared_prometheus_host` backed by `REGION_WEB`.
    ///
    /// # Safety
    /// Slices inside `cfg` must be valid for reads.
    pub unsafe fn start_loopback(
        &self,
        rt: &MandrillRuntimeInner,
        cfg: &MandrillPrometheusHostConfig,
    ) -> BridgeResult<u16> {
        // SAFETY: caller guarantees slices in `cfg` are valid.
        let (exposure, scrape_path, max_bytes, scrapes, protocols) =
            unsafe { parse_prometheus_host_config(cfg)? };
        if self.host.with(|h| h.is_some()) {
            return Err((MandrillStatus::Conflict, "Prometheus loopback host already running"));
        }
        if rt.memory.allocator(REGION_WEB).is_err() {
            return Err((MandrillStatus::SubsystemDisabled, "REGION_WEB is disabled"));
        }
        let registry = self.metrics.with(|st| st.registry.clone());
        let (live, port) = start_prepared_prom_host(
            rt,
            PromHostLaunchArgs {
                exposure,
                scrape_path,
                max_bytes,
                scrapes,
                protocols,
                registry,
            },
        )?;
        self.host.with(|slot| {
            *slot = Some(live);
        });
        Ok(port)
    }

    pub fn stop_loopback(&self) {
        let live = self.host.with(Option::take);
        if let Some(mut h) = live {
            let _ = h.stop_signal.request();
            if let Some(join) = h.join_handle.take() {
                let timeout =
                    Duration::from_millis(u64::from(self.env.policy.teardown_drain_timeout_ms));
                self.env.join_task_sync(&join, timeout);
            }
        }
    }

    pub fn shutdown(&self) {
        self.stop_loopback();
    }
}

fn extract_metric_labels<'a>(
    name: &str,
    labels: &[(&'a str, &'a str)],
) -> BridgeResult<(Vec<&'a str>, Vec<&'a str>)> {
    if name.is_empty() {
        return Err((MandrillStatus::InvalidArg, "empty Prometheus metric name"));
    }
    let mut names = Vec::with_capacity(labels.len());
    let mut vals = Vec::with_capacity(labels.len());
    for &(k, v) in labels {
        if k.is_empty() {
            return Err((MandrillStatus::InvalidArg, "empty Prometheus label name"));
        }
        names.push(k);
        vals.push(v);
    }
    Ok((names, vals))
}

fn labels_match(expected: &[String], actual: &[&str]) -> bool {
    expected.len() == actual.len()
        && expected
            .iter()
            .zip(actual.iter())
            .all(|(e, a)| e.as_str() == *a)
}

fn validate_histogram_buckets(buckets: &[f64]) -> BridgeResult<()> {
    let mut prev: Option<f64> = None;
    for &b in buckets {
        if !b.is_finite() {
            return Err((
                MandrillStatus::InvalidConfig,
                "histogram bucket boundary must be finite",
            ));
        }
        if let Some(p) = prev
            && b <= p
        {
            return Err((
                MandrillStatus::InvalidConfig,
                "histogram buckets must be strictly increasing",
            ));
        }
        prev = Some(b);
    }
    Ok(())
}

fn build_histogram_opts(name: &str, help: &str, buckets: &[f64]) -> HistogramOpts {
    let help_str = if help.is_empty() { name } else { help };
    let opts = HistogramOpts::new(name, help_str);
    if buckets.is_empty() {
        opts
    } else {
        opts.buckets(buckets.to_vec())
    }
}

unsafe fn parse_prometheus_host_config(
    cfg: &MandrillPrometheusHostConfig,
) -> BridgeResult<(LoopbackExposure, String, NonZeroUsize, usize, HttpProtocols)> {
    // SAFETY: caller guarantees slices in `cfg` are valid.
    let bind_raw = unsafe { read_slice_utf8(cfg.bind_addr).map_err(|st| (st, "invalid bind_addr"))? };
    // SAFETY: caller guarantees slices in `cfg` are valid.
    let path_raw =
        unsafe { read_slice_utf8(cfg.scrape_path).map_err(|st| (st, "invalid scrape_path"))? };
    let addr: SocketAddr = bind_raw
        .parse()
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid Prometheus bind_addr"))?;
    let exposure = LoopbackExposure::new(addr)
        .map_err(|_| (MandrillStatus::InvalidConfig, "Prometheus listener must be loopback"))?;
    let scrape_path = if path_raw.is_empty() {
        String::from("/metrics")
    } else {
        path_raw.to_owned()
    };
    let max_bytes = usize::try_from(cfg.max_output_bytes)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, "max_output_bytes must be > 0"))?;
    let scrapes = usize::try_from(cfg.concurrent_scrapes)
        .ok()
        .filter(|&n| n > 0)
        .ok_or((MandrillStatus::InvalidConfig, "concurrent_scrapes must be > 0"))?;
    let protocols = match cfg.protocols {
        0 => HttpProtocols::Http1,
        1 => HttpProtocols::Http2,
        2 => HttpProtocols::Http1And2,
        _ => return Err((MandrillStatus::InvalidConfig, "invalid Prometheus protocols")),
    };
    Ok((exposure, scrape_path, max_bytes, scrapes, protocols))
}

struct PromHostLaunchArgs {
    exposure: LoopbackExposure,
    scrape_path: String,
    max_bytes: NonZeroUsize,
    scrapes: usize,
    protocols: HttpProtocols,
    registry: Registry,
}

fn build_prom_host_demand(connections: usize) -> Result<PreparedHostExecutionDemand, MemoryError> {
    let capacity = PreparedHostCapacity {
        connections,
        requests_per_connection: 1,
        children_per_connection: 2,
        terminal_origins: connections.saturating_add(1),
    };
    let controls = PreparedRequestControlCapacity {
        inner_responses: 1,
        classification_receivers: 1,
        classification_versions: 1,
        selection_receivers: 1,
        selection_versions: 1,
        body_records: connections
            .saturating_mul(PreparedHostExecutionDemand::BODY_RECORDS_PER_REQUEST),
        body_listeners: 1,
    };
    let mut demand = prometheus_host_execution_demand::<
        (),
        ServerError,
        PromHostEnv,
        fn(effect_server_web::management::prometheus::Error) -> ServerError,
    >(capacity, controls, 0)?;
    demand.recipe_frames = demand.recipe_frames.saturating_add(4);
    demand.work_frames = demand.work_frames.saturating_add(4);
    demand.cleanup_run_frames = demand.cleanup_run_frames.saturating_add(4);
    demand.scopes = demand.scopes.saturating_add(1);
    demand.scope_callback_frames = demand.scope_callback_frames.saturating_add(4);
    Ok(demand)
}

fn estimate_prom_host_bytes(
    demand: &PreparedHostExecutionDemand,
    panic_cfg: PreparedPanicConfig,
) -> Result<usize, MemoryError> {
    let scope_demand = demand.scope_limits.pool_demand::<ServerError>(demand.scopes)?;
    let combined = frame_pool_demand(demand.recipe_frames, demand.recipe_frame_layout)?
        .checked_add(frame_pool_demand(
            demand.scope_callback_frames,
            demand.scope_callback_frame_layout,
        )?)?
        .checked_add(frame_pool_demand(
            demand.cleanup_buffers,
            demand.cleanup_frame_layout,
        )?)?
        .checked_add(run_frames_demand(
            demand.work_frames,
            demand.work_frame_layout,
            demand.cleanup_run_frames,
            demand.cleanup_run_frame_layout,
            demand.detached_cancellation_slots,
            demand.cancellation_listeners_per_slot,
            demand.child_cancellation_nodes,
            demand.child_cancellation_groups,
        )?)?
        .checked_add(prepared_cleanup_pool_demand::<ServerError>(
            demand.cleanup_buffers,
            demand.cleanup_entries_per_buffer,
        )?)?
        .checked_add(prepared_panic_pool_demand(panic_cfg)?)?;
    Ok(combined
        .bytes
        .get()
        .saturating_add(scope_demand.storage_payload.get())
        .saturating_add(64 * 1024))
}

fn select_prom_host_demand(
    memory: &PreparedMemory<'static>,
    scrapes: usize,
) -> BridgeResult<(PreparedHostExecutionDemand, PreparedPanicConfig)> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "Prometheus host REGION_WEB refused");
    let usage = memory.usage(REGION_WEB).map_err(map_mem)?;
    let budget = usage.committed.get().saturating_sub(usage.active_backing.get());
    let mut connections = scrapes.max(1);
    while connections >= 1 {
        let demand = build_prom_host_demand(connections).map_err(map_mem)?;
        let panic_cfg = PreparedPanicConfig {
            slots: demand.panic_slots.max(4),
            bytes_per_message: Bytes::new(128),
            overflow: PanicMessageOverflow::Utf8Prefix,
        };
        if estimate_prom_host_bytes(&demand, panic_cfg)
            .is_ok_and(|need| need <= budget)
        {
            return Ok((demand, panic_cfg));
        }
        connections -= 1;
    }
    Err((
        MandrillStatus::MemoryUnderbudget,
        "REGION_WEB insufficient for Prometheus host execution demand",
    ))
}

fn prepare_prom_run_frames(
    memory: &PreparedMemory<'static>,
    demand: &PreparedHostExecutionDemand,
) -> Result<RunFrames, MemoryError> {
    let groups =
        NonZeroUsize::new(demand.child_cancellation_groups).unwrap_or(NonZeroUsize::MIN);
    let links =
        NonZeroUsize::new(demand.child_cancellation_links_per_group).unwrap_or(NonZeroUsize::MIN);
    RunFrames::new(
        memory.frames(REGION_WEB, demand.work_frames, demand.work_frame_layout)?,
        memory.frames(
            REGION_WEB,
            demand.cleanup_run_frames,
            demand.cleanup_run_frame_layout,
        )?,
    )
    .and_then(|rf| {
        rf.with_cancellation(
            memory,
            REGION_WEB,
            demand.detached_cancellation_slots,
            demand.cancellation_listeners_per_slot,
        )
    })
    .and_then(|rf| {
        rf.with_child_cancellation_groups(
            memory,
            REGION_WEB,
            demand.child_cancellation_nodes,
            demand.cancellation_listeners_per_slot,
            groups,
            links,
        )
    })
}

fn prepare_prom_host_scope(
    memory: &PreparedMemory<'static>,
    scrapes: usize,
) -> BridgeResult<(
    EffectConstruction<PromHostEnv, ServerError>,
    PreparedScopedExecution<ServerError>,
    RunFrames,
)> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "Prometheus host REGION_WEB refused");
    let (demand, panic_cfg) = select_prom_host_demand(memory, scrapes)?;
    let recipes = memory
        .frames(REGION_WEB, demand.recipe_frames, demand.recipe_frame_layout)
        .map_err(map_mem)?;
    let run_frames = prepare_prom_run_frames(memory, &demand).map_err(map_mem)?;
    let listeners = demand.cleanup_return_listeners.max(2);
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<ServerError>::prepare_with_return_listeners(
            memory,
            REGION_WEB,
            demand.cleanup_buffers,
            demand.cleanup_entries_per_buffer,
            listeners,
        )
        .map_err(map_mem)?,
        memory
            .frames_with_return_listeners(
                REGION_WEB,
                demand.cleanup_buffers,
                demand.cleanup_frame_layout,
                listeners,
            )
            .map_err(map_mem)?,
    );
    let panics = PreparedPanicPool::prepare(memory, REGION_WEB, panic_cfg).map_err(map_mem)?;
    let pool = effect_scope! {
        prepare_pool;
        memory: memory,
        metadata: REGION_WEB,
        scopes: demand.scopes,
        limits: demand.scope_limits,
        callbacks: memory
            .frames(
                REGION_WEB,
                demand.scope_callback_frames,
                demand.scope_callback_frame_layout,
            )
            .map_err(map_mem)?,
        cleanup: cleanup,
        panic_diagnostics: panics,
    }
    .map_err(map_mem)?;
    let execution = effect_scope! {
        prepare_execution;
        scopes: &pool,
        frames: &run_frames,
    }
    .map_err(map_mem)?;
    let storage = effect! {
        construction;
        pool: &recipes,
        on_capacity: ServerError::Memory,
    }
    .map_err(map_mem)?;
    Ok((storage, execution, run_frames))
}

fn build_prom_host_effect(
    storage: &EffectConstruction<PromHostEnv, ServerError>,
    execution: &PreparedScopedExecution<ServerError>,
    args: PromHostLaunchArgs,
    output: PreparedMetricsOutput<ServerError>,
    env: &Arc<MandrillRuntimeEnv>,
    port_ready: &Deferred<u16, (MandrillStatus, &'static str)>,
    stop_signal: &Cancellation,
) -> BridgeResult<Effect<(), ServerError, PromHostEnv>> {
    let policy = server! {
        policy;
        body_policy: BodyPolicy {
            frames: NonZeroUsize::MIN.saturating_add(3),
            chunk_bytes: NonZeroUsize::MIN.saturating_add(4095),
        },
        host_policy: HostPolicy {
            drain: Duration::from_secs(1),
        },
        native_error: core::convert::identity,
        on_error: |err: ServerError| {
            effect_sync! {
                once;
                body: move || {
                    let mut resp = http::Response::new(effect_server::native::axum::body::Body::from(
                        HttpBytes::from(format!("{err}")),
                    ));
                    *resp.status_mut() = StatusCode::INTERNAL_SERVER_ERROR;
                    reply! { native(resp) }
                },
            }
        },
    };
    let port_for_host = port_ready.clone();
    let stop_for_host = stop_signal
        .try_clone()
        .map_err(|e| (map_memory_status(e), "Prometheus stop clone refused"))?;
    let env_for_host = Arc::clone(env);
    with_prepared_prometheus_host(
        storage,
        execution,
        policy,
        args.exposure,
        args.protocols,
        &args.scrape_path,
        (args.registry, args.max_bytes, output),
        |err| ServerError::Invalid(err.to_string()),
        move |host: ServerHost| {
            let port_for_host = port_for_host.clone();
            let stop_for_host = stop_for_host.try_clone().ok();
            let env_for_host = Arc::clone(&env_for_host);
            effect_future! {
                once;
                body: move |_cancel| async move {
                    let _ = env_for_host
                        .complete_deferred_now(&port_for_host, Exit::Success(host.address.port()));
                    if let Some(cancel) = stop_for_host {
                        let _ = cancel.cancelled().await;
                    }
                },
            }
        },
    )
    .map_err(|_| (MandrillStatus::InvalidConfig, "failed constructing Prometheus host"))
}

fn start_prepared_prom_host(
    rt: &MandrillRuntimeInner,
    args: PromHostLaunchArgs,
) -> BridgeResult<(LivePromHost, u16)> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "Prometheus host REGION_WEB refused");
    let output = PreparedMetricsOutput::<ServerError>::prepare(
        &rt.memory,
        REGION_WEB,
        args.scrapes,
        Bytes::new(args.max_bytes.get()),
        ServerError::Memory,
    )
    .map_err(map_mem)?;
    let (storage, execution, run_frames) = prepare_prom_host_scope(&rt.memory, args.scrapes)?;
    let port_ready = Deferred::<u16, (MandrillStatus, &'static str)>::new();
    let stop_signal = Cancellation::try_new().map_err(map_mem)?;
    let host_eff = build_prom_host_effect(
        &storage,
        &execution,
        args,
        output,
        &rt.env,
        &port_ready,
        &stop_signal,
    )?;
    let host_env = Arc::new(PromHostEnv {
        cancellation: rt.env.cancellation.try_clone().map_err(map_mem)?,
        tasks: rt.env.tasks.try_clone().map_err(map_mem)?,
    });
    let env_done = Arc::clone(&rt.env);
    let ready_err = port_ready.clone();
    let (trace_hi, trace_lo, span_id) = rt.env.current_trace_ids();
    let inflight = crate::event_ring::InFlightGuard::begin_actor(
        Arc::clone(&rt.env),
        crate::event_ring::InFlightMeta {
            op_id: rt.env.next_actor_op_id(),
            subsystem: "web",
            label: "prometheus_host_actor",
            resource_id: 0,
            trace_id_hi: trace_hi,
            trace_id_lo: trace_lo,
            span_id,
        },
    );
    let join_handle = rt.env.spawn_tracked_handle(async move {
        let _inflight = inflight;
        let exit = effect! {
            run_with_frames;
            program: host_eff,
            environment: host_env,
            frames: run_frames,
        }
        .await;
        let err = match exit {
            Exit::Success(()) => (MandrillStatus::Closed, "Prometheus host exited early"),
            Exit::Fail(_) => (MandrillStatus::IoError, "Prometheus host bind/serve failed"),
            Exit::Interrupted => (MandrillStatus::Cancelled, "Prometheus host interrupted"),
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                (MandrillStatus::InternalDefect, "Prometheus host defect")
            }
        };
        let _ = env_done.complete_deferred_now(&ready_err, Exit::Fail(err));
    });
    let bound_port = await_actor_startup(
        &rt.env,
        &port_ready,
        &stop_signal,
        &join_handle,
        "timed out starting Prometheus host",
        "Prometheus start cancelled",
        "Prometheus start defect",
    )?;
    Ok((
        LivePromHost {
            stop_signal,
            join_handle: Some(join_handle),
        },
        bound_port,
    ))
}
