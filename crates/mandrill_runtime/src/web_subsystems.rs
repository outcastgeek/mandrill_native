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
use crate::event_ring::StackFmt;
use crate::ffi::{
    BridgeResult, RegionalHandleTable, RegionalMap, map_memory_status, read_slice_utf8,
};
use crate::memory::REGION_WEB;
use crate::otel::ServiceNameSlot;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner, TrackedTask};
use crate::tokio_ops::{await_with_prepared_timeout, map_clock_err};
use effect::memory::{Bytes, MemoryError, MetadataLock, PreparedMemory, RegionAllocator, RunFrames};
use effect::persistence::{
    HasRateLimitStore, MemoryRateLimitError, MemoryRateLimitStore, RateLimitDecision,
    RateLimitError, RateLimitPeriod, RateLimitPolicy, RateLimitStoreCapacity, RateLimiter,
    UtcMillis,
};
use effect::{
    AdmissionError, CacheCapacity, Cancellation, Deferred, DependencyCacheError, Effect,
    EffectConstruction, EffectEnvironment, Exit, GaugeValue, JsonValue, KeyDomain, KeyNamespace,
    KeySegment, LogLevel, MetricKind, MetricValue, PanicMessageOverflow, PreparedAdmissionError,
    PreparedCacheCapacity, PreparedCacheRefusals, PreparedCleanupConfig, PreparedCleanupPool,
    PreparedPanicConfig, PreparedPanicPool, PreparedProviderAdmission, PreparedScopeLimits,
    PreparedScopedExecution, Scope, SharedValue, StableKey, effect, effect_fail,
    effect_from_result, effect_future, effect_map, effect_provide_some, effect_scope, effect_sync,
    effect_try_future, effect_try_sync, memory_write,
};
use effect_tracing::SinkFieldValue;
use effect_server::native::axum::body::Body;
use effect_server::native::bytes::Bytes as HttpBytes;
use effect_server::native::http::{self, HeaderMap, HeaderName, HeaderValue, Method, StatusCode};
use effect_server::partition_demand::{
    frame_pool_demand, layout_envelope, prepared_cleanup_pool_demand, prepared_panic_pool_demand,
    run_frames_demand,
};
use effect_server::{
    BodyPolicy, HostPolicy, HtmlContent, HttpProtocols, PreparedHostCapacity,
    PreparedHostExecutionDemand, PreparedRequestControlCapacity, Request, Route, Router, Server,
    ServerError, ServerHost, SsePolicy, reply, router, server,
};
use effect_server_web::admission::{
    AdmissionClass, Maintenance, MaintenanceMode, RetryAfter, SessionAdmission, enforce_rate,
};
use effect_server_web::application::PreparedWeb;
use effect_server_web::availability::{
    Availability, AvailabilityError, AvailabilityPaths, AvailabilityScopes, CollectionFailure,
    PreparedAvailability, ProbeDeadlines, ProbeFailure, ProbeRole, SignalState,
};
use effect_server_web::cache::{
    DependentReadThrough, LoadAdmission, PreparedDependentReadThroughStorage, Retain, Retention,
};
use effect_server_web::dashboard::{
    DashboardPage, DashboardPolicy, DashboardPresentation, FRAGMENT_TARGET, OperatorAccess,
    PreparedDashboardOutput, ProtectedDashboard,
};
use effect_server_web::database as web_database;
use effect_server_web::diagnostics::{
    DiagnosticsError, Measurement, OperationTracker, PreparedDiagnostics, RuntimeSampler,
    RuntimeSnapshot, process as sample_process_effect, snapshot_process,
};
use effect_server_web::identity as web_identity;
use effect_server_web::management::prometheus::{
    Encoder, Gauge, GaugeVec, Histogram, HistogramOpts, HistogramVec, IntCounter, IntCounterVec,
    Opts, Registry, TextEncoder,
};
use effect_server_web::management::{
    LoopbackExposure, PreparedMetricsOutput, prometheus_host_execution_demand,
    with_prepared_prometheus_host,
};
use effect_server_web::output_cache::{FiniteOutputPolicy, OutputCacheDefinition};
use effect_server_web::rendering::prepared_html_into;
use effect_server_web::{WebError, availability, dependent_read_through, web};
use effect_sql::sqlx::{PreparedTursoRowsCapacity, PreparedTursoRowsPool};
use effect_sql::{
    PreparedNativeRowsError, PreparedSqlSessionCapacity, SqlClient, SqlError, sql,
};
use effect_tokio::{TokioClock, TokioTasks};
use std::alloc::Layout;
use std::future::Future;
use std::net::SocketAddr;
use std::num::{NonZeroU64, NonZeroUsize};
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::task::{Context, Poll};
use std::time::{Duration, Instant, UNIX_EPOCH};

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

pub type OutputCacheLookupEffect = (
    Effect<Option<CachedHttpResponse>, OutputCacheError, MandrillRuntimeEnv>,
    RunFrames,
);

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

struct ActorExitFuture<F, OnExit> {
    run: Pin<Box<F>>,
    on_exit: Option<OnExit>,
    _inflight: crate::event_ring::InFlightGuard,
}

impl<F, OnExit> Future for ActorExitFuture<F, OnExit>
where
    F: Future,
    OnExit: FnOnce(F::Output) + Unpin,
{
    type Output = ();

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        match self.run.as_mut().poll(cx) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(exit) => {
                if let Some(finish) = self.on_exit.take() {
                    finish(exit);
                }
                Poll::Ready(())
            }
        }
    }
}

struct OutputCacheCounters {
    hits: AtomicU64,
    misses: AtomicU64,
    bypasses: AtomicU64,
    invalidations: AtomicU64,
    entries_approx: AtomicU64,
    generation: AtomicU64,
}

impl OutputCacheCounters {
    const fn new() -> Self {
        Self {
            hits: AtomicU64::new(0),
            misses: AtomicU64::new(0),
            bypasses: AtomicU64::new(0),
            invalidations: AtomicU64::new(0),
            entries_approx: AtomicU64::new(0),
            generation: AtomicU64::new(0),
        }
    }
}

/// Partition-isolated regional `OutputCache` + `DependentReadThrough` subsystem.
pub struct OutputCacheSubsystem {
    env: Arc<MandrillRuntimeEnv>,
    live: MetadataLock<Option<LiveOutputCache>>,
    counters: Arc<OutputCacheCounters>,
}

impl OutputCacheSubsystem {
    #[must_use]
    pub fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        Self {
            env,
            live: MetadataLock::new(None),
            counters: Arc::new(OutputCacheCounters::new()),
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
        self.counters.hits.store(0, Ordering::Release);
        self.counters.misses.store(0, Ordering::Release);
        self.counters.bypasses.store(0, Ordering::Release);
        self.counters.invalidations.store(0, Ordering::Release);
        self.counters.entries_approx.store(0, Ordering::Release);
        let _ = self.counters.generation.fetch_add(1, Ordering::AcqRel);
        Ok(())
    }

    #[must_use]
    pub fn stats(&self) -> MandrillOutputCacheStats {
        MandrillOutputCacheStats {
            hits: self.counters.hits.load(Ordering::Acquire),
            misses: self.counters.misses.load(Ordering::Acquire),
            bypasses: self.counters.bypasses.load(Ordering::Acquire),
            invalidations: self.counters.invalidations.load(Ordering::Acquire),
            entries: self.counters.entries_approx.load(Ordering::Acquire),
            generation: self.counters.generation.load(Ordering::Acquire),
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
                let _ = self.counters.invalidations.fetch_add(1, Ordering::AcqRel);
                let _ = self.counters.generation.fetch_add(1, Ordering::AcqRel);
                let evicted =
                    i64::try_from(self.counters.entries_approx.load(Ordering::Acquire))
                        .unwrap_or(i64::MAX);
                self.env.otel_emit_borrowed(
                    LogLevel::Debug,
                    "effect_server_web::output_cache",
                    "web.output_cache.invalidated",
                    &[
                        ("tag", SinkFieldValue::Str(dep)),
                        ("evicted", SinkFieldValue::I64(evicted)),
                    ],
                );
                Ok(())
            }
            Exit::Fail(_) => Err((MandrillStatus::InternalDefect, "cache invalidation failed")),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "cache invalidation cancelled")),
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "cache invalidation defect"))
            }
        }
    }

    /// Construct a lazy `Effect` checking `DependentReadThrough` for a cached HTTP response.
    #[must_use]
    pub fn lookup_request_effect(
        &self,
        method: &Method,
        path: &str,
        query: Option<&str>,
        headers: &HeaderMap,
    ) -> Option<OutputCacheLookupEffect> {
        let handle = self.live.with(|slot| {
            slot.as_ref()
                .map(|l| (l.policy.clone(), l.cache.try_clone(), l.run_frames.try_clone()))
        })?;
        let (policy, cache_res, frames_res) = handle;
        if !is_request_cache_eligible(&policy, method, query, headers) {
            let _ = self.counters.bypasses.fetch_add(1, Ordering::AcqRel);
            self.env.otel_record_metric_once(
                "web_output_cache_requests_total",
                MetricKind::Counter,
                &[("outcome", "bypass")],
                MetricValue::Counter(1),
            );
            return None;
        }
        let key = build_output_key(&policy, path, query, headers)?;
        let cache = cache_res.ok()?;
        let frames = frames_res.ok()?;
        let counters = Arc::clone(&self.counters);
        let env_tel = Arc::clone(&self.env);
        let policy_name = policy.name;
        let eff = effect_map! {
            program: cache.try_get(key),
            map: move |found: Option<SharedValue<CachedHttpResponse>>| {
                let Some(shared) = found else {
                    env_tel.otel_record_metric_once(
                        "web_output_cache_requests_total",
                        MetricKind::Counter,
                        &[("outcome", "miss")],
                        MetricValue::Counter(1),
                    );
                    env_tel.otel_emit_borrowed(
                        LogLevel::Debug,
                        "effect_server_web::cache",
                        "web.read_through.miss",
                        &[("policy", SinkFieldValue::Str(policy_name.as_ref()))],
                    );
                    return None;
                };
                let resp = shared.with(Clone::clone).ok()?;
                let _ = counters.hits.fetch_add(1, Ordering::AcqRel);
                env_tel.otel_record_metric_once(
                    "web_output_cache_requests_total",
                    MetricKind::Counter,
                    &[("outcome", "hit")],
                    MetricValue::Counter(1),
                );
                Some(resp)
            },
        };
        Some((eff, frames))
    }

    /// Construct a lazy `Effect` storing a cache-eligible finite HTTP response with dependencies.
    #[must_use]
    pub fn store_response_effect(
        &self,
        method: &Method,
        path: &str,
        query: Option<&str>,
        req_headers: &HeaderMap,
        resp: &CachedHttpResponse,
    ) -> Option<(
        Effect<(), OutputCacheError, MandrillRuntimeEnv>,
        RunFrames,
    )> {
        let handle = self.live.with(|slot| {
            slot.as_ref().map(|l| {
                (
                    l.policy.clone(),
                    l.max_dependencies,
                    l.cache.try_clone(),
                    l.run_frames.try_clone(),
                )
            })
        })?;
        let (policy, max_deps, cache_res, frames_res) = handle;
        if !is_request_cache_eligible(&policy, method, query, req_headers)
            || !is_response_cache_eligible(&policy, resp)
        {
            let _ = self.counters.bypasses.fetch_add(1, Ordering::AcqRel);
            return None;
        }
        let Some(key) = build_output_key(&policy, path, query, req_headers) else {
            let _ = self.counters.bypasses.fetch_add(1, Ordering::AcqRel);
            return None;
        };
        let cache = cache_res.ok()?;
        let frames = frames_res.ok()?;
        let deps =
            collect_response_dependencies(policy.name.as_ref(), path, &resp.headers, max_deps);
        let counters = Arc::clone(&self.counters);
        let max_e = u64::try_from(policy.entries.get()).unwrap_or(u64::MAX);
        let eff = effect_map! {
            program: cache.set(key, resp.clone(), deps),
            map: move |()| {
                let _ = counters.misses.fetch_add(1, Ordering::AcqRel);
                let cur = counters.entries_approx.load(Ordering::Acquire);
                if cur < max_e {
                    let _ = counters.entries_approx.fetch_add(1, Ordering::AcqRel);
                }
            },
        };
        Some((eff, frames))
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
    let wait_res = await_deferred_framed(env, ready, timeout_msg, cancel_msg, defect_msg);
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

fn await_deferred_framed<H: Send + 'static>(
    env: &Arc<MandrillRuntimeEnv>,
    ready: &Deferred<H, (MandrillStatus, &'static str)>,
    timeout_msg: &'static str,
    cancel_msg: &'static str,
    defect_msg: &'static str,
) -> BridgeResult<H> {
    let sleep = env
        .prepared_clock
        .reserve_sleep(Duration::from_secs(3))
        .map_err(|err| (map_clock_err(&err), "actor startup timeout sleep refused"))?;
    let ready_wait = ready.clone();
    let env_wait = Arc::clone(env);
    let eff: Effect<H, (MandrillStatus, &'static str), MandrillRuntimeEnv> = effect_try_future! {
        once;
        body: move |cancel| async move {
            let wait_cancel = cancel
                .try_clone()
                .map_err(|e| (map_memory_status(e), "actor startup cancel clone failed"))?;
            let open_exit = await_with_prepared_timeout(
                env_wait.await_deferred(&ready_wait, wait_cancel),
                sleep,
                cancel,
            )
            .await
            .map_err(|st| {
                if st == MandrillStatus::Cancelled {
                    (MandrillStatus::Cancelled, cancel_msg)
                } else {
                    (MandrillStatus::Timeout, timeout_msg)
                }
            })?;
            match open_exit {
                Exit::Success(val) => Ok(val),
                Exit::Fail(err) => Err(err),
                Exit::Interrupted => Err((MandrillStatus::Cancelled, cancel_msg)),
                Exit::Die(_) | Exit::FinalizationFailed(_) => {
                    Err((MandrillStatus::InternalDefect, defect_msg))
                }
            }
        },
        on_error: core::convert::identity,
    };
    let exit = env
        .block_on_framed(&eff)
        .map_err(|e| (map_memory_status(e), "actor startup frame reservation refused"))?;
    match exit {
        Exit::Success(val) => Ok(val),
        Exit::Fail(err) => Err(err),
        Exit::Interrupted => Err((MandrillStatus::Cancelled, cancel_msg)),
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            Err((MandrillStatus::InternalDefect, defect_msg))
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
    let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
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
    let run_fut = effect! {
        run_with_frames;
        program: lifecycle,
        environment: Arc::clone(&env_task),
        frames: actor_frames,
    };
    let join_handle = rt.env.spawn_tracked_handle(ActorExitFuture {
        run: Box::pin(run_fut),
        on_exit: Some(move |exit| {
            let msg = match exit {
                Exit::Success(()) => (MandrillStatus::Closed, "output cache actor exited early"),
                Exit::Fail(_) => (MandrillStatus::InternalDefect, "output cache scope failed"),
                Exit::Interrupted => (MandrillStatus::Cancelled, "output cache actor interrupted"),
                Exit::Die(_) | Exit::FinalizationFailed(_) => {
                    (MandrillStatus::InternalDefect, "output cache actor defect")
                }
            };
            let _ = env_task.complete_deferred_now(&ready_err, Exit::Fail(msg));
        }),
        _inflight: inflight,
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

pub type OutputCacheError = SharedValue<DependencyCacheError<WebError>>;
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
    let mut path_dep = String::with_capacity(path.len().saturating_add(5));
    let _ = memory_write! {
        into: path_dep,
        format: format_args!("path:{path}"),
    };
    if deps.len() < limit && !deps.iter().any(|d| d == &path_dep) {
        deps.push(path_dep);
    }
    let mut policy_dep = String::with_capacity(policy_name.len().saturating_add(7));
    let _ = memory_write! {
        into: policy_dep,
        format: format_args!("policy:{policy_name}"),
    };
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
    retry_after_s: u64,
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
                retry_after_s: retry_after_secs,
            });
        });
        let enabled = !matches!(mode, MaintenanceMode::Open);
        let retry_i64 = i64::try_from(retry_after_secs).unwrap_or(i64::MAX);
        self.env.otel_emit_borrowed(
            LogLevel::Info,
            "effect_server_web::management",
            "web.maintenance.changed",
            &[
                ("enabled", SinkFieldValue::Bool(enabled)),
                ("retry_after_s", SinkFieldValue::I64(retry_i64)),
            ],
        );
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
                    m.retry_after_s,
                )
            })
        });
        let Some((ctrl_res, storage_res, frames_res, retry_after_s)) = handle else {
            return Err((MandrillStatus::NotFound, "maintenance not initialized"));
        };
        let ctrl = ctrl_res.map_err(|e| (map_memory_status(e), "maintenance clone refused"))?;
        let storage = storage_res.map_err(|e| (map_memory_status(e), "maintenance storage refused"))?;
        let frames = frames_res.map_err(|e| (map_memory_status(e), "maintenance frames refused"))?;
        let eff = ctrl.set(&storage, parsed);
        match self.env.block_on_with_frames(&eff, frames) {
            Exit::Success(()) => {
                let enabled = !matches!(parsed, MaintenanceMode::Open);
                let retry_i64 = i64::try_from(retry_after_s).unwrap_or(i64::MAX);
                self.env.otel_emit_borrowed(
                    LogLevel::Info,
                    "effect_server_web::management",
                    "web.maintenance.changed",
                    &[
                        ("enabled", SinkFieldValue::Bool(enabled)),
                        ("retry_after_s", SinkFieldValue::I64(retry_i64)),
                    ],
                );
                Ok(())
            }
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
                self.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect_server_web::admission",
                    "web.admission.saturated",
                    &[
                        ("active", SinkFieldValue::I64(0_i64)),
                        ("max", SinkFieldValue::I64(0_i64)),
                        ("outcome", SinkFieldValue::Str("shed_503")),
                    ],
                );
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

/// Lazy hook action for standard availability probe endpoints (`/health`, `/ready`, `/live`).
pub enum AvailabilityHookAction {
    Ready(AvailabilityReportResult),
    Run(
        Effect<BridgeResult<AvailabilityReportResult>, AvailabilityError, MandrillRuntimeEnv>,
        RunFrames,
    ),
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

    /// Construct a lazy `Effect` (or immediate healthy report) for a standard availability path.
    #[must_use]
    pub fn standard_path_effect(&self, path: &str) -> Option<AvailabilityHookAction> {
        let paths = AvailabilityPaths::standard();
        let (_, role) = paths.entries().into_iter().find(|(p, _)| *p == path)?;
        let snapshot = self.live.with(|slot| {
            slot.as_ref().map(|a| {
                let target = match role {
                    ProbeRole::Readiness => Some(a.readiness.try_clone()),
                    ProbeRole::Health => a.health.as_ref().map(Availability::try_clone),
                    ProbeRole::Liveness => a.liveness.as_ref().map(Availability::try_clone),
                };
                (target, a.service.clone(), a.run_frames.try_clone())
            })
        })?;
        let (target_opt, service, frames_res) = snapshot;
        let Some(avail_res) = target_opt else {
            return Some(AvailabilityHookAction::Ready(empty_healthy_report(
                &service, role,
            )));
        };
        let avail = avail_res.ok()?;
        let frames = frames_res.ok()?;
        let eff = effect_map! {
            program: avail.reply(role),
            map: decode_availability_reply,
        };
        Some(AvailabilityHookAction::Run(eff, frames))
    }

    fn record_probe_telemetry(
        &self,
        probe_name: &'static str,
        dur_ms: f64,
        res: &BridgeResult<AvailabilityReportResult>,
    ) {
        match res {
            Ok(rep) if rep.http_status == 200 => {
                self.env.otel_record_metric_once(
                    "web_probe_up",
                    MetricKind::Gauge,
                    &[("probe", probe_name)],
                    MetricValue::Gauge(GaugeValue::Float(1.0)),
                );
            }
            Ok(rep) => {
                let err_status = rep.http_status;
                self.env.otel_record_metric_once(
                    "web_probe_up",
                    MetricKind::Gauge,
                    &[("probe", probe_name)],
                    MetricValue::Gauge(GaugeValue::Float(0.0)),
                );
                self.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect_server_web::availability",
                    "web.probe.unhealthy",
                    &[
                        ("probe", SinkFieldValue::Str(probe_name)),
                        ("check", SinkFieldValue::Str(probe_name)),
                        ("err", SinkFieldValue::I64(i64::from(err_status))),
                        ("dur_ms", SinkFieldValue::F64(dur_ms)),
                    ],
                );
            }
            Err((_, err_msg)) => {
                let err_str = *err_msg;
                self.env.otel_record_metric_once(
                    "web_probe_up",
                    MetricKind::Gauge,
                    &[("probe", probe_name)],
                    MetricValue::Gauge(GaugeValue::Float(0.0)),
                );
                self.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect_server_web::availability",
                    "web.probe.unhealthy",
                    &[
                        ("probe", SinkFieldValue::Str(probe_name)),
                        ("check", SinkFieldValue::Str(probe_name)),
                        ("err", SinkFieldValue::Str(err_str)),
                        ("dur_ms", SinkFieldValue::F64(dur_ms)),
                    ],
                );
            }
        }
    }

    fn collect_role_report(&self, role: ProbeRole) -> BridgeResult<AvailabilityReportResult> {
        let started = Instant::now();
        let probe_name = match role {
            ProbeRole::Readiness => "readiness",
            ProbeRole::Health => "health",
            ProbeRole::Liveness => "liveness",
        };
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
            self.env.otel_record_metric_once(
                "web_probe_up",
                MetricKind::Gauge,
                &[("probe", probe_name)],
                MetricValue::Gauge(GaugeValue::Float(1.0)),
            );
            return Ok(empty_healthy_report(&service, role));
        };
        let avail = avail_res.map_err(|e| (map_memory_status(e), "availability clone refused"))?;
        let frames = frames_res.map_err(|e| (map_memory_status(e), "availability frames refused"))?;
        let reply_eff = avail.reply(role);
        let exit = self.env.block_on_with_frames(&reply_eff, frames);
        let dur_ms = started.elapsed().as_secs_f64() * 1000.0;
        let res = decode_availability_exit(exit);
        self.record_probe_telemetry(probe_name, dur_ms, &res);
        res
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
    let max_probes = NonZeroUsize::new(r_count.max(h_count).max(l_count))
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
    let mut json = String::with_capacity(service.len().saturating_add(96));
    let _ = memory_write! {
        into: json,
        format: format_args!(
            "{{\"service\":\"{service}\",\"role\":\"{role_name}\",\"acceptingTraffic\":true,\"degraded\":false,\"signals\":[]}}"
        ),
    };
    AvailabilityReportResult {
        http_status: 200,
        accepting_traffic: true,
        degraded: false,
        json,
    }
}

fn decode_availability_reply(
    rep: effect_server::Reply<AvailabilityError, MandrillRuntimeEnv>,
) -> BridgeResult<AvailabilityReportResult> {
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
    decode_availability_reply(rep)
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

fn runtime_snapshot_to_abi(snap: RuntimeSnapshot) -> MandrillDiagnosticsSnapshot {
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
    MandrillDiagnosticsSnapshot {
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
    }
}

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
        Ok(runtime_snapshot_to_abi(snap))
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

/// Prometheus registry (unlabeled + labeled counters/gauges/histograms) & loopback scrape host,
/// with all 6 metric registries backed strictly by `RegionalMap` in `REGION_WEB`.
pub struct PrometheusSubsystem {
    env: Arc<MandrillRuntimeEnv>,
    alloc: Option<RegionAllocator<'static>>,
    registry: MetadataLock<Registry>,
    counters: RegionalMap<String, IntCounter>,
    counter_vecs: RegionalMap<String, (Vec<String>, IntCounterVec)>,
    gauges: RegionalMap<String, Gauge>,
    gauge_vecs: RegionalMap<String, (Vec<String>, GaugeVec)>,
    histograms: RegionalMap<String, Histogram>,
    histogram_vecs: RegionalMap<String, (Vec<String>, HistogramVec)>,
    host: MetadataLock<Option<LivePromHost>>,
}

impl PrometheusSubsystem {
    #[must_use]
    pub fn new(env: Arc<MandrillRuntimeEnv>, alloc: Option<RegionAllocator<'static>>) -> Self {
        Self {
            env,
            alloc,
            registry: MetadataLock::new(Registry::new()),
            counters: RegionalMap::new(),
            counter_vecs: RegionalMap::new(),
            gauges: RegionalMap::new(),
            gauge_vecs: RegionalMap::new(),
            histograms: RegionalMap::new(),
            histogram_vecs: RegionalMap::new(),
            host: MetadataLock::new(None),
        }
    }

    const fn require_alloc(&self) -> BridgeResult<&RegionAllocator<'static>> {
        match self.alloc.as_ref() {
            Some(a) => Ok(a),
            None => Err((MandrillStatus::SubsystemDisabled, "web partition disabled")),
        }
    }

    pub fn inc_counter(&self, name: &str, help: &str, delta: u64) -> BridgeResult<()> {
        if name.is_empty() {
            return Err((MandrillStatus::InvalidArg, "empty Prometheus metric name"));
        }
        let hit = self.counters.with_entries(|entries| {
            entries.iter().find(|(k, _)| k == name).map(|(_, c)| {
                c.inc_by(delta);
            })
        });
        if hit.is_some() {
            return Ok(());
        }
        let alloc = self.require_alloc()?;
        let cap = self.env.handle_capacity();
        self.registry.with(|registry| {
            if self
                .counters
                .with_entries(|entries| {
                    entries.iter().find(|(k, _)| k == name).map(|(_, c)| {
                        c.inc_by(delta);
                    })
                })
                .is_some()
            {
                return Ok(());
            }
            let help_str = if help.is_empty() { name } else { help };
            let counter = IntCounter::with_opts(Opts::new(name, help_str))
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus metric name"))?;
            registry
                .register(Box::new(counter.clone()))
                .map_err(|_| (MandrillStatus::Conflict, "Prometheus metric already registered"))?;
            if let Err(err) = self.counters.insert_in(
                alloc,
                cap,
                name.to_owned(),
                counter.clone(),
                "Prometheus counter regional map refused",
            ) {
                let _ = registry.unregister(Box::new(counter));
                return Err(err);
            }
            counter.inc_by(delta);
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
        if let Some(res) = apply_labeled_counter(&self.counter_vecs, name, &names, &vals, delta) {
            return res;
        }
        let alloc = self.require_alloc()?;
        let cap = self.env.handle_capacity();
        self.registry.with(|registry| {
            if let Some(res) = apply_labeled_counter(&self.counter_vecs, name, &names, &vals, delta)
            {
                return res;
            }
            let help_str = if help.is_empty() { name } else { help };
            let vec = IntCounterVec::new(Opts::new(name, help_str), &names)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus counter vec"))?;
            let metric = vec
                .get_metric_with_label_values(&vals)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus label values"))?;
            registry
                .register(Box::new(vec.clone()))
                .map_err(|_| (MandrillStatus::Conflict, "Prometheus metric already registered"))?;
            let owned_names = names.into_iter().map(str::to_owned).collect();
            if let Err(err) = self.counter_vecs.insert_in(
                alloc,
                cap,
                name.to_owned(),
                (owned_names, vec.clone()),
                "Prometheus counter vec regional map refused",
            ) {
                let _ = registry.unregister(Box::new(vec));
                return Err(err);
            }
            metric.inc_by(delta);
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
            self.set_gauge_unlabeled(name, help, value)
        } else {
            self.set_gauge_labeled(name, help, labels, value)
        }
    }

    fn set_gauge_unlabeled(&self, name: &str, help: &str, value: f64) -> BridgeResult<()> {
        let hit = self.gauges.with_entries(|entries| {
            entries.iter().find(|(k, _)| k == name).map(|(_, g)| {
                g.set(value);
            })
        });
        if hit.is_some() {
            return Ok(());
        }
        let alloc = self.require_alloc()?;
        let cap = self.env.handle_capacity();
        self.registry.with(|registry| {
            if self
                .gauges
                .with_entries(|entries| {
                    entries.iter().find(|(k, _)| k == name).map(|(_, g)| {
                        g.set(value);
                    })
                })
                .is_some()
            {
                return Ok(());
            }
            let help_str = if help.is_empty() { name } else { help };
            let g = Gauge::with_opts(Opts::new(name, help_str))
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus gauge name"))?;
            registry
                .register(Box::new(g.clone()))
                .map_err(|_| (MandrillStatus::Conflict, "Prometheus gauge already registered"))?;
            if let Err(err) = self.gauges.insert_in(
                alloc,
                cap,
                name.to_owned(),
                g.clone(),
                "Prometheus gauge regional map refused",
            ) {
                let _ = registry.unregister(Box::new(g));
                return Err(err);
            }
            g.set(value);
            Ok(())
        })
    }

    fn set_gauge_labeled(
        &self,
        name: &str,
        help: &str,
        labels: &[(&str, &str)],
        value: f64,
    ) -> BridgeResult<()> {
        let (names, vals) = extract_metric_labels(name, labels)?;
        if let Some(res) = apply_labeled_gauge(&self.gauge_vecs, name, &names, &vals, value) {
            return res;
        }
        let alloc = self.require_alloc()?;
        let cap = self.env.handle_capacity();
        self.registry.with(|registry| {
            if let Some(res) = apply_labeled_gauge(&self.gauge_vecs, name, &names, &vals, value) {
                return res;
            }
            let help_str = if help.is_empty() { name } else { help };
            let vec = GaugeVec::new(Opts::new(name, help_str), &names)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus gauge vec"))?;
            let m = vec
                .get_metric_with_label_values(&vals)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus gauge values"))?;
            registry
                .register(Box::new(vec.clone()))
                .map_err(|_| (MandrillStatus::Conflict, "Prometheus gauge already registered"))?;
            let owned_names = names.into_iter().map(str::to_owned).collect();
            if let Err(err) = self.gauge_vecs.insert_in(
                alloc,
                cap,
                name.to_owned(),
                (owned_names, vec.clone()),
                "Prometheus gauge vec regional map refused",
            ) {
                let _ = registry.unregister(Box::new(vec));
                return Err(err);
            }
            m.set(value);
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
            self.observe_histogram_unlabeled(name, help, buckets, value)
        } else {
            self.observe_histogram_labeled(name, help, labels, buckets, value)
        }
    }

    fn observe_histogram_labeled(
        &self,
        name: &str,
        help: &str,
        labels: &[(&str, &str)],
        buckets: &[f64],
        value: f64,
    ) -> BridgeResult<()> {
        let (names, vals) = extract_metric_labels(name, labels)?;
        if let Some(res) = apply_labeled_histogram(&self.histogram_vecs, name, &names, &vals, value)
        {
            return res;
        }
        let alloc = self.require_alloc()?;
        let cap = self.env.handle_capacity();
        self.registry.with(|registry| {
            if let Some(res) =
                apply_labeled_histogram(&self.histogram_vecs, name, &names, &vals, value)
            {
                return res;
            }
            let opts = build_histogram_opts(name, help, buckets);
            let vec = HistogramVec::new(opts, &names)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus histogram vec"))?;
            let m = vec
                .get_metric_with_label_values(&vals)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid histogram label values"))?;
            registry
                .register(Box::new(vec.clone()))
                .map_err(|_| (MandrillStatus::Conflict, "Prometheus histogram registered"))?;
            let owned_names = names.into_iter().map(str::to_owned).collect();
            if let Err(err) = self.histogram_vecs.insert_in(
                alloc,
                cap,
                name.to_owned(),
                (owned_names, vec.clone()),
                "Prometheus histogram vec regional map refused",
            ) {
                let _ = registry.unregister(Box::new(vec));
                return Err(err);
            }
            m.observe(value);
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
        let hit = self.histograms.with_entries(|entries| {
            entries.iter().find(|(k, _)| k == name).map(|(_, h)| {
                h.observe(value);
            })
        });
        if hit.is_some() {
            return Ok(());
        }
        let alloc = self.require_alloc()?;
        let cap = self.env.handle_capacity();
        self.registry.with(|registry| {
            if self
                .histograms
                .with_entries(|entries| {
                    entries.iter().find(|(k, _)| k == name).map(|(_, h)| {
                        h.observe(value);
                    })
                })
                .is_some()
            {
                return Ok(());
            }
            let opts = build_histogram_opts(name, help, buckets);
            let h = Histogram::with_opts(opts)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus histogram"))?;
            registry
                .register(Box::new(h.clone()))
                .map_err(|_| (MandrillStatus::Conflict, "Prometheus histogram registered"))?;
            if let Err(err) = self.histograms.insert_in(
                alloc,
                cap,
                name.to_owned(),
                h.clone(),
                "Prometheus histogram regional map refused",
            ) {
                let _ = registry.unregister(Box::new(h));
                return Err(err);
            }
            h.observe(value);
            Ok(())
        })
    }

    pub fn scrape(&self) -> BridgeResult<String> {
        let families = self.registry.with(|r| r.gather());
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
        let registry = self.registry.with(|r| r.clone());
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
        self.counters.clear_and_release();
        self.counter_vecs.clear_and_release();
        self.gauges.clear_and_release();
        self.gauge_vecs.clear_and_release();
        self.histograms.clear_and_release();
        self.histogram_vecs.clear_and_release();
    }
}

fn apply_labeled_counter(
    map: &RegionalMap<String, (Vec<String>, IntCounterVec)>,
    name: &str,
    names: &[&str],
    vals: &[&str],
    delta: u64,
) -> Option<BridgeResult<()>> {
    map.with_entries(|entries| {
        let (_, (expected, vec)) = entries.iter().find(|(k, _)| k == name)?;
        if !labels_match(expected, names) {
            return Some(Err((
                MandrillStatus::InvalidArg,
                "mismatched Prometheus label names",
            )));
        }
        Some(
            vec.get_metric_with_label_values(vals)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus label values"))
                .map(|m| m.inc_by(delta)),
        )
    })
}

fn apply_labeled_gauge(
    map: &RegionalMap<String, (Vec<String>, GaugeVec)>,
    name: &str,
    names: &[&str],
    vals: &[&str],
    value: f64,
) -> Option<BridgeResult<()>> {
    map.with_entries(|entries| {
        let (_, (expected, vec)) = entries.iter().find(|(k, _)| k == name)?;
        if !labels_match(expected, names) {
            return Some(Err((
                MandrillStatus::InvalidArg,
                "mismatched Prometheus gauge labels",
            )));
        }
        Some(
            vec.get_metric_with_label_values(vals)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus gauge values"))
                .map(|m| m.set(value)),
        )
    })
}

fn apply_labeled_histogram(
    map: &RegionalMap<String, (Vec<String>, HistogramVec)>,
    name: &str,
    names: &[&str],
    vals: &[&str],
    value: f64,
) -> Option<BridgeResult<()>> {
    map.with_entries(|entries| {
        let (_, (expected, vec)) = entries.iter().find(|(k, _)| k == name)?;
        if !labels_match(expected, names) {
            return Some(Err((
                MandrillStatus::InvalidArg,
                "mismatched Prometheus histogram labels",
            )));
        }
        Some(
            vec.get_metric_with_label_values(vals)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid histogram label values"))
                .map(|m| m.observe(value)),
        )
    })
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
    let mut connections = NonZeroUsize::new(scrapes)
        .ok_or((
            MandrillStatus::InvalidConfig,
            "Prometheus max_concurrent_scrapes must be > 0",
        ))?
        .get();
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
                    let mut buf = StackFmt::<256>::new();
                    let _ = memory_write! {
                        into: buf,
                        format: format_args!("{err}"),
                    };
                    let mut resp = http::Response::new(effect_server::native::axum::body::Body::from(
                        HttpBytes::copy_from_slice(buf.as_str().as_bytes()),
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
    let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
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
    let run_fut = effect! {
        run_with_frames;
        program: host_eff,
        environment: host_env,
        frames: run_frames,
    };
    let join_handle = rt.env.spawn_tracked_handle(ActorExitFuture {
        run: Box::pin(run_fut),
        on_exit: Some(move |exit| {
            let err = match exit {
                Exit::Success(()) => (MandrillStatus::Closed, "Prometheus host exited early"),
                Exit::Fail(_) => (MandrillStatus::IoError, "Prometheus host bind/serve failed"),
                Exit::Interrupted => (MandrillStatus::Cancelled, "Prometheus host interrupted"),
                Exit::Die(_) | Exit::FinalizationFailed(_) => {
                    (MandrillStatus::InternalDefect, "Prometheus host defect")
                }
            };
            let _ = env_done.complete_deferred_now(&ready_err, Exit::Fail(err));
        }),
        _inflight: inflight,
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

// ===========================================================================
// 6. SessionAdmission (`effect_server_web::admission::SessionAdmission`)
// ===========================================================================

struct LiveSessionPermit {
    release_signal: Cancellation,
    join_handle: TrackedTask,
}

struct LiveSessionAdmission {
    owner: SessionAdmission,
    max_sessions: u32,
    storage: EffectConstruction<MandrillRuntimeEnv, MandrillStatus>,
    execution: PreparedScopedExecution<MandrillStatus>,
    run_frames: RunFrames,
}

/// Scoped regional `SessionAdmission` subsystem backed strictly by `REGION_WEB`.
pub struct SessionAdmissionSubsystem {
    env: Arc<MandrillRuntimeEnv>,
    alloc: Option<RegionAllocator<'static>>,
    live: MetadataLock<Option<LiveSessionAdmission>>,
    permits: RegionalHandleTable<LiveSessionPermit>,
    next_id: AtomicU64,
}

impl SessionAdmissionSubsystem {
    #[must_use]
    pub const fn new(
        env: Arc<MandrillRuntimeEnv>,
        alloc: Option<RegionAllocator<'static>>,
    ) -> Self {
        Self {
            env,
            alloc,
            live: MetadataLock::new(None),
            permits: RegionalHandleTable::new(),
            next_id: AtomicU64::new(1),
        }
    }

    const fn require_alloc(&self) -> BridgeResult<&RegionAllocator<'static>> {
        match self.alloc.as_ref() {
            Some(a) => Ok(a),
            None => Err((MandrillStatus::SubsystemDisabled, "web partition disabled")),
        }
    }

    pub fn init(&self, rt: &MandrillRuntimeInner, maximum: u32) -> BridgeResult<()> {
        let _ = self.require_alloc()?;
        if rt.memory.allocator(REGION_WEB).is_err() {
            return Err((MandrillStatus::SubsystemDisabled, "REGION_WEB is disabled"));
        }
        let max_nz = usize::try_from(maximum)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, "session admission maximum must be > 0"))?;
        self.shutdown();
        let map_mem = |e: MemoryError| (map_memory_status(e), "session admission REGION_WEB refused");
        let owner = SessionAdmission::prepare(&rt.memory, REGION_WEB, max_nz, 2).map_err(map_mem)?;
        let scope_slots = max_nz.get().min(64).saturating_add(2);
        let (storage, execution, run_frames) =
            prepare_session_admission_scope(&rt.memory, scope_slots)?;
        self.live.with(|slot| {
            *slot = Some(LiveSessionAdmission {
                owner,
                max_sessions: maximum,
                storage,
                execution,
                run_frames,
            });
        });
        Ok(())
    }

    pub fn acquire(&self) -> BridgeResult<u64> {
        let alloc = self.require_alloc()?;
        let handle = self.live.with(|slot| {
            slot.as_ref().map(|s| {
                (
                    s.owner.try_clone(),
                    s.max_sessions,
                    s.storage.try_clone(),
                    s.execution.try_clone(),
                    s.run_frames.try_clone(),
                )
            })
        });
        let Some((owner_res, max_sessions, storage_res, exec_res, frames_res)) = handle else {
            return Err((MandrillStatus::NotFound, "session admission not initialized"));
        };
        let map_mem = |e: MemoryError| (map_memory_status(e), "session admission clone refused");
        let owner = owner_res.map_err(map_mem)?;
        let owner_for_metric = owner.try_clone().map_err(map_mem)?;
        let storage = storage_res.map_err(map_mem)?;
        let execution = exec_res.map_err(map_mem)?;
        let frames = frames_res.map_err(map_mem)?;
        let release_signal = Cancellation::try_new().map_err(map_mem)?;
        let ready = Deferred::<(), (MandrillStatus, &'static str)>::new();
        let lifecycle = build_session_permit_lifecycle(
            owner,
            storage,
            &execution,
            ready.clone(),
            release_signal.try_clone().map_err(map_mem)?,
        );
        let join_handle = spawn_session_permit_actor(&self.env, &lifecycle, frames, ready.clone());
        if let Err(err) = await_actor_startup(
            &self.env,
            &ready,
            &release_signal,
            &join_handle,
            "timed out acquiring session permit",
            "session permit acquire cancelled",
            "session permit acquire defect",
        ) {
            let active_now = i64::try_from(owner_for_metric.active()).unwrap_or(i64::MAX);
            self.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_server_web::admission",
                "web.admission.saturated",
                &[
                    ("active", SinkFieldValue::I64(active_now)),
                    ("max", SinkFieldValue::I64(i64::from(max_sessions))),
                    ("outcome", SinkFieldValue::Str("shed_503")),
                ],
            );
            return Err(err);
        }
        let session_id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let permit = LiveSessionPermit {
            release_signal,
            join_handle,
        };
        match self.permits.try_insert_in(
            alloc,
            self.env.handle_capacity(),
            session_id,
            permit,
            "session permit table full",
        ) {
            Ok(_) => {
                let active_f64 = f64::from(u32::try_from(owner_for_metric.active()).unwrap_or(u32::MAX));
                self.env.otel_record_metric_once(
                    "web_admission_active",
                    MetricKind::Gauge,
                    &[],
                    MetricValue::Gauge(GaugeValue::Float(active_f64)),
                );
                Ok(session_id)
            }
            Err((st, msg, rejected)) => {
                release_session_permit(&self.env, &rejected);
                Err((st, msg))
            }
        }
    }

    pub fn release(&self, session_id: u64) -> BridgeResult<()> {
        let Some(permit) = self.permits.remove(&session_id) else {
            return Err((MandrillStatus::NotFound, "session permit not found"));
        };
        release_session_permit(&self.env, &permit);
        if let Ok(active) = self.active() {
            let active_f64 = f64::from(u32::try_from(active).unwrap_or(u32::MAX));
            self.env.otel_record_metric_once(
                "web_admission_active",
                MetricKind::Gauge,
                &[],
                MetricValue::Gauge(GaugeValue::Float(active_f64)),
            );
        }
        Ok(())
    }

    pub fn active(&self) -> BridgeResult<usize> {
        self.live
            .with(|slot| slot.as_ref().map(|s| s.owner.active()))
            .ok_or((MandrillStatus::NotFound, "session admission not initialized"))
    }

    pub fn shutdown_admission(&self) -> BridgeResult<()> {
        self.release_all_permits();
        let handle = self.live.with(|slot| {
            slot.as_ref().map(|s| {
                (
                    s.owner.try_clone(),
                    s.storage.try_clone(),
                    s.run_frames.try_clone(),
                )
            })
        });
        let Some((owner_res, storage_res, frames_res)) = handle else {
            return Err((MandrillStatus::NotFound, "session admission not initialized"));
        };
        let map_mem = |e: MemoryError| (map_memory_status(e), "session shutdown clone refused");
        let owner = owner_res.map_err(map_mem)?;
        let storage = storage_res.map_err(map_mem)?;
        let frames = frames_res.map_err(map_mem)?;
        let eff = owner.shutdown(&storage);
        match self.env.block_on_with_frames(&eff, frames) {
            Exit::Success(()) => Ok(()),
            Exit::Fail(st) => Err((st, "session admission shutdown failed")),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "session shutdown cancelled")),
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "session shutdown defect"))
            }
        }
    }

    fn release_all_permits(&self) {
        while let Some((_, permit)) = self.permits.pop_first() {
            release_session_permit(&self.env, &permit);
        }
    }

    pub fn shutdown(&self) {
        self.release_all_permits();
        let live = self.live.with(Option::take);
        if let Some(s) = live {
            if let Ok(frames) = s.run_frames.try_clone() {
                let eff = s.owner.shutdown(&s.storage);
                let _ = self.env.block_on_with_frames(&eff, frames);
            }
            drop(s);
        }
        self.permits.clear_and_release();
    }
}

fn release_session_permit(env: &Arc<MandrillRuntimeEnv>, permit: &LiveSessionPermit) {
    let _ = permit.release_signal.request();
    let timeout = Duration::from_millis(u64::from(env.policy.teardown_drain_timeout_ms));
    env.join_task_sync(&permit.join_handle, timeout);
}

const fn map_admission_error(err: AdmissionError) -> MandrillStatus {
    match err {
        AdmissionError::Full => MandrillStatus::NoSlot,
        AdmissionError::Closed => MandrillStatus::Closed,
        AdmissionError::Overflow => MandrillStatus::InternalDefect,
    }
}

fn prepare_session_admission_scope(
    memory: &PreparedMemory<'static>,
    scope_slots: usize,
) -> BridgeResult<(
    EffectConstruction<MandrillRuntimeEnv, MandrillStatus>,
    PreparedScopedExecution<MandrillStatus>,
    RunFrames,
)> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "session admission scope refused");
    let layout = Layout::from_size_align(4096, 64)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid session frame layout"))?;
    let recipe_slots = scope_slots.saturating_mul(12).max(32);
    let work_slots = scope_slots.saturating_mul(24).max(64);
    let cleanup_slots = scope_slots.saturating_mul(4).max(16);
    let recipes = memory.frames(REGION_WEB, recipe_slots, layout).map_err(map_mem)?;
    let run_frames = RunFrames::new(
        memory.frames(REGION_WEB, work_slots, layout).map_err(map_mem)?,
        memory.frames(REGION_WEB, cleanup_slots, layout).map_err(map_mem)?,
    )
    .and_then(|rf| rf.with_cancellation(memory, REGION_WEB, cleanup_slots, 4))
    .map_err(map_mem)?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<MandrillStatus>::prepare(memory, REGION_WEB, cleanup_slots, 4)
            .map_err(map_mem)?,
        memory
            .frames(
                REGION_WEB,
                cleanup_slots,
                PreparedCleanupPool::<MandrillStatus>::frame_layout(),
            )
            .map_err(map_mem)?,
    );
    let panics = PreparedPanicPool::prepare(memory, REGION_WEB, WEB_PANIC_CFG).map_err(map_mem)?;
    let pool = effect_scope! {
        prepare_pool;
        memory: memory,
        metadata: REGION_WEB,
        scopes: scope_slots,
        limits: WEB_SCOPE_LIMITS,
        callbacks: memory.frames(REGION_WEB, cleanup_slots, layout).map_err(map_mem)?,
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
        on_capacity: map_memory_status,
    }
    .map_err(map_mem)?;
    Ok((storage, execution, run_frames))
}

fn build_session_permit_lifecycle(
    owner: SessionAdmission,
    storage: EffectConstruction<MandrillRuntimeEnv, MandrillStatus>,
    execution: &PreparedScopedExecution<MandrillStatus>,
    ready: Deferred<(), (MandrillStatus, &'static str)>,
    release_signal: Cancellation,
) -> Effect<(), MandrillStatus, MandrillRuntimeEnv> {
    let outer = match storage.try_clone() {
        Ok(s) => s,
        Err(e) => {
            return effect_from_result! { once; result: Err(map_memory_status(e)), };
        }
    };
    let owner_slot = MetadataLock::new(Some((owner, storage)));
    effect_scope! {
        storage: &outer,
        execution: execution,
        body: move |scope| {
            let ready = ready.clone();
            let release_signal = release_signal.try_clone().ok();
            let Some((owner, storage)) = owner_slot.with(Option::take) else {
                return effect_fail! { error: MandrillStatus::InternalDefect, };
            };
            let acquire = owner.acquire(&storage, scope, map_admission_error);
            effect! {
                bind;
                storage: &storage,
                program: acquire,
                body: move |()| {
                    let ready = ready.clone();
                    let release_signal = release_signal.as_ref().and_then(|c| c.try_clone().ok());
                    effect_future! {
                        exit_with_context;
                        body: move |env: Arc<MandrillRuntimeEnv>, _ctx| {
                            let ready = ready.clone();
                            let release_signal =
                                release_signal.as_ref().and_then(|c| c.try_clone().ok());
                            async move {
                                let _ = env.complete_deferred_now(&ready, Exit::Success(()));
                                if let Some(sig) = release_signal {
                                    let _ = sig.cancelled().await;
                                }
                                Exit::Success(())
                            }
                        },
                    }
                },
            }
        },
    }
}

fn spawn_session_permit_actor(
    env: &Arc<MandrillRuntimeEnv>,
    lifecycle: &Effect<(), MandrillStatus, MandrillRuntimeEnv>,
    frames: RunFrames,
    ready: Deferred<(), (MandrillStatus, &'static str)>,
) -> TrackedTask {
    let env_task = Arc::clone(env);
    let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
    let inflight = crate::event_ring::InFlightGuard::begin_actor(
        Arc::clone(env),
        crate::event_ring::InFlightMeta {
            op_id: env.next_actor_op_id(),
            subsystem: "web",
            label: "session_admission_permit",
            resource_id: 0,
            trace_id_hi: trace_hi,
            trace_id_lo: trace_lo,
            span_id,
        },
    );
    let run_fut = effect! {
        run_with_frames;
        program: lifecycle,
        environment: Arc::clone(&env_task),
        frames: frames,
    };
    env.spawn_tracked_handle(ActorExitFuture {
        run: Box::pin(run_fut),
        on_exit: Some(move |exit| {
            let err = match exit {
                Exit::Success(()) => (MandrillStatus::Closed, "session permit closed early"),
                Exit::Fail(st) => (st, "session admission rejected"),
                Exit::Interrupted => (MandrillStatus::Cancelled, "session permit interrupted"),
                Exit::Die(_) | Exit::FinalizationFailed(_) => {
                    (MandrillStatus::InternalDefect, "session permit defect")
                }
            };
            let _ = env_task.complete_deferred_now(&ready, Exit::Fail(err));
        }),
        _inflight: inflight,
    })
}

// ===========================================================================
// 7. Rate Limiting (`effect_server_web::admission::enforce_rate`)
// ===========================================================================

struct WebRateDomain;

impl KeyDomain for WebRateDomain {
    const TAG: &'static str = "mandrill.web.ratelimit";
}

struct WebRateEnv(Arc<MemoryRateLimitStore>);

impl HasRateLimitStore for WebRateEnv {
    type Store = MemoryRateLimitStore;

    fn rate_limit_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.0)
    }
}

/// Structured result of `effect_server_web::admission::enforce_rate`.
#[derive(Clone, Copy)]
pub struct WebRateDecision {
    pub allowed: bool,
    pub decision_code: u32,
    pub remaining: u64,
    pub retry_after_ms: u64,
}

struct LiveWebRateLimiter {
    store: Arc<MemoryRateLimitStore>,
    limiter: RateLimiter<WebRateDomain>,
    namespace: KeyNamespace<WebRateDomain>,
    storage: EffectConstruction<WebRateEnv, MandrillStatus>,
    run_frames: RunFrames,
}

/// Web rate-limit subsystem backed by `effect_server_web::admission::enforce_rate` in `REGION_WEB`.
pub struct RateLimitSubsystem {
    env: Arc<MandrillRuntimeEnv>,
    live: MetadataLock<Option<LiveWebRateLimiter>>,
}

impl RateLimitSubsystem {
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
        capacity: u64,
        period_ms: u64,
        max_partitions: u32,
    ) -> BridgeResult<()> {
        if rt.memory.allocator(REGION_WEB).is_err() {
            return Err((MandrillStatus::SubsystemDisabled, "REGION_WEB is disabled"));
        }
        let cap_nz = NonZeroU64::new(capacity)
            .ok_or((MandrillStatus::InvalidConfig, "rate limit capacity must be > 0"))?;
        let per_nz = NonZeroU64::new(period_ms)
            .ok_or((MandrillStatus::InvalidConfig, "rate limit period_ms must be > 0"))?;
        let parts_nz = usize::try_from(max_partitions)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, "rate limit max_partitions must be > 0"))?;
        let map_mem = |e: MemoryError| (map_memory_status(e), "rate limit REGION_WEB refused");
        self.live.with(|slot| *slot = None);
        let layout = Layout::from_size_align(4096, 64)
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid rate limit frame layout"))?;
        let recipes = rt.memory.frames(REGION_WEB, 16, layout).map_err(map_mem)?;
        let run_frames = RunFrames::new(
            rt.memory.frames(REGION_WEB, 32, layout).map_err(map_mem)?,
            rt.memory.frames(REGION_WEB, 8, layout).map_err(map_mem)?,
        )
        .and_then(|rf| rf.with_cancellation(&rt.memory, REGION_WEB, 8, 4))
        .map_err(map_mem)?;
        let storage = effect! {
            construction;
            pool: &recipes,
            on_capacity: map_memory_status,
        }
        .map_err(map_mem)?;
        let namespace = KeyNamespace::<WebRateDomain>::new("web")
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid rate limit namespace"))?;
        let policy = RateLimitPolicy::FixedWindow {
            capacity: cap_nz,
            period: RateLimitPeriod::from_millis(per_nz),
        };
        let store = Arc::new(MemoryRateLimitStore::new(RateLimitStoreCapacity::Bounded(
            parts_nz,
        )));
        self.live.with(|slot| {
            *slot = Some(LiveWebRateLimiter {
                store,
                limiter: RateLimiter::new(policy),
                namespace,
                storage,
                run_frames,
            });
        });
        Ok(())
    }

    pub fn enforce(
        &self,
        partition_key: &str,
        cost: u64,
        now_utc_ms: i64,
    ) -> BridgeResult<WebRateDecision> {
        if partition_key.trim().is_empty() {
            return Err((MandrillStatus::InvalidArg, "rate limit partition_key must not be empty"));
        }
        let cost_nz = NonZeroU64::new(cost)
            .ok_or((MandrillStatus::InvalidArg, "rate limit cost must be > 0"))?;
        let now = if now_utc_ms == 0 {
            self.env.wall_clock.now_utc_millis()
        } else {
            UtcMillis::new(now_utc_ms)
        };
        let handle = self.live.with(|slot| {
            slot.as_ref().map(|l| {
                let key = StableKey::new(
                    &l.namespace,
                    [KeySegment::Binary(Arc::from(partition_key.as_bytes()))],
                );
                (
                    Arc::clone(&l.store),
                    l.limiter.clone(),
                    key,
                    l.storage.try_clone(),
                    l.run_frames.try_clone(),
                )
            })
        });
        let Some((store, limiter, key_res, storage_res, frames_res)) = handle else {
            return Err((MandrillStatus::NotFound, "rate limiter not initialized"));
        };
        let partition = key_res.map_err(|_| (MandrillStatus::InvalidArg, "invalid partition key"))?;
        let storage =
            storage_res.map_err(|e| (map_memory_status(e), "rate limit storage clone refused"))?;
        let frames =
            frames_res.map_err(|e| (map_memory_status(e), "rate limit frames clone refused"))?;
        let rate_eff = enforce_rate(
            &storage,
            &limiter,
            partition,
            now,
            cost_nz,
            |err| map_web_rate_err(&err),
            || {
                effect_sync! {
                    body {
                        WebRateDecision {
                            allowed: true,
                            decision_code: 0,
                            remaining: 0,
                            retry_after_ms: 0,
                        }
                    },
                }
            },
            |decision| {
                let mapped = map_rate_decision(decision);
                effect_sync! { body: move || mapped, }
            },
        );
        let rate_env = Arc::new(WebRateEnv(store));
        let eff = effect_provide_some! {
            shared;
            program: rate_eff,
            project: move |_: &MandrillRuntimeEnv| Arc::clone(&rate_env),
        };
        match self.env.block_on_with_frames(&eff, frames) {
            Exit::Success(decision) => {
                if !decision.allowed {
                    let retry_ms = i64::try_from(decision.retry_after_ms).unwrap_or(i64::MAX);
                    self.env.otel_emit_borrowed(
                        LogLevel::Warn,
                        "effect_server_web::admission",
                        "web.admission.saturated",
                        &[
                            ("active", SinkFieldValue::I64(0_i64)),
                            ("max", SinkFieldValue::I64(0_i64)),
                            ("retry_after_ms", SinkFieldValue::I64(retry_ms)),
                            ("outcome", SinkFieldValue::Str("shed_503")),
                        ],
                    );
                }
                Ok(decision)
            }
            Exit::Fail(st) => Err((st, "rate limit store error")),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "rate limit check cancelled")),
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "rate limit check defect"))
            }
        }
    }

    pub fn shutdown(&self) {
        self.live.with(|slot| *slot = None);
    }
}

const fn map_web_rate_err(err: &RateLimitError<MemoryRateLimitError>) -> MandrillStatus {
    match err {
        RateLimitError::UnsupportedFeedback => MandrillStatus::InvalidConfig,
        RateLimitError::Uncertain(MemoryRateLimitError::CapacityExceeded) => MandrillStatus::NoSlot,
        RateLimitError::Uncertain(
            MemoryRateLimitError::PolicyConflict | MemoryRateLimitError::ClockRegression,
        ) => MandrillStatus::Conflict,
        RateLimitError::Uncertain(MemoryRateLimitError::ArithmeticOverflow) => {
            MandrillStatus::InvalidArg
        }
    }
}

fn map_rate_decision(decision: RateLimitDecision) -> WebRateDecision {
    match decision {
        RateLimitDecision::Allowed { remaining } => WebRateDecision {
            allowed: true,
            decision_code: 0,
            remaining,
            retry_after_ms: 0,
        },
        RateLimitDecision::Denied {
            remaining,
            retry_after,
        } => WebRateDecision {
            allowed: false,
            decision_code: 1,
            remaining,
            retry_after_ms: u64::try_from(retry_after.as_millis()).unwrap_or(u64::MAX),
        },
        RateLimitDecision::ImpossibleCost { .. } => WebRateDecision {
            allowed: false,
            decision_code: 2,
            remaining: 0,
            retry_after_ms: 0,
        },
        RateLimitDecision::AdaptationRequired { .. } => WebRateDecision {
            allowed: false,
            decision_code: 3,
            remaining: 0,
            retry_after_ms: 0,
        },
    }
}

// ===========================================================================
// 8. Observability (`effect_server_web::observability::Observability`)
// ===========================================================================

struct LiveWebObservability {
    span_name: ServiceNameSlot,
    max_concurrent_spans: u32,
}

/// Validated `effect_server_web::observability::Observability` policy subsystem in `REGION_WEB`.
pub struct ObservabilitySubsystem {
    env: Arc<MandrillRuntimeEnv>,
    live: MetadataLock<Option<LiveWebObservability>>,
}

impl ObservabilitySubsystem {
    #[must_use]
    pub const fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        Self {
            env,
            live: MetadataLock::new(None),
        }
    }

    pub fn configure(
        &self,
        rt: &MandrillRuntimeInner,
        enabled: bool,
        span_name: &str,
        max_concurrent_spans: u32,
    ) -> BridgeResult<()> {
        if !enabled {
            self.live.with(|slot| *slot = None);
            self.env.otel_emit_borrowed(
                LogLevel::Info,
                "effect_server_web::observability",
                "web.observability.configured",
                &[("enabled", SinkFieldValue::Bool(false))],
            );
            return Ok(());
        }
        if rt.memory.allocator(REGION_WEB).is_err() {
            return Err((MandrillStatus::SubsystemDisabled, "REGION_WEB is disabled"));
        }
        let trimmed = span_name.trim();
        if trimmed.is_empty() {
            return Err((MandrillStatus::InvalidConfig, "observability span_name must not be empty"));
        }
        let _max_spans = usize::try_from(max_concurrent_spans)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((
                MandrillStatus::InvalidConfig,
                "observability max_concurrent_spans must be > 0",
            ))?;
        if rt.otel.active_backend_and_propagation().is_none() {
            return Err((
                MandrillStatus::SubsystemDisabled,
                "effect_otel propagation not initialized",
            ));
        }
        let span_slot = ServiceNameSlot::new(trimmed);
        self.live.with(|slot| {
            *slot = Some(LiveWebObservability {
                span_name: span_slot,
                max_concurrent_spans,
            });
        });
        self.env.otel_emit_borrowed(
            LogLevel::Info,
            "effect_server_web::observability",
            "web.observability.configured",
            &[
                ("enabled", SinkFieldValue::Bool(true)),
                ("span_name", SinkFieldValue::Str(span_slot.as_str())),
                (
                    "max_concurrent_spans",
                    SinkFieldValue::I64(i64::from(max_concurrent_spans)),
                ),
            ],
        );
        Ok(())
    }

    #[must_use]
    pub fn status(&self) -> (bool, u32, ServiceNameSlot) {
        self.live.with(|slot| {
            slot.as_ref().map_or(
                (false, 0, ServiceNameSlot::empty()),
                |live| (true, live.max_concurrent_spans, live.span_name),
            )
        })
    }

    pub fn shutdown(&self) {
        self.live.with(|slot| *slot = None);
    }
}

// ===========================================================================
// 9. Dashboard (`effect_server_web::dashboard::{ProtectedDashboard, OperatorAccess}`)
// ===========================================================================

#[derive(EffectEnvironment)]
#[effect_environment(request = request)]
struct WebDashboardEnv {
    request: Request,
}

/// Validated configuration inputs for `DashboardSubsystem::configure`.
pub struct DashboardConfigInput<'a> {
    pub page_path: &'a str,
    pub live_path: &'a str,
    pub compat_path: &'a str,
    pub html_bytes: u64,
    pub sse_frame_bytes: u64,
    pub max_sessions: u32,
    pub required_role: &'a str,
}

struct LiveDashboard {
    _dashboard: ProtectedDashboard<ServerError, WebDashboardEnv>,
    sampler: RuntimeSampler<std::io::Error>,
    status_storage: EffectConstruction<MandrillRuntimeEnv, DiagnosticsError<std::io::Error>>,
    run_frames: RunFrames,
    required_role: String,
    close_signal: Cancellation,
    join_handle: Option<TrackedTask>,
}

/// Operator-authorized diagnostic dashboard subsystem backed strictly by `REGION_WEB`.
pub struct DashboardSubsystem {
    env: Arc<MandrillRuntimeEnv>,
    live: MetadataLock<Option<LiveDashboard>>,
}

impl DashboardSubsystem {
    #[must_use]
    pub const fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        Self {
            env,
            live: MetadataLock::new(None),
        }
    }

    pub fn configure(
        &self,
        rt: &MandrillRuntimeInner,
        cfg: &DashboardConfigInput<'_>,
    ) -> BridgeResult<()> {
        if rt.memory.allocator(REGION_WEB).is_err() {
            return Err((MandrillStatus::SubsystemDisabled, "REGION_WEB is disabled"));
        }
        let policy = parse_dashboard_policy(cfg)?;
        let required_role = cfg.required_role.trim();
        if required_role.is_empty() {
            return Err((
                MandrillStatus::InvalidConfig,
                "dashboard required_role must not be empty",
            ));
        }
        self.shutdown();
        let live = open_dashboard_actor(rt, policy, required_role.to_owned())?;
        self.live.with(|slot| *slot = Some(live));
        Ok(())
    }

    pub fn check_access_and_snapshot(
        &self,
        role: &str,
    ) -> BridgeResult<(bool, String, MandrillDiagnosticsSnapshot)> {
        let handle = self.live.with(|slot| {
            slot.as_ref().map(|d| {
                (
                    d.required_role.clone(),
                    d.sampler.try_clone(),
                    d.status_storage.try_clone(),
                    d.run_frames.try_clone(),
                )
            })
        });
        let Some((required, sampler_res, storage_res, frames_res)) = handle else {
            return Err((MandrillStatus::NotFound, "dashboard not configured"));
        };
        let allowed = role.trim() == required;
        if !allowed {
            self.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_server_web::dashboard",
                "web.dashboard.denied",
                &[("required_role", SinkFieldValue::Str(required.as_str()))],
            );
        }
        let map_mem = |e: MemoryError| (map_memory_status(e), "dashboard status clone refused");
        let sampler = sampler_res.map_err(map_mem)?;
        let storage = storage_res.map_err(map_mem)?;
        let frames = frames_res.map_err(map_mem)?;
        let status_eff = sampler.status(&storage);
        let snap = match self.env.block_on_with_frames(&status_eff, frames) {
            Exit::Success(pub_val) => runtime_snapshot_to_abi(pub_val.sample),
            Exit::Fail(_) => {
                return Err((MandrillStatus::IoError, "dashboard sampler status failed"));
            }
            Exit::Interrupted => {
                return Err((MandrillStatus::Cancelled, "dashboard snapshot cancelled"));
            }
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                return Err((MandrillStatus::InternalDefect, "dashboard snapshot defect"));
            }
        };
        Ok((allowed, String::from(FRAGMENT_TARGET), snap))
    }

    pub fn shutdown(&self) {
        let live = self.live.with(Option::take);
        if let Some(mut d) = live {
            let _ = d.close_signal.request();
            if let Some(join) = d.join_handle.take() {
                let timeout =
                    Duration::from_millis(u64::from(self.env.policy.teardown_drain_timeout_ms));
                self.env.join_task_sync(&join, timeout);
            }
            drop(d);
        }
    }
}

fn parse_dashboard_policy(cfg: &DashboardConfigInput<'_>) -> BridgeResult<DashboardPolicy> {
    for path in [cfg.page_path, cfg.live_path, cfg.compat_path] {
        Route::validate_literal(path)
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid dashboard literal path"))?;
    }
    let html_bytes = usize::try_from(cfg.html_bytes)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, "dashboard html_bytes must be > 0"))?;
    let frame_bytes = usize::try_from(cfg.sse_frame_bytes)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, "dashboard sse_frame_bytes must be > 0"))?;
    let sessions = usize::try_from(cfg.max_sessions)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, "dashboard max_sessions must be > 0"))?;
    Ok(DashboardPolicy {
        page: Arc::from(cfg.page_path),
        live: Arc::from(cfg.live_path),
        compatibility: Arc::from(cfg.compat_path),
        html_bytes,
        sse: SsePolicy {
            frame_bytes,
            cursor_bytes: NonZeroUsize::MIN.saturating_add(127),
        },
        sessions,
    })
}

type DashboardSamplerScope = (
    EffectConstruction<MandrillRuntimeEnv, DiagnosticsError<std::io::Error>>,
    PreparedScopedExecution<DiagnosticsError<std::io::Error>>,
    RunFrames,
);

fn prepare_dashboard_sampler_scope(
    memory: &PreparedMemory<'static>,
) -> BridgeResult<DashboardSamplerScope> {
    type DiagErr = DiagnosticsError<std::io::Error>;
    let map_mem = |e: MemoryError| (map_memory_status(e), "dashboard sampler REGION_WEB refused");
    let base = Layout::from_size_align(6144, 64)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid dashboard frame layout"))?;
    let layout = layout_envelope(&[base, TokioClock::sleep_frame_layout()]).map_err(map_mem)?;
    let recipes = memory.frames(REGION_WEB, 24, layout).map_err(map_mem)?;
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
            NonZeroUsize::MIN.saturating_add(3),
        )
    })
    .map_err(map_mem)?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<DiagErr>::prepare(memory, REGION_WEB, 8, 4).map_err(map_mem)?,
        memory
            .frames(REGION_WEB, 8, PreparedCleanupPool::<DiagErr>::frame_layout())
            .map_err(map_mem)?,
    );
    let panics = PreparedPanicPool::prepare(memory, REGION_WEB, WEB_PANIC_CFG).map_err(map_mem)?;
    let pool = effect_scope! {
        prepare_pool;
        memory: memory,
        metadata: REGION_WEB,
        scopes: 4,
        limits: WEB_SCOPE_LIMITS,
        callbacks: memory.frames(REGION_WEB, 8, layout).map_err(map_mem)?,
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
        on_capacity: DiagnosticsError::Memory,
    }
    .map_err(map_mem)?;
    Ok((storage, execution, run_frames))
}

fn open_dashboard_actor(
    rt: &MandrillRuntimeInner,
    policy: DashboardPolicy,
    required_role: String,
) -> BridgeResult<LiveDashboard> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "dashboard REGION_WEB refused");
    let output = PreparedDashboardOutput::prepare(
        &rt.memory,
        REGION_WEB,
        2,
        Bytes::new(policy.html_bytes.get()),
        2,
        Bytes::new(policy.sse.frame_bytes.get()),
        policy.sessions,
    )
    .map_err(map_mem)?;
    let diag_mem = Arc::new(
        PreparedDiagnostics::<std::io::Error>::prepare(
            &rt.memory,
            REGION_WEB,
            NonZeroUsize::MIN,
            NonZeroUsize::MIN.saturating_add(1),
        )
        .map_err(map_mem)?,
    );
    let (storage, execution, run_frames) = prepare_dashboard_sampler_scope(&rt.memory)?;
    let status_storage = storage.try_clone().map_err(map_mem)?;
    let actor_frames = run_frames.try_clone().map_err(map_mem)?;
    let ready = Deferred::<RuntimeSampler<std::io::Error>, (MandrillStatus, &'static str)>::new();
    let close_signal = Cancellation::try_new().map_err(map_mem)?;
    let lifecycle = build_dashboard_sampler_lifecycle(
        storage,
        &execution,
        diag_mem,
        ready.clone(),
        close_signal.try_clone().map_err(map_mem)?,
    );
    let join_handle = spawn_dashboard_sampler_actor(&rt.env, &lifecycle, actor_frames, ready.clone());
    let sampler = await_actor_startup(
        &rt.env,
        &ready,
        &close_signal,
        &join_handle,
        "timed out starting dashboard sampler",
        "dashboard sampler start cancelled",
        "dashboard sampler start defect",
    )?;
    let dash_sampler = sampler.try_clone().map_err(map_mem)?;
    let dashboard = build_protected_dashboard(&rt.memory, policy, &required_role, dash_sampler, output)?;
    Ok(LiveDashboard {
        _dashboard: dashboard,
        sampler,
        status_storage,
        run_frames,
        required_role,
        close_signal,
        join_handle: Some(join_handle),
    })
}

fn build_dashboard_sampler_lifecycle(
    storage: EffectConstruction<MandrillRuntimeEnv, DiagnosticsError<std::io::Error>>,
    execution: &PreparedScopedExecution<DiagnosticsError<std::io::Error>>,
    diag_mem: Arc<PreparedDiagnostics<std::io::Error>>,
    ready: Deferred<RuntimeSampler<std::io::Error>, (MandrillStatus, &'static str)>,
    close_signal: Cancellation,
) -> Effect<(), DiagnosticsError<std::io::Error>, MandrillRuntimeEnv> {
    let outer = match storage.try_clone() {
        Ok(s) => s,
        Err(e) => {
            return effect_from_result! { once; result: Err(DiagnosticsError::Memory(e)), };
        }
    };
    let slot = MetadataLock::new(Some((storage, diag_mem)));
    effect_scope! {
        storage: &outer,
        execution: execution,
        body: move |scope| {
            let ready = ready.clone();
            let close_signal = close_signal.try_clone().ok();
            let Some((storage, diag_mem)) = slot.with(Option::take) else {
                return effect_fail! { error: DiagnosticsError::Memory(MemoryError::Busy), };
            };
            let tracker = OperationTracker::new();
            let acquired = RuntimeSampler::scoped_prepared(
                &storage,
                scope,
                Duration::from_secs(5),
                diag_mem,
                move || {
                    let t = tracker.try_clone().unwrap_or_default();
                    sample_process_effect(t)
                },
            );
            effect! {
                bind;
                storage: &storage,
                program: acquired,
                body: move |sampler| {
                    let ready = ready.clone();
                    let close_signal = close_signal.as_ref().and_then(|c| c.try_clone().ok());
                    let cloned = sampler.try_clone();
                    effect_future! {
                        exit_with_context;
                        body: move |env: Arc<MandrillRuntimeEnv>, _ctx| {
                            let ready = ready.clone();
                            let close_signal = close_signal.as_ref().and_then(|c| c.try_clone().ok());
                            let cloned = cloned
                                .as_ref()
                                .map_err(|e| *e)
                                .and_then(RuntimeSampler::try_clone);
                            async move {
                                match cloned {
                                    Ok(s) => {
                                        let _ = env.complete_deferred_now(&ready, Exit::Success(s));
                                        if let Some(cancel) = close_signal {
                                            let _ = cancel.cancelled().await;
                                        }
                                        Exit::Success(())
                                    }
                                    Err(e) => {
                                        let _ = env.complete_deferred_now(
                                            &ready,
                                            Exit::Fail((
                                                map_memory_status(e),
                                                "dashboard sampler clone failed",
                                            )),
                                        );
                                        Exit::Fail(DiagnosticsError::Memory(e))
                                    }
                                }
                            }
                        },
                    }
                },
            }
        },
    }
}

fn spawn_dashboard_sampler_actor(
    env: &Arc<MandrillRuntimeEnv>,
    lifecycle: &Effect<(), DiagnosticsError<std::io::Error>, MandrillRuntimeEnv>,
    frames: RunFrames,
    ready: Deferred<RuntimeSampler<std::io::Error>, (MandrillStatus, &'static str)>,
) -> TrackedTask {
    let env_task = Arc::clone(env);
    let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
    let inflight = crate::event_ring::InFlightGuard::begin_actor(
        Arc::clone(env),
        crate::event_ring::InFlightMeta {
            op_id: env.next_actor_op_id(),
            subsystem: "web",
            label: "dashboard_sampler_actor",
            resource_id: 0,
            trace_id_hi: trace_hi,
            trace_id_lo: trace_lo,
            span_id,
        },
    );
    let run_fut = effect! {
        run_with_frames;
        program: lifecycle,
        environment: Arc::clone(&env_task),
        frames: frames,
    };
    env.spawn_tracked_handle(ActorExitFuture {
        run: Box::pin(run_fut),
        on_exit: Some(move |exit| {
            let err = match exit {
                Exit::Success(()) => (MandrillStatus::Closed, "dashboard sampler exited early"),
                Exit::Fail(_) => (MandrillStatus::IoError, "dashboard sampler failed"),
                Exit::Interrupted => (MandrillStatus::Cancelled, "dashboard sampler interrupted"),
                Exit::Die(_) | Exit::FinalizationFailed(_) => {
                    (MandrillStatus::InternalDefect, "dashboard sampler defect")
                }
            };
            let _ = env_task.complete_deferred_now(&ready, Exit::Fail(err));
        }),
        _inflight: inflight,
    })
}

fn build_protected_dashboard(
    memory: &PreparedMemory<'static>,
    policy: DashboardPolicy,
    required_role: &str,
    sampler: RuntimeSampler<std::io::Error>,
    output: PreparedDashboardOutput,
) -> BridgeResult<ProtectedDashboard<ServerError, WebDashboardEnv>> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "dashboard route storage refused");
    let layout = Layout::from_size_align(2048, 64)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid dashboard route layout"))?;
    let recipes = memory.frames(REGION_WEB, 12, layout).map_err(map_mem)?;
    let storage = effect! {
        construction;
        pool: &recipes,
        on_capacity: ServerError::Memory,
    }
    .map_err(map_mem)?;
    let role_expected = required_role.to_owned();
    let access = OperatorAccess::native(move |req: Request| {
        let expected = role_expected.clone();
        effect_try_sync! {
            once;
            body: move || {
                let got = req
                    .headers()
                    .get("x-operator-role")
                    .and_then(|v| v.to_str().ok())
                    .unwrap_or("");
                if got == expected {
                    Ok(())
                } else {
                    Err(ServerError::Invalid("operator access denied".into()))
                }
            },
            on_error: core::convert::identity,
        }
    });
    let presentation = DashboardPresentation {
        page: Arc::new(|page: DashboardPage| {
            let text = page.path.to_string();
            effect_sync! { once; body: move || HtmlContent::text(text), }
        }),
        fragment: Arc::new(|_page: DashboardPage| {
            effect_sync! { once; body: move || HtmlContent::text(FRAGMENT_TARGET), }
        }),
        compatibility: Arc::new(|page: DashboardPage| {
            let text = page.path.to_string();
            effect_sync! { once; body: move || HtmlContent::text(text), }
        }),
        capacity: Arc::new(|_err| {
            effect_sync! { once; body: move || HtmlContent::text("capacity exceeded"), }
        }),
    };
    ProtectedDashboard::new_prepared(
        &storage,
        policy,
        access,
        presentation,
        sampler,
        |err| match err {
            DiagnosticsError::Memory(m) => ServerError::Memory(m),
            DiagnosticsError::Source(_)
            | DiagnosticsError::Subscription(_)
            | DiagnosticsError::Native(_)
            | DiagnosticsError::Definition => ServerError::Invalid("dashboard diagnostics".into()),
        },
        core::convert::identity,
        output,
    )
    .map_err(|_| (MandrillStatus::InvalidConfig, "ProtectedDashboard construction failed"))
}

// ===========================================================================
// 10. Application (`web!`), Database, Identity, & Rendering Bridges
// ===========================================================================

/// Compiler-derived `PreparedWeb` hook frame demand and descriptor summary.
#[derive(Clone, Copy)]
pub struct WebApplicationSummary {
    pub startup_recipe_frames: usize,
    pub per_request_recipe_frames: usize,
    pub recipe_frame_bytes: usize,
    pub work_frame_bytes: usize,
    pub has_static_assets: bool,
}

/// Assemble an inert `PreparedWeb` descriptor via `effect_server_web::web!` and report
/// compiler-derived hook frame demands and static-asset mountability.
pub fn describe_web_application(
    env: &Arc<MandrillRuntimeEnv>,
    listen_addr: &str,
    protocols_raw: u32,
    has_static_assets: bool,
) -> BridgeResult<WebApplicationSummary> {
    let addr: SocketAddr = listen_addr
        .trim()
        .parse()
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid web application listen address"))?;
    let protocols = match protocols_raw {
        0 => HttpProtocols::Http1,
        1 => HttpProtocols::Http2,
        2 => HttpProtocols::Http1And2,
        _ => return Err((MandrillStatus::InvalidConfig, "invalid HTTP protocols discriminant")),
    };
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
        on_error: |_err: ServerError| {
            effect_sync! { once; body: move || reply! { text(String::from("error")) }, }
        },
    };
    let base_router: Router<ServerError, MandrillRuntimeEnv> = router! {}
        .map_err(|_| (MandrillStatus::InternalDefect, "web application router init failed"))?;
    let env_for_app = Arc::clone(env);
    let app: PreparedWeb<(), ServerError, MandrillRuntimeEnv> = web! {
        policy: policy,
        web_errors: |err: WebError| ServerError::Configuration(err.to_string()),
        startup: |_scope: Scope<ServerError>| effect_sync! { body { () }, },
        environment: move |_caps: Arc<()>, _req: Request| {
            let env = Arc::clone(&env_for_app);
            effect_sync! { once; body: move || env, }
        },
        listen: addr,
        protocols: protocols,
        routes: move |_caps: Arc<()>| base_router.clone(),
        memory: |_srv: Server<ServerError, MandrillRuntimeEnv>| {
            Err(ServerError::Configuration("inert application descriptor".into()))
        },
    };
    let _verified = app
        .try_clone()
        .map_err(|e| (map_memory_status(e), "PreparedWeb try_clone refused"))?;
    let demand = PreparedWeb::<(), ServerError, MandrillRuntimeEnv>::prepared_hook_demand()
        .map_err(|e| (map_memory_status(e), "PreparedWeb hook demand overflow"))?;
    Ok(WebApplicationSummary {
        startup_recipe_frames: demand.startup_recipe_frames,
        per_request_recipe_frames: demand.per_request_recipe_frames,
        recipe_frame_bytes: demand.recipe_frame_layout.size(),
        work_frame_bytes: demand.work_frame_layout.size(),
        has_static_assets,
    })
}

/// Safe SQL readiness & sync-panel projection returned by `effect_server_web::database`.
#[derive(Clone, Copy)]
pub struct WebDatabaseStatus {
    pub ready: bool,
    pub sync_available: bool,
    pub cdc_operations: i64,
    pub main_wal_bytes: u64,
    pub revert_wal_bytes: u64,
    pub network_sent_bytes: usize,
    pub network_received_bytes: usize,
}

fn web_database_layouts() -> Result<(Layout, Layout), MemoryError> {
    let base = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let scalar = SqlClient::scalar_demand::<
        effect_sql::FreshStatement,
        fn() -> Result<effect_sql::SqlStatement, SqlError>,
        i64,
        MandrillRuntimeEnv,
    >()?;
    let first = SqlClient::first_demand::<
        effect_sql::FreshStatement,
        fn() -> Result<effect_sql::SqlStatement, SqlError>,
        i64,
        MandrillRuntimeEnv,
    >()?;
    let recipe = layout_envelope(&[
        base,
        scalar.recipe.frame_layout,
        first.recipe.frame_layout,
    ])?;
    let work = layout_envelope(&[
        base,
        crate::memory::run_frames_work_layout()?,
        scalar.maximum_work_layout()?,
        first.maximum_work_layout()?,
    ])?;
    Ok((recipe, work))
}

/// Run `effect_server_web::database::{readiness, readiness_prepared, sync_panel}` against
/// an open SQL pool using `REGION_WEB`-budgeted storage.
fn emit_web_database_unhealthy(
    env: &Arc<MandrillRuntimeEnv>,
    pool_id: u64,
    reason: &'static str,
) {
    let pid = i64::try_from(pool_id).unwrap_or(i64::MAX);
    env.otel_emit_borrowed(
        LogLevel::Warn,
        "effect_server_web::database",
        "web.database.unhealthy",
        &[
            ("pool_id", SinkFieldValue::I64(pid)),
            ("reason", SinkFieldValue::Str(reason)),
            ("ready", SinkFieldValue::Bool(false)),
        ],
    );
}

pub fn check_web_database_status(
    rt: &MandrillRuntimeInner,
    pool_id: u64,
    prepared_readiness: bool,
) -> BridgeResult<WebDatabaseStatus> {
    if rt.memory.allocator(REGION_WEB).is_err() {
        return Err((MandrillStatus::SubsystemDisabled, "REGION_WEB is disabled"));
    }
    let Ok(kernel) = rt.sql.pool_kernel(pool_id) else {
        emit_web_database_unhealthy(&rt.env, pool_id, "pool_not_found");
        return Err((MandrillStatus::NotFound, "SQL pool not found"));
    };
    let pool = kernel.pool().clone();
    let map_mem = |e: MemoryError| (map_memory_status(e), "web database REGION_WEB refused");
    let (recipe_layout, work_layout) = web_database_layouts().map_err(map_mem)?;
    let client_recipes = rt.memory.frames(REGION_WEB, 16, recipe_layout).map_err(map_mem)?;
    let panel_recipes = rt.memory.frames(REGION_WEB, 12, recipe_layout).map_err(map_mem)?;
    let run_frames = RunFrames::new(
        rt.memory.frames(REGION_WEB, 32, work_layout).map_err(map_mem)?,
        rt.memory.frames(REGION_WEB, 8, work_layout).map_err(map_mem)?,
    )
    .and_then(|rf| rf.with_cancellation(&rt.memory, REGION_WEB, 8, 4))
    .map_err(map_mem)?;
    let client = build_web_sql_client(rt, pool, client_recipes, prepared_readiness)?;
    let ready_eff = if prepared_readiness {
        web_database::readiness_prepared::<MandrillRuntimeEnv>(&client)
    } else {
        web_database::readiness::<MandrillRuntimeEnv>(&client)
    };
    let ready_frames = run_frames.try_clone().map_err(map_mem)?;
    let ready = match rt.env.block_on_with_frames(&ready_eff, ready_frames) {
        Exit::Success(ok) => ok,
        Exit::Fail(SqlError::Memory(m)) => {
            return Err((map_memory_status(m), "web database readiness memory refused"));
        }
        Exit::Fail(_) => false,
        Exit::Interrupted => return Err((MandrillStatus::Cancelled, "web database readiness cancelled")),
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            return Err((MandrillStatus::InternalDefect, "web database readiness defect"));
        }
    };
    let panel_storage = effect! {
        construction;
        pool: &panel_recipes,
        on_capacity: SqlError::Memory,
    }
    .map_err(map_mem)?;
    let panel_eff = web_database::sync_panel(
        &panel_storage,
        &client,
        core::convert::identity,
        |obs| effect_sync! { once; body: move || obs, },
    );
    drop(client);
    let sync_status = match rt.env.block_on_with_frames(&panel_eff, run_frames) {
        Exit::Success(obs) => WebDatabaseStatus {
            ready,
            sync_available: true,
            cdc_operations: obs.cdc_operations,
            main_wal_bytes: obs.main_wal_bytes,
            revert_wal_bytes: obs.revert_wal_bytes,
            network_sent_bytes: obs.network_sent_bytes,
            network_received_bytes: obs.network_received_bytes,
        },
        Exit::Fail(_) => WebDatabaseStatus {
            ready,
            sync_available: false,
            cdc_operations: 0,
            main_wal_bytes: 0,
            revert_wal_bytes: 0,
            network_sent_bytes: 0,
            network_received_bytes: 0,
        },
        Exit::Interrupted => return Err((MandrillStatus::Cancelled, "web database sync cancelled")),
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            return Err((MandrillStatus::InternalDefect, "web database sync defect"));
        }
    };
    if !sync_status.ready {
        emit_web_database_unhealthy(&rt.env, pool_id, "readiness_failed");
    }
    Ok(sync_status)
}

fn build_web_sql_client(
    rt: &MandrillRuntimeInner,
    pool: effect_sql::sqlx::TursoPool,
    recipes: effect::memory::FramePool<'static>,
    prepared_readiness: bool,
) -> BridgeResult<SqlClient> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "web database client REGION_WEB refused");
    if !prepared_readiness {
        return sql! {
            client;
            pool: pool,
            recipes: recipes,
        }
        .map_err(map_mem);
    }
    let session_pool = Arc::new(
        sql! {
            prepared_session_pool;
            memory: rt.memory,
            region: REGION_WEB,
            capacity: PreparedSqlSessionCapacity {
                sessions: 1,
                frames_per_session: 4,
            },
        }
        .map_err(map_mem)?,
    );
    let rows_pool: PreparedTursoRowsPool = sql! {
        prepared_native_rows;
        memory: rt.memory,
        region: REGION_WEB,
        capacity: PreparedTursoRowsCapacity {
            rows: 2,
            max_columns: 2,
            bytes_per_row: 128,
            column_name_bytes: 32,
            column_type_bytes: 32,
        },
    }
    .map_err(|err| match err {
        PreparedNativeRowsError::Region(m) => map_mem(m),
        PreparedNativeRowsError::Rows(_) => {
            (MandrillStatus::MemoryUnderbudget, "web database rows pool refused")
        }
    })?;
    sql! {
        client;
        pool: pool,
        recipes: recipes,
        session_pool: session_pool,
    }
    .map(|client| client.with_rows_pool(Arc::new(rows_pool)))
    .map_err(map_mem)
}

/// Evaluate `effect_server_web::identity::{admitted_stage, verified_bearer, prepared_verified_bearer,
/// verified_cookie, prepared_verified_cookie}` against a synthetic request header in `REGION_WEB`.
pub fn check_web_identity_stage(
    rt: &MandrillRuntimeInner,
    stage_kind: u32,
    max_concurrent: u32,
    header_bytes: usize,
    header_value: &str,
) -> BridgeResult<bool> {
    if stage_kind == 4 {
        return Err((
            MandrillStatus::SubsystemDisabled,
            "server_antiforgery requires BrowserSelection on RuntimeIdentityPolicies",
        ));
    }
    if stage_kind > 4 {
        return Err((MandrillStatus::InvalidArg, "invalid web identity stage_kind"));
    }
    if rt.memory.allocator(REGION_WEB).is_err() {
        return Err((MandrillStatus::SubsystemDisabled, "REGION_WEB is disabled"));
    }
    let max_nz = usize::try_from(max_concurrent)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, "identity stage max_concurrent must be > 0"))?;
    let engine = rt.identity.require_engine()?;
    let map_mem = |e: MemoryError| (map_memory_status(e), "web identity stage REGION_WEB refused");
    let layout = Layout::from_size_align(4096, 64)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid web identity frame layout"))?;
    let recipes = rt.memory.frames(REGION_WEB, 24, layout).map_err(map_mem)?;
    let run_frames = RunFrames::new(
        rt.memory.frames(REGION_WEB, 48, layout).map_err(map_mem)?,
        rt.memory.frames(REGION_WEB, 16, layout).map_err(map_mem)?,
    )
    .and_then(|rf| rf.with_cancellation(&rt.memory, REGION_WEB, 12, 4))
    .map_err(map_mem)?;
    let storage = effect! {
        construction;
        pool: &recipes,
        on_capacity: map_memory_status,
    }
    .map_err(map_mem)?;
    let admission =
        PreparedProviderAdmission::prepare(&rt.memory, REGION_WEB, max_nz, 0).map_err(map_mem)?;
    let guard = build_identity_guard(&storage, &engine.definition, stage_kind, header_bytes)?;
    let admitted = web_identity::admitted_stage(&storage, guard, admission, |err| match err {
        PreparedAdmissionError::Admission(a) => map_admission_error(a),
        PreparedAdmissionError::Memory(m) => map_memory_status(m),
    });
    let req = build_stage_request(stage_kind, header_value)?;
    let eff = admitted(req);
    match rt.env.block_on_with_frames(&eff, run_frames) {
        Exit::Success(ok) => {
            if !ok {
                rt.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect_server_web::identity",
                    "web.identity.stage_rejected",
                    &[("stage_kind", SinkFieldValue::I64(i64::from(stage_kind)))],
                );
            }
            Ok(ok)
        }
        Exit::Fail(st) => {
            rt.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_server_web::identity",
                "web.identity.stage_rejected",
                &[("stage_kind", SinkFieldValue::I64(i64::from(stage_kind)))],
            );
            Err((st, "web identity stage failed"))
        }
        Exit::Interrupted => Err((MandrillStatus::Cancelled, "web identity stage cancelled")),
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            Err((MandrillStatus::InternalDefect, "web identity stage defect"))
        }
    }
}

fn build_identity_guard(
    storage: &EffectConstruction<MandrillRuntimeEnv, MandrillStatus>,
    definition: &crate::identity::RuntimeIdentityDef,
    stage_kind: u32,
    header_bytes: usize,
) -> BridgeResult<effect_server_web::security::SecurityGuard<MandrillStatus, MandrillRuntimeEnv>> {
    match stage_kind {
        0 => Ok(web_identity::verified_bearer(storage, definition)),
        1 => {
            let cap = NonZeroUsize::new(header_bytes).ok_or((
                MandrillStatus::InvalidConfig,
                "prepared_verified_bearer header_bytes must be > 0",
            ))?;
            Ok(web_identity::prepared_verified_bearer(storage, definition, cap))
        }
        2 => Ok(web_identity::verified_cookie(storage, definition)),
        3 => {
            let cap = NonZeroUsize::new(header_bytes).ok_or((
                MandrillStatus::InvalidConfig,
                "prepared_verified_cookie header_bytes must be > 0",
            ))?;
            Ok(web_identity::prepared_verified_cookie(storage, definition, cap))
        }
        _ => Err((MandrillStatus::InvalidArg, "invalid web identity stage_kind")),
    }
}

fn build_stage_request(stage_kind: u32, header_value: &str) -> BridgeResult<Request> {
    let mut builder = http::Request::builder().method(Method::GET).uri("/");
    if !header_value.is_empty() {
        let hv = HeaderValue::from_str(header_value)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid identity stage header value"))?;
        let name = if stage_kind <= 1 {
            http::header::AUTHORIZATION
        } else {
            http::header::COOKIE
        };
        builder = builder.header(name, hv);
    }
    let http_req = builder
        .body(Body::empty())
        .map_err(|_| (MandrillStatus::InvalidArg, "failed building identity stage request"))?;
    let cancel = Cancellation::try_new()
        .map_err(|e| (map_memory_status(e), "identity stage cancel failed"))?;
    Request::from_native(http_req, cancel)
        .map_err(|_| (MandrillStatus::InternalDefect, "identity stage Request wrap failed"))
}

/// Render escaped HTML (`PreparedHtmlWriter::write_text` + optional trusted prefix/suffix)
/// strictly into a regional `Buffer<'static>` lease carved from `REGION_WEB`.
pub fn render_escaped_html_prepared(
    rt: &MandrillRuntimeInner,
    prefix_markup: &str,
    escaped_text: &str,
    suffix_markup: &str,
    buffer_bytes: usize,
) -> BridgeResult<String> {
    if rt.memory.allocator(REGION_WEB).is_err() {
        return Err((MandrillStatus::SubsystemDisabled, "REGION_WEB is disabled"));
    }
    let max_nz = NonZeroUsize::new(buffer_bytes)
        .ok_or((MandrillStatus::InvalidArg, "HTML buffer_bytes must be > 0"))?;
    let map_mem = |e: MemoryError| (map_memory_status(e), "PreparedHtmlWriter REGION_WEB refused");
    let pool = rt
        .memory
        .buffers(REGION_WEB, 1, Bytes::new(max_nz.get()))
        .map_err(map_mem)?;
    let lease = pool.checkout().map_err(map_mem)?;
    let reply = prepared_html_into::<_, ServerError, MandrillRuntimeEnv>(
        lease,
        (prefix_markup, escaped_text, suffix_markup),
        |(prefix, text, suffix), writer| {
            if !prefix.is_empty() {
                writer.write_trusted(prefix)?;
            }
            writer.write_text(text)?;
            if !suffix.is_empty() {
                writer.write_trusted(suffix)?;
            }
            Ok(())
        },
        core::convert::identity,
    )
    .map_err(|err| {
        let cap_i64 = i64::try_from(buffer_bytes).unwrap_or(i64::MAX);
        rt.env.otel_emit_borrowed(
            LogLevel::Warn,
            "effect_server_web::rendering",
            "web.rendering.overflow",
            &[("buffer_bytes", SinkFieldValue::I64(cap_i64))],
        );
        if let ServerError::Memory(m) = err {
            (map_memory_status(m), "PreparedHtmlWriter buffer overflow")
        } else {
            (MandrillStatus::InvalidArg, "PreparedHtmlWriter formatting failed")
        }
    })?;
    let finite = reply
        .into_finite(max_nz)
        .map_err(|_| (MandrillStatus::MemoryUnderbudget, "rendered HTML exceeds buffer_bytes"))?;
    let rendered = String::from_utf8(finite.bytes.to_vec())
        .map_err(|_| (MandrillStatus::InternalDefect, "non-UTF-8 rendered HTML"))?;
    drop(finite);
    drop(pool);
    Ok(rendered)
}
