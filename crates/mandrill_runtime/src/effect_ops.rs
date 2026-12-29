//! Thin C-ABI core services standing strictly on `crates/effect`:
//! regional `Cache` (`PreparedCacheStorage` + ACL2 LRU/byte/TTL accounting + single-flight),
//! `WeakCache` (`PreparedWeakCacheStorage`), `PreparedDependencyCache`
//! (`PreparedDependencyStorage` + `PreparedDependencyPool`), `EnvConfigSource`,
//! `NativeOsRandomBytes`, `JsonWriter` / `PreparedJsonWriterPool`, and companion
//! data services in `effect_data_ops.rs`.

#[path = "effect_data_ops.rs"]
pub mod data;

pub use data::{parse_json_to_tlv, parse_json_value};

use crate::abi::MandrillStatus;
use crate::event_ring::StackFmt;
use crate::ffi::{
    BridgeResult, RegionalHandleTable, RegionalMap, map_defect_status, map_memory_status,
};
use crate::memory::BASE_ALIGNMENT;
use crate::runtime::{
    MandrillRuntimeEnv, MandrillRuntimeInner, TrackedTask, status_name, u64_to_i64_sat,
    usize_to_i64_sat,
};
use crate::tokio_ops::{await_with_prepared_timeout, map_clock_err};
use data::{
    ConfigStoreTable, MetricRecorderTable, demand_from_storage_bytes, json_writer_pool_demand,
    map_schema_issue, prepare_single_partition_memory,
};
use effect::memory::{
    Bytes, FixedVector, Memory, MemoryError, MemoryPolicy, MetadataLock, PreparedMemory,
    RegionAllocator, RegionId, RunFrames,
};
use effect::{
    Cache, CacheAdmission, CacheCapacity, CacheConfig, CacheKey, CacheObservation, CacheOptions,
    CachePartition, CacheTtl, Cancellation, Config, ConfigError, ConfigPath, ConfigSource,
    Deferred, DependencyCacheError, Effect, Exit, GaugeValue, JsonValue, JsonWriter,
    JsonWriterPolicy, LogLevel, MetricDescriptor, MetricDomain, MetricError, MetricKind,
    MetricLabels, MetricName, MetricSample, MetricValue, PanicMessageOverflow,
    PreparedCacheCapacity, PreparedCacheStorage, PreparedCleanupConfig, PreparedCleanupPool,
    PreparedDependencyCache, PreparedDependencyPolicy, PreparedDependencyPool,
    PreparedDependencyStorage, PreparedJsonWriterCapacity, PreparedJsonWriterPool,
    PreparedPanicConfig, PreparedPanicPool, PreparedScopeLimits, PreparedWeakCacheCapacity,
    PreparedWeakCacheStorage, SchemaIssue, SharedValue, WeakCache, WeakCacheValue, cache,
    dependency_cache, effect, effect_fail, effect_future, effect_resource, effect_scope,
    effect_sync, effect_try_future, effect_try_sync, json_string, memory_write, weak_cache,
};
use effect_tracing::SinkFieldValue;
use effect_server::partition_demand::{
    PartitionDemand, fixed_vector_demand, frame_pool_demand, layout_envelope,
    prepared_cleanup_pool_demand, prepared_panic_pool_demand, run_frames_demand,
};
use effect_server_identity::presets::{NativeOsRandomBytes, NativeRandomBytes};
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

const REGION_EFFECT_CACHE: RegionId = RegionId::named("mandrill.effect.cache");
const REGION_EFFECT_WEAK_CACHE: RegionId = RegionId::named("mandrill.effect.weak_cache");
const REGION_EFFECT_DEP_CACHE: RegionId = RegionId::named("mandrill.effect.dep_cache");
const REGION_EFFECT_JSON_WRITER: RegionId = RegionId::named("mandrill.effect.json_writer");

const DEFAULT_CACHE_MAX_ACTIVE: usize = 8;
const CACHE_CLEANUP_ENTRIES: usize = 4;

static CACHE_ACTOR_SEQ: AtomicU64 = AtomicU64::new(1);

// ===========================================================================
// Process Environment `ConfigSource`
// ===========================================================================

/// Single-segment process environment `ConfigSource` exposed through `effect::Config`.
#[derive(Clone, Copy, Debug, Default)]
pub struct EnvConfigSource;

impl ConfigSource for EnvConfigSource {
    type Error = MandrillStatus;

    fn load(&self, path: ConfigPath) -> Effect<Option<Arc<JsonValue>>, Self::Error> {
        let key = path.segments().first().cloned();
        effect_try_sync! {
            body: move || {
                let Some(ref key) = key else {
                    return Err(MandrillStatus::InvalidArg);
                };
                match std::env::var(key.as_ref()) {
                    Ok(val) => Ok(Some(Arc::new(JsonValue::String(val)))),
                    Err(std::env::VarError::NotPresent) => Ok(None),
                    Err(std::env::VarError::NotUnicode(_)) => Err(MandrillStatus::ProtocolError),
                }
            },
            on_error: core::convert::identity,
        }
    }
}

// ===========================================================================
// Shared Regional Scoped-Cache Funding (Zero Magic Cushions)
// ===========================================================================

#[derive(Clone, Copy, Debug)]
enum CacheError {
    Miss,
    Capacity(MemoryError),
    ActiveLimit,
    Aborted,
}

const fn map_cache_err(err: CacheError) -> (MandrillStatus, &'static str) {
    match err {
        CacheError::Miss => (MandrillStatus::NotFound, "cache miss"),
        CacheError::Capacity(m) => (map_memory_status(m), "prepared cache storage refused"),
        CacheError::ActiveLimit => (MandrillStatus::NoSlot, "cache active admission limit reached"),
        CacheError::Aborted => (MandrillStatus::Cancelled, "cache compute flight aborted"),
    }
}

fn cache_storage_alloc_count(cap: PreparedCacheCapacity) -> Result<usize, MemoryError> {
    32usize
        .checked_add(cap.lookups.get())
        .and_then(|n| n.checked_add(cap.active.get().checked_mul(6)?))
        .and_then(|n| n.checked_add(cap.entries.get().checked_mul(2)?))
        .and_then(|n| n.checked_add(cap.cleanup_outcomes.get().checked_mul(2)?))
        .and_then(|n| n.checked_add(cap.maintenance_outcomes.get().checked_mul(2)?))
        .ok_or(MemoryError::ArithmeticOverflow)
}

fn build_cache_capacity(
    retention: CacheCapacity,
    max_entries_for_sizing: usize,
    max_active: NonZeroUsize,
) -> BridgeResult<PreparedCacheCapacity> {
    let lookups = max_active.saturating_add(4);
    let diagnostics = max_active.saturating_add(4);
    let two = NonZeroUsize::MIN.saturating_add(1);
    let observers = max_active.saturating_mul(two).saturating_add(8);
    let entries_raw = max_entries_for_sizing
        .checked_add(max_active.get())
        .and_then(|n| n.checked_add(lookups.get()))
        .and_then(|n| n.checked_add(4))
        .ok_or((MandrillStatus::InvalidConfig, "cache entries capacity overflow"))?;
    let entries = NonZeroUsize::new(entries_raw)
        .ok_or((MandrillStatus::InvalidConfig, "cache entries capacity invalid"))?;
    let keys = entries.saturating_add(lookups.get()).saturating_add(4);
    let values = entries.saturating_add(max_active.get()).saturating_add(4);
    let cleanup_outcomes = max_active
        .saturating_add(lookups.get())
        .saturating_add(diagnostics.get())
        .saturating_add(4);
    let maintenance_outcomes = lookups.saturating_add(4);
    let errors_raw = cleanup_outcomes
        .get()
        .checked_mul(CACHE_CLEANUP_ENTRIES + 2)
        .and_then(|n| n.checked_add(8))
        .ok_or((MandrillStatus::InvalidConfig, "cache error slot count overflow"))?;
    let errors = NonZeroUsize::new(errors_raw)
        .ok_or((MandrillStatus::InvalidConfig, "cache error slot count invalid"))?;
    Ok(PreparedCacheCapacity {
        retention,
        active: max_active,
        lookups,
        diagnostics,
        observers,
        keys,
        entries,
        values,
        errors,
        cleanup_outcomes,
        maintenance_outcomes,
        cleanup_entries: CACHE_CLEANUP_ENTRIES,
    })
}

struct ScopedCacheRuntime<E: Send + 'static> {
    memory: PreparedMemory<'static>,
    storage: effect::EffectConstruction<MandrillRuntimeEnv, SharedValue<E>>,
    owner: effect::PreparedScopeOwner<SharedValue<E>>,
    run_frames: RunFrames,
}

const SCOPE_PANIC_CFG: PreparedPanicConfig = PreparedPanicConfig {
    slots: 16,
    bytes_per_message: Bytes::new(128),
    overflow: PanicMessageOverflow::Utf8Prefix,
};

const SCOPE_LIMITS: PreparedScopeLimits = PreparedScopeLimits {
    finalizers: 8,
    segments: 0,
};

fn compute_scoped_cache_demand<E: Send + 'static>(
    extra_demand: PartitionDemand,
    work_layout: Layout,
) -> BridgeResult<(Layout, PartitionDemand)> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "cache scope memory refused");
    let base_layout = Layout::from_size_align(4096, 64)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid cache scope frame layout"))?;
    let layout = layout_envelope(&[base_layout, work_layout]).map_err(map_mem)?;
    let scope_demand = SCOPE_LIMITS
        .pool_demand::<SharedValue<E>>(2)
        .map_err(map_mem)?;
    let total_demand = extra_demand
        .checked_add(frame_pool_demand(16, layout).map_err(map_mem)?)
        .and_then(|d| d.checked_add(frame_pool_demand(16, layout)?))
        .and_then(|d| d.checked_add(run_frames_demand(64, layout, 16, layout, 8, 8, 16, 4)?))
        .and_then(|d| d.checked_add(prepared_cleanup_pool_demand::<SharedValue<E>>(16, 8)?))
        .and_then(|d| d.checked_add(prepared_panic_pool_demand(SCOPE_PANIC_CFG)?))
        .and_then(|d| {
            d.checked_add(demand_from_storage_bytes(
                scope_demand.storage_payload,
                scope_demand.allocation_requests,
                BASE_ALIGNMENT,
            )?)
        })
        .map_err(map_mem)?;
    Ok((layout, total_demand))
}

fn prepare_scoped_cache_runtime<E: Send + 'static>(
    alloc: RegionAllocator<'static>,
    region: RegionId,
    extra_demand: PartitionDemand,
    work_layout: Layout,
    on_capacity: fn(MemoryError) -> SharedValue<E>,
) -> BridgeResult<ScopedCacheRuntime<E>> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "cache scope memory refused");
    let (layout, total_demand) = compute_scoped_cache_demand::<E>(extra_demand, work_layout)?;
    let mem = prepare_single_partition_memory(alloc, region, total_demand, MemoryPolicy::PreparedReuse)?;
    let recipes = mem.frames(region, 16, layout).map_err(map_mem)?;
    let run_frames = RunFrames::new(
        mem.frames(region, 64, layout).map_err(map_mem)?,
        mem.frames(region, 16, layout).map_err(map_mem)?,
    )
    .and_then(|rf| rf.with_cancellation(&mem, region, 8, 8))
    .and_then(|rf| {
        rf.with_child_cancellation_groups(
            &mem,
            region,
            16,
            8,
            NonZeroUsize::MIN.saturating_add(3),
            NonZeroUsize::MIN.saturating_add(15),
        )
    })
    .map_err(map_mem)?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<SharedValue<E>>::prepare(&mem, region, 16, 8).map_err(map_mem)?,
        mem.frames(
            region,
            16,
            PreparedCleanupPool::<SharedValue<E>>::frame_layout(),
        )
        .map_err(map_mem)?,
    );
    let panics = PreparedPanicPool::prepare(&mem, region, SCOPE_PANIC_CFG).map_err(map_mem)?;
    let owner = effect_scope! {
        prepare;
        memory: &mem,
        metadata: region,
        limits: SCOPE_LIMITS,
        callbacks: mem.frames(region, 16, layout).map_err(map_mem)?,
        cleanup: cleanup,
        panic_diagnostics: panics,
    }
    .map_err(map_mem)?;
    let storage = effect! {
        construction;
        pool: &recipes,
        on_capacity: on_capacity,
    }
    .map_err(map_mem)?;
    Ok(ScopedCacheRuntime {
        memory: mem,
        storage,
        owner,
        run_frames,
    })
}

fn map_scope_open_outcome<E: Send + 'static>(
    primary: &effect::PrimaryOutcomeRef<'_, SharedValue<E>>,
) -> (MandrillStatus, &'static str) {
    match primary {
        effect::PrimaryOutcomeRef::Failed(_) => {
            (MandrillStatus::InternalDefect, "cache scope returned Fail")
        }
        effect::PrimaryOutcomeRef::WasInterrupted => {
            (MandrillStatus::Cancelled, "cache scope interrupted")
        }
        effect::PrimaryOutcomeRef::Defected(d) => {
            (map_defect_status(d), "cache scope died with defect")
        }
        effect::PrimaryOutcomeRef::Succeeded => (
            MandrillStatus::InternalDefect,
            "cache scope exited before sending handle",
        ),
    }
}

fn await_deferred_bounded<A, E>(
    env: &Arc<MandrillRuntimeEnv>,
    deferred: &Deferred<A, E>,
    limit: Duration,
    timeout_msg: &'static str,
) -> BridgeResult<Exit<A, E>>
where
    A: Send + 'static,
    E: Send + 'static,
{
    let sleep = env
        .prepared_clock
        .reserve_sleep(limit)
        .map_err(|err| (map_clock_err(&err), timeout_msg))?;
    let deferred = deferred.clone();
    let env_wait = Arc::clone(env);
    let program: Effect<Exit<A, E>, MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
        once;
        body: move |cancel: Cancellation| async move {
            let defer_cancel = cancel.try_clone().map_err(map_memory_status)?;
            await_with_prepared_timeout(
                env_wait.await_deferred(&deferred, defer_cancel),
                sleep,
                cancel,
            )
            .await
        },
        on_error: core::convert::identity,
    };
    let exit = env
        .block_on_framed(&program)
        .map_err(|e| (map_memory_status(e), timeout_msg))?;
    match exit {
        Exit::Success(inner) => Ok(inner),
        Exit::Fail(st) => Err((st, timeout_msg)),
        Exit::Interrupted => Err((MandrillStatus::Cancelled, timeout_msg)),
        Exit::Die(d) => Err((map_defect_status(&d), timeout_msg)),
        Exit::FinalizationFailed(_) => Err((MandrillStatus::InternalDefect, timeout_msg)),
    }
}

fn spawn_scoped_actor<H: Send + 'static, E: Send + 'static>(
    env: &Arc<MandrillRuntimeEnv>,
    label: &'static str,
    sealed_mem: Memory<'static>,
    cache_frames: RunFrames,
    lifecycle: Effect<(), SharedValue<E>, MandrillRuntimeEnv>,
    ready: &Deferred<H, (MandrillStatus, &'static str)>,
) -> BridgeResult<(H, TrackedTask)> {
    if env.is_shutdown_requested() {
        sealed_mem.close();
        drop(sealed_mem);
        return Err((MandrillStatus::Closed, "runtime shutdown requested"));
    }
    let ready_for_err = ready.clone();
    let env_clone = Arc::clone(env);
    let seq = CACHE_ACTOR_SEQ.fetch_add(1, Ordering::Relaxed);
    let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
    let inflight = crate::event_ring::InFlightGuard::begin_actor(
        Arc::clone(env),
        crate::event_ring::InFlightMeta {
            op_id: crate::event_ring::CACHE_ACTOR_OP_BASE | seq,
            subsystem: "cache",
            label,
            resource_id: seq,
            trace_id_hi: trace_hi,
            trace_id_lo: trace_lo,
            span_id,
        },
    );
    let inflight_slot = MetadataLock::new(Some(inflight));
    let env_rel = Arc::clone(&env_clone);
    let guarded_lifecycle: Effect<(), SharedValue<E>, MandrillRuntimeEnv> = effect_resource! {
        ensuring;
        program: lifecycle,
        release: move |primary: effect::PrimaryOutcomeRef<'_, SharedValue<E>>| {
            let err = map_scope_open_outcome(&primary);
            let env_rel = Arc::clone(&env_rel);
            let ready_for_err = ready_for_err.clone();
            let guard = inflight_slot.with(Option::take);
            effect_sync! {
                once;
                body: move || {
                    let _ = env_rel.complete_deferred_now(&ready_for_err, Exit::Fail(err));
                    drop(guard);
                },
            }
        },
    };
    let close_mem: fn(Memory<'static>) = |mem| {
        mem.close();
        drop(mem);
    };
    let join_handle = env.spawn_tracked_handle(async move {
        let _mem_guard = effect::effect_drop_guard! {
            value: sealed_mem,
            cleanup: close_mem,
        };
        let _ = effect! {
            run_with_frames;
            program: guarded_lifecycle,
            environment: env_clone,
            frames: cache_frames,
        }
        .await;
    });
    let open_exit = await_deferred_bounded(
        env,
        ready,
        Duration::from_secs(3),
        "timed out opening cache scope",
    )?;
    let handle = match open_exit {
        Exit::Success(h) => h,
        Exit::Fail(err) => return Err(err),
        Exit::Interrupted => return Err((MandrillStatus::Cancelled, "cache open interrupted")),
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            return Err((MandrillStatus::InternalDefect, "cache startup defect"));
        }
    };
    Ok((handle, join_handle))
}

fn close_actor_bounded(
    env: &Arc<MandrillRuntimeEnv>,
    close_signal: &Cancellation,
    join_handle: Option<TrackedTask>,
) {
    let _ = close_signal.request();
    if let Some(join) = join_handle {
        let timeout = Duration::from_millis(u64::from(env.policy.teardown_drain_timeout_ms));
        env.join_task_sync(&join, timeout);
    }
}

// ===========================================================================
// 1A. Fixed Regional `Cache` + Exact ACL2 Domain 17 LRU/Byte/TTL Accounting
//     + Real Single-Flight Coalescing (`effect::Cache::get_observed` + `Deferred`)
// ===========================================================================

#[derive(Clone)]
struct CachedEntry {
    bytes: Arc<[u8]>,
    expires_at: Option<Duration>,
}

struct LruLedgerEntry {
    key: Arc<[u8]>,
    entry_bytes: usize,
    expires_at: Option<Duration>,
}

/// Exact regional LRU + byte-budget + TTL accounting ledger matching ACL2 Domain 17
/// (`cl/formal/kernels/cache-accounting-kernel.lisp`):
/// - Oldest (LRU) at index 0, newest (MRU) at tail.
/// - Invariants: `total_bytes == sum(entry_bytes) <= max_total_bytes` and `len <= max_entries`.
struct LruLedger {
    max_entries: usize,
    max_total_bytes: usize,
    entries: FixedVector<'static, LruLedgerEntry>,
    total_bytes: usize,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum TouchOutcome {
    Live,
    Expired,
    Missing,
}

impl LruLedger {
    const fn is_expired(entry: &LruLedgerEntry, now: Duration) -> bool {
        match entry.expires_at {
            Some(exp) => now.as_nanos() >= exp.as_nanos(),
            None => false,
        }
    }

    fn purge_expired(&mut self, now: Duration) -> Vec<Arc<[u8]>> {
        let mut expired = Vec::new();
        let mut idx = self.entries.len();
        while idx > 0 {
            idx -= 1;
            let is_exp = self
                .entries
                .as_slice()
                .get(idx)
                .is_some_and(|e| Self::is_expired(e, now));
            if is_exp
                && let Some(removed) = self.remove_at_preserving_order(idx)
            {
                self.total_bytes = self.total_bytes.saturating_sub(removed.entry_bytes);
                expired.push(removed.key);
            }
        }
        expired
    }

    fn remove_at_preserving_order(&mut self, pos: usize) -> Option<LruLedgerEntry> {
        if let Some(tail) = self.entries.as_mut_slice().get_mut(pos..) {
            tail.rotate_left(1);
        }
        self.entries.pop()
    }

    fn remove_key(&mut self, key: &[u8]) -> bool {
        let pos = self
            .entries
            .as_slice()
            .iter()
            .position(|e| e.key.as_ref() == key);
        if let Some(idx) = pos
            && let Some(removed) = self.remove_at_preserving_order(idx)
        {
            self.total_bytes = self.total_bytes.saturating_sub(removed.entry_bytes);
            return true;
        }
        false
    }

    fn put_step(
        &mut self,
        key: &Arc<[u8]>,
        entry_bytes: usize,
        now: Duration,
        expires_at: Option<Duration>,
    ) -> BridgeResult<Vec<Arc<[u8]>>> {
        if entry_bytes > self.max_total_bytes {
            return Err((
                MandrillStatus::MemoryUnderbudget,
                "cache entry exceeds configured max_total_bytes",
            ));
        }
        let mut evicted = self.purge_expired(now);
        let _ = self.remove_key(key.as_ref());
        let cap_entries = self.max_entries.saturating_sub(1);
        let cap_bytes = self.max_total_bytes.saturating_sub(entry_bytes);
        while self.entries.len() > cap_entries || self.total_bytes > cap_bytes {
            let Some(oldest) = self.entries.remove_first() else {
                break;
            };
            self.total_bytes = self.total_bytes.saturating_sub(oldest.entry_bytes);
            evicted.push(oldest.key);
        }
        let entry = LruLedgerEntry {
            key: Arc::clone(key),
            entry_bytes,
            expires_at,
        };
        if self.entries.push(entry).is_err() {
            return Err((MandrillStatus::NoSlot, "cache ledger capacity exhausted"));
        }
        self.total_bytes = self.total_bytes.saturating_add(entry_bytes);
        Ok(evicted)
    }

    fn touch_on_get(&mut self, key: &[u8], now: Duration) -> TouchOutcome {
        let Some(pos) = self
            .entries
            .as_slice()
            .iter()
            .position(|e| e.key.as_ref() == key)
        else {
            return TouchOutcome::Missing;
        };
        let expired = self
            .entries
            .as_slice()
            .get(pos)
            .is_some_and(|e| Self::is_expired(e, now));
        if expired {
            if let Some(removed) = self.remove_at_preserving_order(pos) {
                self.total_bytes = self.total_bytes.saturating_sub(removed.entry_bytes);
            }
            return TouchOutcome::Expired;
        }
        if let Some(tail) = self.entries.as_mut_slice().get_mut(pos..) {
            tail.rotate_left(1);
        }
        TouchOutcome::Live
    }

    fn clear(&mut self) {
        self.entries.clear();
        self.total_bytes = 0;
    }

    fn stats(&mut self, now: Duration) -> (usize, usize, Vec<Arc<[u8]>>) {
        let expired = self.purge_expired(now);
        (self.entries.len(), self.total_bytes, expired)
    }
}

struct InFlightCompute {
    token: u64,
    key: Arc<[u8]>,
    started: Deferred<(), ()>,
    result: Deferred<CachedEntry, CacheError>,
    leader_task: Option<TrackedTask>,
}

type InFlightMap = Arc<RegionalMap<Arc<[u8]>, InFlightCompute>>;
type RuntimeCache = Cache<Arc<[u8]>, CachedEntry, CacheError>;

struct LiveCache {
    cache: Option<RuntimeCache>,
    op_frames: Option<RunFrames>,
    ledger: MetadataLock<Option<LruLedger>>,
    inflight: InFlightMap,
    next_flight_token: AtomicU64,
    default_ttl_ms: u64,
    max_active: usize,
    close_signal: Cancellation,
    join_handle: Option<TrackedTask>,
}

/// Outcome of `mandrill_effect_cache_get_or_compute_begin`.
pub enum ComputeBeginOutcome {
    Hit {
        bytes: Arc<[u8]>,
        observation: CacheObservation,
    },
    Leader {
        token: u64,
    },
}

fn make_cache_loader(
    inflight: InFlightMap,
) -> impl Fn(CacheKey<Arc<[u8]>>) -> Effect<CachedEntry, CacheError, MandrillRuntimeEnv>
+ Send
+ Sync
+ 'static {
    move |key: CacheKey<Arc<[u8]>>| {
        let key_ref: &Arc<[u8]> = &key;
        let found = inflight.get_with(key_ref, |f| (f.started.clone(), f.result.clone()));
        let Some((started, result_def)) = found else {
            return effect_fail! { error: CacheError::Miss };
        };
        effect_future! {
            exit_with_context;
            body: move |env: Arc<MandrillRuntimeEnv>, ctx| {
                let started = started.clone();
                let result_def = result_def.clone();
                async move {
                    let _ = env.complete_deferred_now(&started, Exit::Success(()));
                    let cancel = match ctx.cancellation().and_then(Cancellation::try_clone) {
                        Ok(c) => c,
                        Err(mem) => return Exit::Fail(CacheError::Capacity(mem)),
                    };
                    env.await_deferred(&result_def, cancel).await
                }
            },
        }
    }
}

impl LiveCache {
    fn open(
        alloc: RegionAllocator<'static>,
        env: &Arc<MandrillRuntimeEnv>,
        max_entries: NonZeroUsize,
        max_total_bytes: usize,
        default_ttl_ms: u64,
        max_active: NonZeroUsize,
    ) -> BridgeResult<Self> {
        let map_mem = |e: MemoryError| (map_memory_status(e), "PreparedCacheStorage memory refused");
        let cache_cap =
            build_cache_capacity(CacheCapacity::Bounded(max_entries), max_entries.get(), max_active)?;
        let cache_raw =
            PreparedCacheStorage::<Arc<[u8]>, CachedEntry, CacheError>::storage_bytes(cache_cap)
                .map_err(map_mem)?;
        let cache_allocs = cache_storage_alloc_count(cache_cap).map_err(map_mem)?;
        let extra = demand_from_storage_bytes(cache_raw, cache_allocs, BASE_ALIGNMENT)
            .and_then(|d| d.checked_add(fixed_vector_demand::<LruLedgerEntry>(max_entries.get())?))
            .map_err(map_mem)?;
        let work_layout =
            Cache::<Arc<[u8]>, CachedEntry, CacheError>::work_frame_layout().map_err(map_mem)?;
        let scoped = prepare_scoped_cache_runtime(
            alloc,
            REGION_EFFECT_CACHE,
            extra,
            work_layout,
            |e| SharedValue::new(CacheError::Capacity(e)),
        )?;
        let prepared_storage =
            PreparedCacheStorage::prepare(&scoped.memory, REGION_EFFECT_CACHE, cache_cap)
                .map_err(map_mem)?;
        let ledger_vec = FixedVector::prepare(
            scoped.memory.allocator(REGION_EFFECT_CACHE).map_err(map_mem)?,
            max_entries.get(),
        )
        .map_err(map_mem)?;
        let op_frames = scoped
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "cache op_frames clone refused"))?;
        let close_signal = Cancellation::try_new()
            .map_err(|e| (map_memory_status(e), "cache close cancellation refused"))?;
        let close_for_actor = close_signal
            .try_clone()
            .map_err(|e| (map_memory_status(e), "cache close cancellation clone refused"))?;
        let ready = Deferred::<RuntimeCache, (MandrillStatus, &'static str)>::new();
        let inflight: InFlightMap = Arc::new(RegionalMap::new());
        let lifecycle = Self::build_lifecycle(
            scoped.storage,
            scoped.owner,
            CacheBuildConfig {
                max_entries,
                default_ttl_ms,
                max_active,
                prepared: prepared_storage,
                inflight: Arc::clone(&inflight),
                ready: ready.clone(),
                close_signal: close_for_actor,
            },
        )?;
        let sealed_mem = scoped.memory.seal();
        let (cache, join_handle) = spawn_scoped_actor(
            env,
            "cache_scope",
            sealed_mem,
            scoped.run_frames,
            lifecycle,
            &ready,
        )?;
        let ledger = LruLedger {
            max_entries: max_entries.get(),
            max_total_bytes,
            entries: ledger_vec,
            total_bytes: 0,
        };
        Ok(Self {
            cache: Some(cache),
            op_frames: Some(op_frames),
            ledger: MetadataLock::new(Some(ledger)),
            inflight,
            next_flight_token: AtomicU64::new(1),
            default_ttl_ms,
            max_active: max_active.get(),
            close_signal,
            join_handle: Some(join_handle),
        })
    }

    fn build_lifecycle(
        storage: effect::EffectConstruction<MandrillRuntimeEnv, SharedValue<CacheError>>,
        owner: effect::PreparedScopeOwner<SharedValue<CacheError>>,
        build: CacheBuildConfig,
    ) -> BridgeResult<Effect<(), SharedValue<CacheError>, MandrillRuntimeEnv>> {
        let CacheBuildConfig {
            max_entries,
            default_ttl_ms,
            max_active,
            prepared,
            inflight,
            ready,
            close_signal,
        } = build;
        let cfg = CacheConfig::<Arc<[u8]>, CacheError> {
            equal: Arc::new(|a, b| a.as_ref() == b.as_ref()),
            ttl: None,
            capacity: CacheCapacity::Bounded(max_entries),
            cache_failure: Arc::new(|_| false),
        };
        let ttl = (default_ttl_ms > 0).then(|| Duration::from_millis(default_ttl_ms));
        let options = CacheOptions {
            ttl: CacheTtl::Fixed(ttl),
            admission: CacheAdmission::Bounded {
                maximum: max_active,
                capacity_error: Arc::new(|| CacheError::ActiveLimit),
            },
        };
        effect_scope! {
            prepared;
            owner: owner,
            body: move |prepared_scope| {
                let scope = match effect_scope! {
                    from_prepared;
                    scope: prepared_scope,
                    storage: &storage,
                } {
                    Ok(s) => s,
                    Err(mem) => {
                        return effect_fail! { error: SharedValue::new(CacheError::Capacity(mem)) };
                    }
                };
                let loader = make_cache_loader(inflight);
                let cache_eff = cache! {
                    scope: scope,
                    config: cfg,
                    options: options,
                    memory: prepared,
                    on_capacity: CacheError::Capacity,
                    load_shared: loader,
                };
                effect! {
                    bind;
                    program: cache_eff,
                    body: move |cache_handle| {
                        let ready = ready.clone();
                        let close_signal = close_signal.try_clone().ok();
                        effect_future! {
                            exit_with_context;
                            body: move |env: Arc<MandrillRuntimeEnv>, _ctx| {
                                let ready = ready.clone();
                                let cloned = cache_handle.try_clone();
                                let close_signal =
                                    close_signal.as_ref().and_then(|c| c.try_clone().ok());
                                async move {
                                    match cloned {
                                        Ok(c) => {
                                            let _ = env.complete_deferred_now(&ready, Exit::Success(c));
                                        }
                                        Err(mem) => {
                                            let _ = env.complete_deferred_now(
                                                &ready,
                                                Exit::Fail((
                                                    map_memory_status(mem),
                                                    "effect::Cache handle clone failed",
                                                )),
                                            );
                                        }
                                    }
                                    if let Some(sig) = close_signal {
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
        .map_err(|e| (map_memory_status(e), "cache prepared scope effect refused"))
    }

    fn clone_handle(&self) -> Result<(RuntimeCache, RunFrames), MandrillStatus> {
        let cache = self
            .cache
            .as_ref()
            .ok_or(MandrillStatus::Closed)?
            .try_clone()
            .map_err(map_memory_status)?;
        let frames = self
            .op_frames
            .as_ref()
            .ok_or(MandrillStatus::Closed)?
            .try_clone()
            .map_err(map_memory_status)?;
        Ok((cache, frames))
    }

    fn effective_expiry(&self, now: Duration, ttl_ms: u64) -> Option<Duration> {
        let eff_ms = if ttl_ms > 0 {
            ttl_ms
        } else {
            self.default_ttl_ms
        };
        (eff_ms > 0).then(|| now.saturating_add(Duration::from_millis(eff_ms)))
    }

    fn abort_all_inflight(&self, env: &Arc<MandrillRuntimeEnv>) {
        self.inflight.drain_each(|_, mut f| {
            let _ = env.complete_deferred_now(&f.started, Exit::Success(()));
            let _ = env.complete_deferred_now(&f.result, Exit::Fail(CacheError::Aborted));
            if let Some(task) = f.leader_task.take() {
                let timeout = Duration::from_millis(u64::from(env.policy.teardown_drain_timeout_ms));
                env.join_task_sync(&task, timeout);
            }
        });
    }

    fn close(mut self, env: &Arc<MandrillRuntimeEnv>) {
        self.abort_all_inflight(env);
        let _ = self.ledger.with(Option::take);
        drop(self.op_frames.take());
        drop(self.cache.take());
        close_actor_bounded(env, &self.close_signal, self.join_handle.take());
    }
}

struct CacheBuildConfig {
    max_entries: NonZeroUsize,
    default_ttl_ms: u64,
    max_active: NonZeroUsize,
    prepared: PreparedCacheStorage<Arc<[u8]>, CachedEntry, CacheError>,
    inflight: InFlightMap,
    ready: Deferred<RuntimeCache, (MandrillStatus, &'static str)>,
    close_signal: Cancellation,
}

fn invalidate_keys_in_cache(
    env: &Arc<MandrillRuntimeEnv>,
    cache: &RuntimeCache,
    frames: &RunFrames,
    keys: &[Arc<[u8]>],
) {
    for k in keys {
        if let Ok(f) = frames.try_clone() {
            let eff = cache.invalidate::<MandrillRuntimeEnv>(Arc::clone(k));
            let _ = env.block_on_with_frames(&eff, f);
        }
    }
}

fn map_cache_shared_err(err: &SharedValue<CacheError>) -> (MandrillStatus, &'static str) {
    match err.with(|e| *e) {
        Ok(ce) => map_cache_err(ce),
        Err(d) => (map_defect_status(&d), "cache error read defect"),
    }
}

// ===========================================================================
// 1B. Regional `WeakCache` (`PreparedWeakCacheStorage`)
// ===========================================================================

type RuntimeWeakCache = WeakCache<Vec<u8>, Arc<[u8]>, CacheError>;
type RetainedWeakEntry = WeakCacheValue<Vec<u8>, Arc<[u8]>, CacheError>;
type WeakRetainedKey = (Option<String>, Vec<u8>);

struct LiveWeakCache {
    cache: Option<RuntimeWeakCache>,
    op_frames: Option<RunFrames>,
    associations: usize,
    keys: RegionalMap<Vec<u8>, Arc<Vec<u8>>>,
    retained: RegionalMap<WeakRetainedKey, RetainedWeakEntry>,
    close_signal: Cancellation,
    join_handle: Option<TrackedTask>,
}

impl LiveWeakCache {
    fn open(
        alloc: RegionAllocator<'static>,
        env: &Arc<MandrillRuntimeEnv>,
        associations: usize,
        active: NonZeroUsize,
    ) -> BridgeResult<Self> {
        if associations == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "weak_cache associations must be > 0",
            ));
        }
        let map_mem = |e: MemoryError| {
            (map_memory_status(e), "PreparedWeakCacheStorage memory refused")
        };
        let lookups = active.saturating_add(4);
        let diagnostics = active.saturating_add(4);
        let two = NonZeroUsize::MIN.saturating_add(1);
        let observers = active.saturating_mul(two).saturating_add(8);
        let wcap = PreparedWeakCacheCapacity {
            associations,
            active,
            lookups,
            diagnostics,
            observers,
        };
        let raw = PreparedWeakCacheStorage::<Vec<u8>, Arc<[u8]>, CacheError>::storage_bytes(wcap)
            .map_err(map_mem)?;
        let derived_cap = build_cache_capacity(CacheCapacity::NoRetention, associations, active)?;
        let allocs = cache_storage_alloc_count(derived_cap)
            .and_then(|n| n.checked_add(4).ok_or(MemoryError::ArithmeticOverflow))
            .map_err(map_mem)?;
        let extra = demand_from_storage_bytes(raw, allocs, BASE_ALIGNMENT).map_err(map_mem)?;
        let work_layout =
            Cache::<Vec<u8>, Arc<[u8]>, CacheError>::work_frame_layout().map_err(map_mem)?;
        let scoped = prepare_scoped_cache_runtime(
            alloc,
            REGION_EFFECT_WEAK_CACHE,
            extra,
            work_layout,
            |e| SharedValue::new(CacheError::Capacity(e)),
        )?;
        let prepared_storage =
            PreparedWeakCacheStorage::prepare(&scoped.memory, REGION_EFFECT_WEAK_CACHE, wcap)
                .map_err(map_mem)?;
        let op_frames = scoped
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "weak_cache op_frames clone refused"))?;
        let close_signal = Cancellation::try_new()
            .map_err(|e| (map_memory_status(e), "weak_cache close cancellation refused"))?;
        let close_for_actor = close_signal
            .try_clone()
            .map_err(|e| (map_memory_status(e), "weak_cache close cancellation clone refused"))?;
        let ready = Deferred::<RuntimeWeakCache, (MandrillStatus, &'static str)>::new();
        let lifecycle = Self::build_lifecycle(
            scoped.storage,
            scoped.owner,
            prepared_storage,
            ready.clone(),
            close_for_actor,
        )?;
        let sealed_mem = scoped.memory.seal();
        let (cache, join_handle) = spawn_scoped_actor(
            env,
            "weak_cache_scope",
            sealed_mem,
            scoped.run_frames,
            lifecycle,
            &ready,
        )?;
        Ok(Self {
            cache: Some(cache),
            op_frames: Some(op_frames),
            associations,
            keys: RegionalMap::new(),
            retained: RegionalMap::new(),
            close_signal,
            join_handle: Some(join_handle),
        })
    }

    fn build_lifecycle(
        storage: effect::EffectConstruction<MandrillRuntimeEnv, SharedValue<CacheError>>,
        owner: effect::PreparedScopeOwner<SharedValue<CacheError>>,
        prepared: PreparedWeakCacheStorage<Vec<u8>, Arc<[u8]>, CacheError>,
        ready: Deferred<RuntimeWeakCache, (MandrillStatus, &'static str)>,
        close_signal: Cancellation,
    ) -> BridgeResult<Effect<(), SharedValue<CacheError>, MandrillRuntimeEnv>> {
        effect_scope! {
            prepared;
            owner: owner,
            body: move |prepared_scope| {
                let scope = match effect_scope! {
                    from_prepared;
                    scope: prepared_scope,
                    storage: &storage,
                } {
                    Ok(s) => s,
                    Err(mem) => {
                        return effect_fail! { error: SharedValue::new(CacheError::Capacity(mem)) };
                    }
                };
                let eff = weak_cache! {
                    scope: scope,
                    memory: prepared,
                    on_capacity: CacheError::Capacity,
                };
                effect! {
                    bind;
                    program: eff,
                    body: move |wc| {
                        let ready = ready.clone();
                        let close_signal = close_signal.try_clone().ok();
                        effect_future! {
                            exit_with_context;
                            body: move |env: Arc<MandrillRuntimeEnv>, _ctx| {
                                let ready = ready.clone();
                                let wc = wc.clone();
                                let close_signal =
                                    close_signal.as_ref().and_then(|c| c.try_clone().ok());
                                async move {
                                    let _ = env.complete_deferred_now(&ready, Exit::Success(wc));
                                    if let Some(sig) = close_signal {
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
        .map_err(|e| (map_memory_status(e), "weak_cache prepared scope effect refused"))
    }

    fn close(mut self, env: &Arc<MandrillRuntimeEnv>) {
        self.retained.clear_and_release();
        self.keys.clear_and_release();
        drop(self.op_frames.take());
        drop(self.cache.take());
        close_actor_bounded(env, &self.close_signal, self.join_handle.take());
    }
}

// ===========================================================================
// 1C. Regional `PreparedDependencyCache` (`PreparedDependencyStorage` + `PreparedDependencyPool`)
// ===========================================================================

type DepErr = DependencyCacheError<CacheError>;
type RuntimeDepCache = PreparedDependencyCache<Vec<u8>, Vec<u8>, Arc<[u8]>, CacheError>;

struct LiveDepCache {
    cache: Option<RuntimeDepCache>,
    op_frames: Option<RunFrames>,
    max_deps: usize,
    close_signal: Cancellation,
    join_handle: Option<TrackedTask>,
}

impl LiveDepCache {
    fn extra_demand(
        cache_cap: PreparedCacheCapacity,
        dep_slots: usize,
        values_nz: NonZeroUsize,
        max_deps: NonZeroUsize,
    ) -> BridgeResult<(PartitionDemand, Layout)> {
        let map_mem = |e: MemoryError| {
            (map_memory_status(e), "PreparedDependencyCache memory refused")
        };
        let storage_raw = PreparedDependencyStorage::<Vec<u8>, Vec<u8>, Arc<[u8]>, CacheError>::storage_bytes(
            cache_cap, values_nz,
        )
        .map_err(map_mem)?;
        let pool_raw =
            PreparedDependencyPool::<Vec<u8>>::storage_bytes(dep_slots, max_deps.get())
                .map_err(map_mem)?;
        let storage_allocs = cache_storage_alloc_count(cache_cap)
            .and_then(|n| n.checked_add(1).ok_or(MemoryError::ArithmeticOverflow))
            .map_err(map_mem)?;
        let pool_allocs = 1usize
            .checked_add(dep_slots)
            .ok_or((MandrillStatus::InvalidConfig, "dep_pool allocs overflow"))?;
        let extra = demand_from_storage_bytes(storage_raw, storage_allocs, BASE_ALIGNMENT)
            .and_then(|d| {
                d.checked_add(demand_from_storage_bytes(pool_raw, pool_allocs, BASE_ALIGNMENT)?)
            })
            .map_err(map_mem)?;
        let work_layout = Cache::<
            Vec<u8>,
            effect::PreparedDependencyValue<Arc<[u8]>, Vec<u8>>,
            DepErr,
        >::work_frame_layout()
        .map_err(map_mem)?;
        Ok((extra, work_layout))
    }

    fn open(
        alloc: RegionAllocator<'static>,
        env: &Arc<MandrillRuntimeEnv>,
        max_entries: NonZeroUsize,
        max_active: NonZeroUsize,
        max_deps: NonZeroUsize,
    ) -> BridgeResult<Self> {
        let map_mem = |e: MemoryError| {
            (map_memory_status(e), "PreparedDependencyCache memory refused")
        };
        let cache_cap =
            build_cache_capacity(CacheCapacity::Bounded(max_entries), max_entries.get(), max_active)?;
        let dep_slots = max_entries
            .get()
            .checked_add(max_active.get())
            .and_then(|n| n.checked_add(8))
            .ok_or((MandrillStatus::InvalidConfig, "dep_cache slots overflow"))?;
        let values_nz = NonZeroUsize::new(dep_slots)
            .ok_or((MandrillStatus::InvalidConfig, "dep_cache values invalid"))?;
        let (extra, work_layout) = Self::extra_demand(cache_cap, dep_slots, values_nz, max_deps)?;
        let scoped = prepare_scoped_cache_runtime(
            alloc,
            REGION_EFFECT_DEP_CACHE,
            extra,
            work_layout,
            |e| SharedValue::new(DependencyCacheError::Memory(e)),
        )?;
        let dep_storage = PreparedDependencyStorage::prepare(
            &scoped.memory,
            REGION_EFFECT_DEP_CACHE,
            cache_cap,
            values_nz,
        )
        .map_err(map_mem)?;
        let dep_pool = Arc::new(
            PreparedDependencyPool::<Vec<u8>>::prepare(
                &scoped.memory,
                REGION_EFFECT_DEP_CACHE,
                dep_slots,
                max_deps.get(),
            )
            .map_err(map_mem)?
            .with_logical_width_errors(),
        );
        let op_frames = scoped
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "dep_cache op_frames clone refused"))?;
        let close_signal = Cancellation::try_new()
            .map_err(|e| (map_memory_status(e), "dep_cache close cancellation refused"))?;
        let close_for_actor = close_signal
            .try_clone()
            .map_err(|e| (map_memory_status(e), "dep_cache close cancellation clone refused"))?;
        let ready = Deferred::<RuntimeDepCache, (MandrillStatus, &'static str)>::new();
        let lifecycle = Self::build_lifecycle(
            scoped.storage,
            scoped.owner,
            DepCacheBuildConfig {
                max_entries,
                max_active,
                dep_storage,
                dep_pool,
                ready: ready.clone(),
                close_signal: close_for_actor,
            },
        )?;
        let sealed_mem = scoped.memory.seal();
        let (cache, join_handle) = spawn_scoped_actor(
            env,
            "dep_cache_scope",
            sealed_mem,
            scoped.run_frames,
            lifecycle,
            &ready,
        )?;
        Ok(Self {
            cache: Some(cache),
            op_frames: Some(op_frames),
            max_deps: max_deps.get(),
            close_signal,
            join_handle: Some(join_handle),
        })
    }

    fn make_policy(
        max_entries: NonZeroUsize,
        max_active: NonZeroUsize,
    ) -> PreparedDependencyPolicy<Vec<u8>, Vec<u8>, Arc<[u8]>, CacheError> {
        PreparedDependencyPolicy {
            config: CacheConfig {
                equal: Arc::new(|a: &Vec<u8>, b: &Vec<u8>| a == b),
                ttl: None,
                capacity: CacheCapacity::Bounded(max_entries),
                cache_failure: Arc::new(|_| false),
            },
            options: CacheOptions {
                ttl: CacheTtl::Fixed(None),
                admission: CacheAdmission::Bounded {
                    maximum: max_active,
                    capacity_error: Arc::new(move || DependencyCacheError::ActiveCapacity {
                        maximum: max_active.get(),
                    }),
                },
            },
            dependency_equal: Arc::new(|a: &Vec<u8>, b: &Vec<u8>| a == b),
        }
    }

    fn build_lifecycle(
        storage: effect::EffectConstruction<MandrillRuntimeEnv, SharedValue<DepErr>>,
        owner: effect::PreparedScopeOwner<SharedValue<DepErr>>,
        build: DepCacheBuildConfig,
    ) -> BridgeResult<Effect<(), SharedValue<DepErr>, MandrillRuntimeEnv>> {
        let DepCacheBuildConfig {
            max_entries,
            max_active,
            dep_storage,
            dep_pool,
            ready,
            close_signal,
        } = build;
        let policy = Self::make_policy(max_entries, max_active);
        effect_scope! {
            prepared;
            owner: owner,
            body: move |prepared_scope| {
                let scope = match effect_scope! {
                    from_prepared;
                    scope: prepared_scope,
                    storage: &storage,
                } {
                    Ok(s) => s,
                    Err(mem) => {
                        return effect_fail! {
                            error: SharedValue::new(DependencyCacheError::Memory(mem))
                        };
                    }
                };
                let eff = dependency_cache! {
                    scope: scope,
                    policy: policy,
                    memory: dep_storage,
                    dependency_pool: dep_pool,
                    load: |_key, _writer| effect_fail! { error: CacheError::Miss },
                };
                effect! {
                    bind;
                    program: eff,
                    body: move |dc| {
                        let ready = ready.clone();
                        let close_signal = close_signal.try_clone().ok();
                        effect_future! {
                            exit_with_context;
                            body: move |env: Arc<MandrillRuntimeEnv>, _ctx| {
                                let ready = ready.clone();
                                let cloned = dc.try_clone();
                                let close_signal =
                                    close_signal.as_ref().and_then(|c| c.try_clone().ok());
                                async move {
                                    match cloned {
                                        Ok(c) => {
                                            let _ = env.complete_deferred_now(&ready, Exit::Success(c));
                                        }
                                        Err(mem) => {
                                            let _ = env.complete_deferred_now(
                                                &ready,
                                                Exit::Fail((
                                                    map_memory_status(mem),
                                                    "PreparedDependencyCache clone failed",
                                                )),
                                            );
                                        }
                                    }
                                    if let Some(sig) = close_signal {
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
        .map_err(|e| (map_memory_status(e), "dep_cache prepared scope effect refused"))
    }

    fn clone_handle(&self) -> Result<(RuntimeDepCache, RunFrames), MandrillStatus> {
        let cache = self
            .cache
            .as_ref()
            .ok_or(MandrillStatus::Closed)?
            .try_clone()
            .map_err(map_memory_status)?;
        let frames = self
            .op_frames
            .as_ref()
            .ok_or(MandrillStatus::Closed)?
            .try_clone()
            .map_err(map_memory_status)?;
        Ok((cache, frames))
    }

    fn close(mut self, env: &Arc<MandrillRuntimeEnv>) {
        drop(self.op_frames.take());
        drop(self.cache.take());
        close_actor_bounded(env, &self.close_signal, self.join_handle.take());
    }
}

struct DepCacheBuildConfig {
    max_entries: NonZeroUsize,
    max_active: NonZeroUsize,
    dep_storage: PreparedDependencyStorage<Vec<u8>, Vec<u8>, Arc<[u8]>, CacheError>,
    dep_pool: Arc<PreparedDependencyPool<Vec<u8>>>,
    ready: Deferred<RuntimeDepCache, (MandrillStatus, &'static str)>,
    close_signal: Cancellation,
}

fn map_dep_err(err: &SharedValue<DepErr>) -> (MandrillStatus, &'static str) {
    match err.with(|e| match e {
        DependencyCacheError::Load(ce) => map_cache_err(*ce),
        DependencyCacheError::DependencyCapacity { .. }
        | DependencyCacheError::ActiveCapacity { .. } => {
            (MandrillStatus::NoSlot, "dependency cache capacity exceeded")
        }
        DependencyCacheError::Memory(m) => {
            (map_memory_status(*m), "dependency cache memory refused")
        }
    }) {
        Ok(mapped) => mapped,
        Err(d) => (map_defect_status(&d), "dependency cache error defect"),
    }
}

// ===========================================================================
// Regional `PreparedJsonWriterPool` + Ordinary `JsonWriter` Handle Slots
// ===========================================================================

enum JsonWriterSlot {
    OpenOrdinary(Box<JsonWriter>),
    OpenPrepared {
        writer: Box<JsonWriter>,
        pool: Box<PreparedJsonWriterPool>,
        sealed_memory: Memory<'static>,
    },
    Finished(Vec<u8>),
}

impl JsonWriterSlot {
    fn close_and_drop(self) {
        match self {
            Self::OpenOrdinary(w) => drop(w),
            Self::OpenPrepared {
                writer,
                pool,
                sealed_memory,
            } => {
                drop(writer);
                drop(pool);
                sealed_memory.close();
                drop(sealed_memory);
            }
            Self::Finished(b) => drop(b),
        }
    }
}

// ===========================================================================
// `EffectOpsState` Owned by `MandrillRuntimeInner`
// ===========================================================================

/// Core `crates/effect` runtime services state owned by `MandrillRuntimeInner`.
pub struct EffectOpsState {
    pub(crate) alloc: RegionAllocator<'static>,
    cache: MetadataLock<Option<LiveCache>>,
    weak_caches: RegionalHandleTable<LiveWeakCache>,
    dep_caches: RegionalHandleTable<LiveDepCache>,
    writers: RegionalHandleTable<JsonWriterSlot>,
    pub config_stores: ConfigStoreTable,
    pub metric_recorders: MetricRecorderTable,
    next_id: AtomicU64,
    handle_capacity: usize,
}

impl EffectOpsState {
    pub fn new(
        env: Arc<MandrillRuntimeEnv>,
        alloc: RegionAllocator<'static>,
        handle_capacity: usize,
    ) -> BridgeResult<Self> {
        let cfg_alloc = crate::memory::clone_region_alloc(
            &alloc,
            "config store table allocator clone refused",
        )?;
        let met_alloc = crate::memory::clone_region_alloc(
            &alloc,
            "metric recorder table allocator clone refused",
        )?;
        Ok(Self {
            config_stores: ConfigStoreTable::new(env, cfg_alloc, handle_capacity),
            metric_recorders: MetricRecorderTable::new(met_alloc, handle_capacity),
            alloc,
            cache: MetadataLock::new(None),
            weak_caches: RegionalHandleTable::new(),
            dep_caches: RegionalHandleTable::new(),
            writers: RegionalHandleTable::new(),
            next_id: AtomicU64::new(1),
            handle_capacity,
        })
    }

    fn alloc_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    const fn record_handle_cap(&self, _rt: &MandrillRuntimeInner) -> usize {
        self.handle_capacity
    }

    const fn writer_handle_cap(&self) -> usize {
        self.handle_capacity
    }

    /// Deterministically close every active regional cache, config store, metric recorder,
    /// and open JSON writer before runtime memory seal (0 leaked bytes).
    pub fn shutdown(&self, env: &Arc<MandrillRuntimeEnv>) {
        if let Some(live) = self.cache.with(Option::take) {
            live.close(env);
        }
        self.weak_caches.drain_each(|_, wc| wc.close(env));
        self.dep_caches.drain_each(|_, dc| dc.close(env));
        self.writers.drain_each(|_, w| w.close_and_drop());
        self.config_stores.shutdown();
        self.metric_recorders.shutdown();
    }

    /// Evaluate the next UTC occurrence after `after_epoch_ms` using `effect::Cron`.
    pub fn cron_next_utc(expr: &str, after_epoch_ms: i64) -> BridgeResult<i64> {
        data::cron_next_utc(expr, after_epoch_ms)
    }

    // -----------------------------------------------------------------------
    // Regional `effect::Cache` Operations
    // -----------------------------------------------------------------------

    /// Configure (or reconfigure) the live regional `effect::Cache` with explicit bounds.
    pub fn cache_configure(
        &self,
        rt: &MandrillRuntimeInner,
        max_entries: usize,
        max_total_bytes: usize,
    ) -> BridgeResult<()> {
        self.cache_configure_ex(rt, max_entries, max_total_bytes, 0, DEFAULT_CACHE_MAX_ACTIVE)
    }

    /// Configure the live regional `effect::Cache` with explicit TTL and active-loader bounds.
    pub fn cache_configure_ex(
        &self,
        rt: &MandrillRuntimeInner,
        max_entries: usize,
        max_total_bytes: usize,
        default_ttl_ms: u64,
        max_active: usize,
    ) -> BridgeResult<()> {
        let cap = NonZeroUsize::new(max_entries)
            .ok_or((MandrillStatus::InvalidConfig, "cache max_entries must be > 0"))?;
        if max_total_bytes == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "cache max_total_bytes must be > 0",
            ));
        }
        let active = NonZeroUsize::new(max_active)
            .ok_or((MandrillStatus::InvalidConfig, "cache max_active must be > 0"))?;
        let alloc = crate::memory::clone_region_alloc(
            &self.alloc,
            "cache allocator clone refused",
        )?;
        let next = LiveCache::open(
            alloc,
            &rt.env,
            cap,
            max_total_bytes,
            default_ttl_ms,
            active,
        )?;
        let prev = self.cache.with(|slot| slot.replace(next));
        if let Some(old) = prev {
            old.close(&rt.env);
        }
        Ok(())
    }

    fn ensure_cache(&self, rt: &MandrillRuntimeInner) -> BridgeResult<()> {
        if self.cache.with(|slot| slot.is_some()) {
            return Ok(());
        }
        let entries = usize::try_from(rt.config.event_ring_capacity)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((
                MandrillStatus::InvalidConfig,
                "cache default max_entries must be > 0",
            ))?
            .get();
        let max_bytes = usize::try_from(rt.config.event_ring_bytes)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((
                MandrillStatus::InvalidConfig,
                "cache default max_total_bytes must be > 0",
            ))?
            .get();
        self.cache_configure(rt, entries, max_bytes)
    }

    /// Insert or replace a cached byte slice with exact ACL2 Domain 17 LRU/byte/TTL accounting.
    pub fn cache_put(
        &self,
        rt: &MandrillRuntimeInner,
        key: &[u8],
        val: &[u8],
        ttl_ms: u64,
    ) -> BridgeResult<()> {
        self.ensure_cache(rt)?;
        let key_arc: Arc<[u8]> = Arc::from(key);
        let entry_bytes = key
            .len()
            .checked_add(val.len())
            .ok_or((MandrillStatus::MemoryUnderbudget, "cache entry byte length overflow"))?;
        let now = rt.env.prepared_clock.now();
        let (cache_handle, frames, evicted, expires_at) = self.cache.with(|slot| -> BridgeResult<_> {
            let live = slot
                .as_ref()
                .ok_or((MandrillStatus::Closed, "cache unavailable"))?;
            let exp = live.effective_expiry(now, ttl_ms);
            let evicted = live.ledger.with(|l| {
                let ledger = l
                    .as_mut()
                    .ok_or((MandrillStatus::Closed, "cache ledger unavailable"))?;
                ledger.put_step(&key_arc, entry_bytes, now, exp)
            })?;
            let (c, f) = live
                .clone_handle()
                .map_err(|st| (st, "cache clone refused"))?;
            Ok((c, f, evicted, exp))
        })?;
        if !evicted.is_empty() {
            let evicted_count = evicted.len();
            rt.env.otel_emit_borrowed(
                LogLevel::Debug,
                "effect::cache",
                "cache.evicted",
                &[(
                    "evicted_count",
                    SinkFieldValue::I64(usize_to_i64_sat(evicted_count)),
                )],
            );
        }
        invalidate_keys_in_cache(&rt.env, &cache_handle, &frames, &evicted);
        let entry = CachedEntry {
            bytes: Arc::from(val),
            expires_at,
        };
        let eff = cache_handle.set::<MandrillRuntimeEnv>(key_arc, entry);
        match rt.env.block_on_with_frames(&eff, frames) {
            Exit::Success(()) => Ok(()),
            Exit::Fail(e) => Err(map_cache_shared_err(&e)),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "cache set interrupted")),
            Exit::Die(d) => Err((map_defect_status(&d), "cache set defect")),
            Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "cache set finalization failed"))
            }
        }
    }

    /// Lookup a cached byte slice through `effect::Cache::get_observed`, enforcing TTL and LRU touch.
    pub fn cache_get_observed(
        &self,
        rt: &MandrillRuntimeInner,
        key: &[u8],
    ) -> BridgeResult<(Arc<[u8]>, CacheObservation)> {
        let Some(handle) = self.cache.with(|slot| slot.as_ref().map(LiveCache::clone_handle))
        else {
            return Err((MandrillStatus::NotFound, "cache miss"));
        };
        let (cache_handle, frames) = handle.map_err(|st| (st, "cache clone refused"))?;
        let key_arc: Arc<[u8]> = Arc::from(key);
        let eff = cache_handle.get_observed::<MandrillRuntimeEnv>(Arc::clone(&key_arc));
        let lookup = match rt.env.block_on_with_frames(&eff, frames) {
            Exit::Success(l) => l,
            Exit::Fail(e) => return Err(map_cache_shared_err(&e)),
            Exit::Interrupted => return Err((MandrillStatus::Cancelled, "cache get interrupted")),
            Exit::Die(d) => return Err((map_defect_status(&d), "cache get defect")),
            Exit::FinalizationFailed(_) => {
                return Err((MandrillStatus::InternalDefect, "cache get finalization failed"));
            }
        };
        let (bytes, expires_at) = lookup
            .value
            .with(|e| (Arc::clone(&e.bytes), e.expires_at))
            .map_err(|d| (map_defect_status(&d), "cache value read defect"))?;
        let now = rt.env.prepared_clock.now();
        if let Some(exp) = expires_at
            && now >= exp
        {
            let _ = self.cache_invalidate(rt, key);
            return Err((MandrillStatus::NotFound, "cache entry expired"));
        }
        let touch = self.cache.with(|slot| {
            slot.as_ref().map_or(TouchOutcome::Missing, |live| {
                live.ledger.with(|l| {
                    l.as_mut()
                        .map_or(TouchOutcome::Missing, |led| led.touch_on_get(key, now))
                })
            })
        });
        if touch == TouchOutcome::Expired {
            let _ = self.cache_invalidate(rt, key);
            return Err((MandrillStatus::NotFound, "cache entry expired"));
        }
        Ok((bytes, lookup.observation))
    }

    /// Lookup a cached byte slice through `effect::Cache::get_observed`, enforcing per-entry TTL.
    pub fn cache_get(&self, rt: &MandrillRuntimeInner, key: &[u8]) -> BridgeResult<Arc<[u8]>> {
        self.cache_get_observed(rt, key).map(|(bytes, _)| bytes)
    }

    /// Non-loading inspection via `effect::Cache::try_get` (never starts or joins a producer).
    pub fn cache_try_get(
        &self,
        rt: &MandrillRuntimeInner,
        key: &[u8],
    ) -> BridgeResult<Option<Arc<[u8]>>> {
        let Some(handle) = self.cache.with(|slot| slot.as_ref().map(LiveCache::clone_handle))
        else {
            return Ok(None);
        };
        let (cache_handle, frames) = handle.map_err(|st| (st, "cache clone refused"))?;
        let eff = cache_handle.try_get::<MandrillRuntimeEnv>(Arc::from(key));
        let found = match rt.env.block_on_with_frames(&eff, frames) {
            Exit::Success(opt) => opt,
            Exit::Fail(e) => return Err(map_cache_shared_err(&e)),
            Exit::Interrupted => return Err((MandrillStatus::Cancelled, "cache try_get interrupted")),
            Exit::Die(d) => return Err((map_defect_status(&d), "cache try_get defect")),
            Exit::FinalizationFailed(_) => {
                return Err((MandrillStatus::InternalDefect, "cache try_get finalization failed"));
            }
        };
        let Some(shared) = found else {
            return Ok(None);
        };
        let (bytes, expires_at) = shared
            .with(|e| (Arc::clone(&e.bytes), e.expires_at))
            .map_err(|d| (map_defect_status(&d), "cache value read defect"))?;
        let now = rt.env.prepared_clock.now();
        if let Some(exp) = expires_at
            && now >= exp
        {
            let _ = self.cache_invalidate(rt, key);
            return Ok(None);
        }
        let touch = self.cache.with(|slot| {
            slot.as_ref().map_or(TouchOutcome::Missing, |live| {
                live.ledger.with(|l| {
                    l.as_mut()
                        .map_or(TouchOutcome::Missing, |led| led.touch_on_get(key, now))
                })
            })
        });
        if touch == TouchOutcome::Expired {
            let _ = self.cache_invalidate(rt, key);
            return Ok(None);
        }
        Ok(Some(bytes))
    }

    /// Purge expired entries and report exact `(entry_count, total_bytes)`.
    #[must_use]
    pub fn cache_stats(&self, rt: &MandrillRuntimeInner) -> (usize, usize) {
        let now = rt.env.prepared_clock.now();
        let Some((count, total_bytes, expired, handle)) = self.cache.with(|slot| {
            slot.as_ref().map(|live| {
                let (c, b, exp) = live.ledger.with(|l| {
                    l.as_mut()
                        .map_or((0, 0, Vec::new()), |led| led.stats(now))
                });
                (c, b, exp, live.clone_handle())
            })
        }) else {
            return (0, 0);
        };
        if !expired.is_empty()
            && let Ok((c, f)) = handle
        {
            invalidate_keys_in_cache(&rt.env, &c, &f, &expired);
        }
        (count, total_bytes)
    }

    /// Begin a single-flight coalesced lookup/compute backed by `effect::Cache` + `Deferred`.
    pub fn cache_get_or_compute_begin(
        &self,
        rt: &MandrillRuntimeInner,
        key: &[u8],
    ) -> BridgeResult<ComputeBeginOutcome> {
        self.ensure_cache(rt)?;
        if let Some(bytes) = self.cache_try_get(rt, key)? {
            return Ok(ComputeBeginOutcome::Hit {
                bytes,
                observation: CacheObservation::Retained,
            });
        }
        let key_arc: Arc<[u8]> = Arc::from(key);
        let action = self.cache.with(|slot| -> BridgeResult<_> {
            let live = slot
                .as_ref()
                .ok_or((MandrillStatus::Closed, "cache unavailable"))?;
            self.try_start_compute_flight(rt, live, &key_arc)
        })?;
        if let Some((token, started)) = action {
            let _ = await_deferred_bounded(
                &rt.env,
                &started,
                Duration::from_secs(2),
                "timed out waiting for cache compute flight start",
            );
            return Ok(ComputeBeginOutcome::Leader { token });
        }
        let (bytes, observation) = self.cache_get_observed(rt, key)?;
        Ok(ComputeBeginOutcome::Hit { bytes, observation })
    }

    fn try_start_compute_flight(
        &self,
        rt: &MandrillRuntimeInner,
        live: &LiveCache,
        key_arc: &Arc<[u8]>,
    ) -> BridgeResult<Option<(u64, Deferred<(), ()>)>> {
        if live.inflight.contains_key(key_arc) {
            return Ok(None);
        }
        let (cache_handle, frames) = live
            .clone_handle()
            .map_err(|st| (st, "cache clone refused"))?;
        if live.inflight.len() >= live.max_active {
            return Err((MandrillStatus::NoSlot, "cache active admission limit reached"));
        }
        let token = live.next_flight_token.fetch_add(1, Ordering::Relaxed);
        let started = Deferred::<(), ()>::new();
        let result_def = Deferred::<CachedEntry, CacheError>::new();
        if let Err((st, msg, _)) = live.inflight.try_insert_in(
            &self.alloc,
            live.max_active,
            Arc::clone(key_arc),
            InFlightCompute {
                token,
                key: Arc::clone(key_arc),
                started: started.clone(),
                result: result_def,
                leader_task: None,
            },
            "cache inflight compute map refused",
        ) {
            return Err((st, msg));
        }
        let env_bg = Arc::clone(&rt.env);
        let key_bg = Arc::clone(key_arc);
        let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
        let inflight = crate::event_ring::InFlightGuard::begin_actor(
            Arc::clone(&rt.env),
            crate::event_ring::InFlightMeta {
                op_id: rt.env.next_actor_op_id(),
                subsystem: "cache",
                label: "singleflight_compute",
                resource_id: token,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id,
            },
        );
        let inflight_slot = MetadataLock::new(Some(inflight));
        let leader_eff = effect_resource! {
            ensuring;
            program: cache_handle.get_observed::<MandrillRuntimeEnv>(key_bg),
            release: move |_primary: effect::PrimaryOutcomeRef<'_, SharedValue<CacheError>>| {
                let guard = inflight_slot.with(Option::take);
                effect_sync! {
                    once;
                    body: move || {
                        drop(guard);
                    },
                }
            },
        };
        let leader_task = rt.env.spawn_tracked_handle(async move {
            let _ = effect! {
                run_with_frames;
                program: leader_eff,
                environment: env_bg,
                frames: frames,
            }
            .await;
        });
        let _ = live.inflight.get_mut_with(key_arc, |entry| {
            entry.leader_task = Some(leader_task);
        });
        Ok(Some((token, started)))
    }

    /// Complete or abort a single-flight leader token, waking all coalesced waiters atomically.
    pub fn cache_get_or_compute_complete(
        &self,
        rt: &MandrillRuntimeInner,
        token: u64,
        val: &[u8],
        ttl_ms: u64,
        failed: bool,
    ) -> BridgeResult<()> {
        let now = rt.env.prepared_clock.now();
        let found = self.cache.with(|slot| -> BridgeResult<_> {
            let live = slot
                .as_ref()
                .ok_or((MandrillStatus::Closed, "cache unavailable"))?;
            let key_opt = live.inflight.with_entries(|entries| {
                entries
                    .iter()
                    .find_map(|(k, v)| (v.token == token).then(|| Arc::clone(k)))
            });
            let flight = key_opt.and_then(|k| live.inflight.remove(&k));
            let Some(flight) = flight else {
                return Err((MandrillStatus::NotFound, "cache compute flight token not found"));
            };
            if failed {
                return Ok((flight, None, Vec::new(), None));
            }
            let entry_bytes = flight.key.len().checked_add(val.len()).ok_or((
                MandrillStatus::MemoryUnderbudget,
                "cache entry byte length overflow",
            ))?;
            let exp = live.effective_expiry(now, ttl_ms);
            let put_res = live.ledger.with(|l| {
                let ledger = l
                    .as_mut()
                    .ok_or((MandrillStatus::Closed, "cache ledger unavailable"))?;
                ledger.put_step(&flight.key, entry_bytes, now, exp)
            });
            match put_res {
                Ok(evicted) => {
                    let handle = live
                        .clone_handle()
                        .map_err(|st| (st, "cache clone refused"))?;
                    Ok((flight, Some(handle), evicted, Some(exp)))
                }
                Err(err) => {
                    let _ = rt
                        .env
                        .complete_deferred_now(&flight.result, Exit::Fail(CacheError::Aborted));
                    Err(err)
                }
            }
        })?;
        let (mut flight, handle_opt, evicted, exp_opt) = found;
        if let Some((c, f)) = handle_opt {
            if !evicted.is_empty() {
                let evicted_count = evicted.len();
                rt.env.otel_emit_borrowed(
                    LogLevel::Debug,
                    "effect::cache",
                    "cache.evicted",
                    &[(
                        "evicted_count",
                        SinkFieldValue::I64(usize_to_i64_sat(evicted_count)),
                    )],
                );
            }
            invalidate_keys_in_cache(&rt.env, &c, &f, &evicted);
            let entry = CachedEntry {
                bytes: Arc::from(val),
                expires_at: exp_opt.flatten(),
            };
            let _ = rt
                .env
                .complete_deferred_now(&flight.result, Exit::Success(entry));
        } else {
            let _ = rt
                .env
                .complete_deferred_now(&flight.result, Exit::Fail(CacheError::Aborted));
        }
        if let Some(task) = flight.leader_task.take() {
            rt.env.join_task_sync(&task, Duration::from_secs(2));
        }
        Ok(())
    }

    /// Invalidate one key through `effect::Cache::invalidate` + exact ACL2 byte subtraction.
    pub fn cache_invalidate(&self, rt: &MandrillRuntimeInner, key: &[u8]) -> BridgeResult<()> {
        let key_arc: Arc<[u8]> = Arc::from(key);
        let Some((was_present, flight_opt, cache_clone)) = self.cache.with(|slot| {
            slot.as_ref().map(|live| {
                let removed = live
                    .ledger
                    .with(|l| l.as_mut().is_some_and(|led| led.remove_key(key)));
                let flight = live.inflight.remove(&key_arc);
                (removed, flight, live.clone_handle())
            })
        }) else {
            return Err((MandrillStatus::NotFound, "cache key not found"));
        };
        if let Some(mut f) = flight_opt {
            let _ = rt
                .env
                .complete_deferred_now(&f.result, Exit::Fail(CacheError::Aborted));
            if let Some(task) = f.leader_task.take() {
                rt.env.join_task_sync(&task, Duration::from_secs(2));
            }
        }
        let (cache_handle, frames) = cache_clone.map_err(|st| (st, "cache clone refused"))?;
        let eff = cache_handle.invalidate::<MandrillRuntimeEnv>(key_arc);
        match rt.env.block_on_with_frames(&eff, frames) {
            Exit::Success(()) if was_present => Ok(()),
            Exit::Success(()) => Err((MandrillStatus::NotFound, "cache key not found")),
            Exit::Fail(_) | Exit::Die(_) | Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "cache invalidate failed"))
            }
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "cache invalidate interrupted")),
        }
    }

    /// Clear all cached entries through `effect::Cache::clear` + reset ledger to 0 bytes.
    pub fn cache_clear(&self, rt: &MandrillRuntimeInner) -> BridgeResult<()> {
        let Some(cache_clone) = self.cache.with(|slot| {
            slot.as_ref().map(|live| {
                live.abort_all_inflight(&rt.env);
                live.ledger.with(|l| {
                    if let Some(led) = l.as_mut() {
                        led.clear();
                    }
                });
                live.clone_handle()
            })
        }) else {
            return Ok(());
        };
        let (cache_handle, frames) = cache_clone.map_err(|st| (st, "cache clone refused"))?;
        let eff = cache_handle.clear::<MandrillRuntimeEnv>();
        match rt.env.block_on_with_frames(&eff, frames) {
            Exit::Success(()) => Ok(()),
            Exit::Fail(_) | Exit::Die(_) | Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "cache clear failed"))
            }
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "cache clear interrupted")),
        }
    }

    // -----------------------------------------------------------------------
    // Regional `WeakCache` Operations
    // -----------------------------------------------------------------------

    pub fn weak_cache_create(
        &self,
        rt: &MandrillRuntimeInner,
        associations: usize,
        active: usize,
    ) -> BridgeResult<u64> {
        let active_nz = NonZeroUsize::new(active)
            .ok_or((MandrillStatus::InvalidConfig, "weak_cache active must be > 0"))?;
        let alloc = crate::memory::clone_region_alloc(
            &self.alloc,
            "weak_cache allocator clone refused",
        )?;
        let live = LiveWeakCache::open(alloc, &rt.env, associations, active_nz)?;
        let cap = self.record_handle_cap(rt);
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.weak_caches.try_insert_in(
            &self.alloc,
            cap,
            id,
            live,
            "weak_cache handle table refused",
        ) {
            rejected.close(&rt.env);
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn weak_cache_put_or_get(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        partition: &str,
        key: &[u8],
        val: &[u8],
    ) -> BridgeResult<Arc<[u8]>> {
        let (wc, frames, key_arc) = self
            .weak_caches
            .get_with(&id, |live| -> BridgeResult<_> {
                let wc = live
                    .cache
                    .as_ref()
                    .ok_or((MandrillStatus::Closed, "weak_cache closed"))?
                    .clone();
                let frames = live
                    .op_frames
                    .as_ref()
                    .ok_or((MandrillStatus::Closed, "weak_cache closed"))?
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "weak_cache frames clone refused"))?;
                let key_vec = key.to_vec();
                let key_arc = if let Some(existing) = live.keys.get_with(&key_vec, Arc::clone) {
                    existing
                } else {
                    let created = Arc::new(key_vec.clone());
                    let _ = live.keys.insert_in(
                        &self.alloc,
                        live.associations,
                        key_vec,
                        Arc::clone(&created),
                        "weak_cache key table refused",
                    )?;
                    created
                };
                Ok((wc, frames, key_arc))
            })
            .ok_or((MandrillStatus::NotFound, "weak_cache handle not found"))??;
        let part = if partition.is_empty() {
            CachePartition::Default
        } else {
            CachePartition::Named(Arc::from(partition))
        };
        let payload: Arc<[u8]> = Arc::from(val);
        let eff = weak_cache! {
            cache: wc,
            partition: part,
            key: &key_arc,
            load: move || {
                let p = Arc::clone(&payload);
                effect_sync! { once; body: move || p, }
            },
        };
        let weak_val = match rt.env.block_on_with_frames(&eff, frames) {
            Exit::Success(v) => v,
            Exit::Fail(e) => return Err(map_cache_shared_err(&e)),
            Exit::Interrupted => return Err((MandrillStatus::Cancelled, "weak_cache interrupted")),
            Exit::Die(d) => return Err((map_defect_status(&d), "weak_cache defect")),
            Exit::FinalizationFailed(_) => {
                return Err((
                    MandrillStatus::InternalDefect,
                    "weak_cache finalization failed",
                ));
            }
        };
        let bytes = weak_val
            .with(Arc::clone)
            .map_err(|d| (map_defect_status(&d), "weak_cache value read defect"))?;
        let part_key = (!partition.is_empty()).then(|| partition.to_owned());
        if let Some(res) = self.weak_caches.get_with(&id, |live| {
            live.retained.insert_in(
                &self.alloc,
                live.associations,
                (part_key, key.to_vec()),
                weak_val,
                "weak_cache retained table refused",
            )
        }) {
            let _ = res?;
        }
        Ok(bytes)
    }

    pub fn weak_cache_invalidate(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        key: &[u8],
    ) -> BridgeResult<()> {
        let key_vec = key.to_vec();
        let (wc, frames, key_arc) = self
            .weak_caches
            .get_with(&id, |live| -> BridgeResult<_> {
                let wc = live
                    .cache
                    .as_ref()
                    .ok_or((MandrillStatus::Closed, "weak_cache closed"))?
                    .clone();
                let frames = live
                    .op_frames
                    .as_ref()
                    .ok_or((MandrillStatus::Closed, "weak_cache closed"))?
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "weak_cache frames clone refused"))?;
                let key_arc = live
                    .keys
                    .remove(&key_vec)
                    .ok_or((MandrillStatus::NotFound, "weak_cache key not found"))?;
                loop {
                    let matching = live.retained.with_entries(|entries| {
                        entries
                            .iter()
                            .find(|((_, k), _)| k.as_slice() == key)
                            .map(|(rk, _)| rk.clone())
                    });
                    let Some(rk) = matching else {
                        break;
                    };
                    let _ = live.retained.remove(&rk);
                }
                Ok((wc, frames, key_arc))
            })
            .ok_or((MandrillStatus::NotFound, "weak_cache handle not found"))??;
        let eff = wc.invalidate::<MandrillRuntimeEnv>(&key_arc);
        match rt.env.block_on_with_frames(&eff, frames) {
            Exit::Success(()) => Ok(()),
            Exit::Fail(e) => Err(map_cache_shared_err(&e)),
            Exit::Interrupted => {
                Err((MandrillStatus::Cancelled, "weak_cache invalidate interrupted"))
            }
            Exit::Die(d) => Err((map_defect_status(&d), "weak_cache invalidate defect")),
            Exit::FinalizationFailed(_) => Err((
                MandrillStatus::InternalDefect,
                "weak_cache invalidate finalization failed",
            )),
        }
    }

    pub fn weak_cache_destroy(&self, rt: &MandrillRuntimeInner, id: u64) -> BridgeResult<()> {
        self.weak_caches.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "weak_cache handle not found")),
            |live| {
                live.close(&rt.env);
                Ok(())
            },
        )
    }

    // -----------------------------------------------------------------------
    // Regional `PreparedDependencyCache` Operations
    // -----------------------------------------------------------------------

    fn clone_dep_cache(&self, id: u64) -> BridgeResult<(RuntimeDepCache, RunFrames, usize)> {
        self.dep_caches
            .get_with(&id, |live| {
                live.clone_handle()
                    .map(|(c, f)| (c, f, live.max_deps))
                    .map_err(|st| (st, "dep_cache clone refused"))
            })
            .ok_or((MandrillStatus::NotFound, "dep_cache handle not found"))?
    }

    pub fn dep_cache_create(
        &self,
        rt: &MandrillRuntimeInner,
        max_entries: usize,
        max_active: usize,
        max_deps: usize,
    ) -> BridgeResult<u64> {
        let entries_nz = NonZeroUsize::new(max_entries)
            .ok_or((MandrillStatus::InvalidConfig, "dep_cache max_entries must be > 0"))?;
        let active_nz = NonZeroUsize::new(max_active)
            .ok_or((MandrillStatus::InvalidConfig, "dep_cache max_active must be > 0"))?;
        let deps_nz = NonZeroUsize::new(max_deps)
            .ok_or((MandrillStatus::InvalidConfig, "dep_cache max_deps must be > 0"))?;
        let alloc = crate::memory::clone_region_alloc(
            &self.alloc,
            "dep_cache allocator clone refused",
        )?;
        let live = LiveDepCache::open(alloc, &rt.env, entries_nz, active_nz, deps_nz)?;
        let cap = self.record_handle_cap(rt);
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.dep_caches.try_insert_in(
            &self.alloc,
            cap,
            id,
            live,
            "dep_cache handle table refused",
        ) {
            rejected.close(&rt.env);
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn dep_cache_set(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        key: &[u8],
        val: &[u8],
        deps: &[Vec<u8>],
    ) -> BridgeResult<()> {
        let (dc, frames, max_deps) = self.clone_dep_cache(id)?;
        if deps.len() > max_deps {
            return Err((MandrillStatus::NoSlot, "dependency count exceeds max_deps"));
        }
        let mut writer = dc
            .try_writer()
            .map_err(|e| (map_memory_status(e), "dep_cache writer slot refused"))?;
        for dep in deps {
            writer
                .push(dep.clone())
                .map_err(|e| (map_memory_status(e), "dep_cache writer push refused"))?;
        }
        let eff = dc.set::<MandrillRuntimeEnv>(key.to_vec(), Arc::from(val), writer);
        match rt.env.block_on_with_frames(&eff, frames) {
            Exit::Success(()) => Ok(()),
            Exit::Fail(e) => Err(map_dep_err(&e)),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "dep_cache set interrupted")),
            Exit::Die(d) => Err((map_defect_status(&d), "dep_cache set defect")),
            Exit::FinalizationFailed(_) => Err((
                MandrillStatus::InternalDefect,
                "dep_cache set finalization failed",
            )),
        }
    }

    pub fn dep_cache_get(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        key: &[u8],
    ) -> BridgeResult<Arc<[u8]>> {
        let (dc, frames, _) = self.clone_dep_cache(id)?;
        let eff = dc.try_get::<MandrillRuntimeEnv>(key.to_vec());
        let found = match rt.env.block_on_with_frames(&eff, frames) {
            Exit::Success(opt) => opt,
            Exit::Fail(e) => return Err(map_dep_err(&e)),
            Exit::Interrupted => return Err((MandrillStatus::Cancelled, "dep_cache get interrupted")),
            Exit::Die(d) => return Err((map_defect_status(&d), "dep_cache get defect")),
            Exit::FinalizationFailed(_) => {
                return Err((
                    MandrillStatus::InternalDefect,
                    "dep_cache get finalization failed",
                ));
            }
        };
        let Some(shared) = found else {
            return Err((MandrillStatus::NotFound, "dep_cache miss"));
        };
        shared
            .with(|dv| dv.value.with(Arc::clone))
            .map_err(|d| (map_defect_status(&d), "dep_cache value read defect"))?
            .map_err(|d| (map_defect_status(&d), "dep_cache inner value defect"))
    }

    pub fn dep_cache_invalidate_key(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        key: &[u8],
    ) -> BridgeResult<()> {
        let (dc, frames, _) = self.clone_dep_cache(id)?;
        let eff = dc.invalidate::<MandrillRuntimeEnv>(key.to_vec());
        match rt.env.block_on_with_frames(&eff, frames) {
            Exit::Success(()) => {
                rt.env.otel_emit_borrowed(
                    LogLevel::Debug,
                    "effect::cache",
                    "cache.dep_invalidated",
                    &[
                        ("cache_id", SinkFieldValue::I64(u64_to_i64_sat(id))),
                        ("kind", SinkFieldValue::Str("key")),
                    ],
                );
                Ok(())
            }
            Exit::Fail(e) => Err(map_dep_err(&e)),
            Exit::Interrupted => {
                Err((MandrillStatus::Cancelled, "dep_cache invalidate interrupted"))
            }
            Exit::Die(d) => Err((map_defect_status(&d), "dep_cache invalidate defect")),
            Exit::FinalizationFailed(_) => Err((
                MandrillStatus::InternalDefect,
                "dep_cache invalidate finalization failed",
            )),
        }
    }

    pub fn dep_cache_invalidate_dep(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        dep: &[u8],
    ) -> BridgeResult<()> {
        let (dc, frames, _) = self.clone_dep_cache(id)?;
        let eff = dc.invalidate_dependency::<MandrillRuntimeEnv>(dep.to_vec());
        match rt.env.block_on_with_frames(&eff, frames) {
            Exit::Success(()) => {
                rt.env.otel_emit_borrowed(
                    LogLevel::Debug,
                    "effect::cache",
                    "cache.dep_invalidated",
                    &[
                        ("cache_id", SinkFieldValue::I64(u64_to_i64_sat(id))),
                        ("kind", SinkFieldValue::Str("dep")),
                    ],
                );
                Ok(())
            }
            Exit::Fail(e) => Err(map_dep_err(&e)),
            Exit::Interrupted => Err((
                MandrillStatus::Cancelled,
                "dep_cache invalidate_dep interrupted",
            )),
            Exit::Die(d) => Err((map_defect_status(&d), "dep_cache invalidate_dep defect")),
            Exit::FinalizationFailed(_) => Err((
                MandrillStatus::InternalDefect,
                "dep_cache invalidate_dep finalization failed",
            )),
        }
    }

    pub fn dep_cache_clear(&self, rt: &MandrillRuntimeInner, id: u64) -> BridgeResult<()> {
        let (dc, frames, _) = self.clone_dep_cache(id)?;
        let eff = dc.clear::<MandrillRuntimeEnv>();
        match rt.env.block_on_with_frames(&eff, frames) {
            Exit::Success(()) => Ok(()),
            Exit::Fail(e) => Err(map_dep_err(&e)),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "dep_cache clear interrupted")),
            Exit::Die(d) => Err((map_defect_status(&d), "dep_cache clear defect")),
            Exit::FinalizationFailed(_) => Err((
                MandrillStatus::InternalDefect,
                "dep_cache clear finalization failed",
            )),
        }
    }

    pub fn dep_cache_destroy(&self, rt: &MandrillRuntimeInner, id: u64) -> BridgeResult<()> {
        self.dep_caches.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "dep_cache handle not found")),
            |live| {
                live.close(&rt.env);
                Ok(())
            },
        )
    }

    // -----------------------------------------------------------------------
    // CSPRNG, Legacy Metric Helpers, & Env Config
    // -----------------------------------------------------------------------

    /// Fill `out` using `effect_server_identity::presets::NativeOsRandomBytes`.
    pub fn random_bytes(out: &mut [u8]) -> BridgeResult<()> {
        if out.is_empty() {
            return Ok(());
        }
        NativeOsRandomBytes
            .fill_bytes(out)
            .map_err(|_| (MandrillStatus::InternalDefect, "OS CSPRNG fill failed"))
    }

    /// Uniform cryptographic `u64`.
    pub fn random_u64() -> BridgeResult<u64> {
        let mut buf = [0_u8; 8];
        Self::random_bytes(&mut buf)?;
        Ok(u64::from_le_bytes(buf))
    }

    /// Unbiased rejection-sampled cryptographic `u64` in `[lo, hi)`.
    pub fn random_range(lo: u64, hi: u64) -> BridgeResult<u64> {
        if lo >= hi {
            return Err((MandrillStatus::InvalidArg, "random_range requires lo < hi"));
        }
        let span = hi - lo;
        let threshold = u64::MAX - (u64::MAX % span);
        loop {
            let sample = Self::random_u64()?;
            if sample < threshold {
                return Ok(lo + (sample % span));
            }
        }
    }

    /// Record a metric sample through `Effect::record_metric` on `MemoryMetricRecorder`.
    pub fn record_metric(
        rt: &MandrillRuntimeInner,
        name: &str,
        kind: MetricKind,
        value: MetricValue,
    ) -> BridgeResult<()> {
        let metric_name = MetricName::new(name)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid metric name"))?;
        let desc = MetricDescriptor::new(metric_name, kind, MetricDomain::General);
        let sample = MetricSample::new(desc, MetricLabels::default(), value)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid metric sample"))?;
        let eff = Effect::<(), MetricError, MandrillRuntimeEnv>::record_metric(sample);
        match rt.env.block_on_framed(&eff) {
            Ok(Exit::Success(())) => Ok(()),
            Ok(Exit::Fail(MetricError::CapacityReached)) => {
                Err((MandrillStatus::NoSlot, "metric series capacity reached"))
            }
            Ok(Exit::Fail(
                MetricError::EmptyName
                | MetricError::EmptyLabel
                | MetricError::WrongKind
                | MetricError::NonFiniteGauge
                | MetricError::Overflow,
            )) => Err((MandrillStatus::InvalidArg, "metric sample rejected")),
            Ok(Exit::Interrupted) => Err((MandrillStatus::Cancelled, "metric interrupted")),
            Ok(Exit::Die(d)) => Err((map_defect_status(&d), "metric defect")),
            Ok(Exit::FinalizationFailed(_)) => {
                Err((MandrillStatus::InternalDefect, "metric finalization failed"))
            }
            Err(mem) => Err((map_memory_status(mem), "metric frame refused")),
        }
    }

    /// Read an environment variable via `effect::Config` + `EnvConfigSource`.
    pub fn config_env_get(rt: &MandrillRuntimeInner, key: &str) -> BridgeResult<String> {
        let Ok(path) = ConfigPath::new([Arc::<str>::from(key)]) else {
            rt.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect::config",
                "config.lookup.invalid",
                &[
                    ("source", SinkFieldValue::Str("env")),
                    (
                        "status",
                        SinkFieldValue::Str(status_name(MandrillStatus::InvalidArg)),
                    ),
                ],
            );
            return Err((MandrillStatus::InvalidArg, "invalid config key"));
        };
        let eff = Config::new(path, json_string()).load::<MandrillRuntimeEnv>();
        match rt.env.block_on_framed(&eff) {
            Ok(Exit::Success(val)) => Ok(val),
            Ok(Exit::Fail(ConfigError::Missing { .. })) => {
                Err((MandrillStatus::NotFound, "environment variable not set"))
            }
            Ok(Exit::Fail(ConfigError::Source { error, .. })) => {
                rt.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect::config",
                    "config.lookup.invalid",
                    &[
                        ("source", SinkFieldValue::Str("env")),
                        ("status", SinkFieldValue::Str(status_name(error))),
                    ],
                );
                Err((error, "config source error"))
            }
            Ok(Exit::Fail(ConfigError::Invalid { issue, .. })) => {
                let err = map_schema_issue(&issue);
                rt.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect::config",
                    "config.lookup.invalid",
                    &[
                        ("source", SinkFieldValue::Str("env")),
                        ("status", SinkFieldValue::Str(status_name(err.0))),
                    ],
                );
                Err(err)
            }
            Ok(Exit::Interrupted) => Err((MandrillStatus::Cancelled, "config load interrupted")),
            Ok(Exit::Die(d)) => Err((map_defect_status(&d), "config load defect")),
            Ok(Exit::FinalizationFailed(_)) => {
                Err((MandrillStatus::InternalDefect, "config load finalization failed"))
            }
            Err(mem) => Err((map_memory_status(mem), "config frame refused")),
        }
    }

    // -----------------------------------------------------------------------
    // `effect::JsonWriter` & Regional `PreparedJsonWriterPool` Lifecycle
    // -----------------------------------------------------------------------

    pub fn json_writer_begin(&self, rt: &MandrillRuntimeInner, max_bytes: usize) -> BridgeResult<u64> {
        let limit_bytes = if max_bytes > 0 {
            max_bytes
        } else {
            usize::try_from(rt.config.event_ring_bytes).unwrap_or(65_536)
        };
        let bytes = NonZeroUsize::new(limit_bytes)
            .ok_or((MandrillStatus::InvalidConfig, "json writer max_bytes must be > 0"))?;
        let depth = NonZeroUsize::MIN.saturating_add(63);
        let writer = JsonWriter::new(JsonWriterPolicy { bytes, depth });
        let cap = self.record_handle_cap(rt);
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.writers.try_insert_in(
            &self.alloc,
            cap,
            id,
            JsonWriterSlot::OpenOrdinary(Box::new(writer)),
            "json writer handle table refused",
        ) {
            rejected.close_and_drop();
            return Err((st, msg));
        }
        Ok(id)
    }

    /// Begin a regional `PreparedJsonWriterPool`-backed `JsonWriter` with explicit depth bound.
    pub fn json_writer_begin_with_depth(
        &self,
        max_bytes: usize,
        max_depth: usize,
    ) -> BridgeResult<u64> {
        let bytes = NonZeroUsize::new(max_bytes)
            .ok_or((MandrillStatus::InvalidConfig, "json writer max_bytes must be > 0"))?;
        let depth = NonZeroUsize::new(max_depth)
            .ok_or((MandrillStatus::InvalidConfig, "json writer max_depth must be > 0"))?;
        let map_mem = |e| (map_memory_status(e), "PreparedJsonWriterPool memory refused");
        let name_bytes = max_bytes.max(64);
        let names = max_bytes / 4 + 16;
        let wcap = PreparedJsonWriterCapacity {
            writers: 1,
            output_bytes: max_bytes,
            name_bytes,
            names,
            depth: max_depth.saturating_add(1),
            tree_frames: max_depth.saturating_add(2),
            boundaries: 1,
        };
        let frame_layout = Layout::new::<usize>();
        let demand = json_writer_pool_demand(wcap, 1, frame_layout).map_err(map_mem)?;
        let alloc = crate::memory::clone_region_alloc(
            &self.alloc,
            "json writer allocator clone refused",
        )?;
        let mem = prepare_single_partition_memory(
            alloc,
            REGION_EFFECT_JSON_WRITER,
            demand,
            MemoryPolicy::PreparedReuse,
        )?;
        let frames = mem
            .frames(REGION_EFFECT_JSON_WRITER, 1, frame_layout)
            .map_err(map_mem)?;
        let pool = PreparedJsonWriterPool::prepare(&mem, REGION_EFFECT_JSON_WRITER, wcap, frames)
            .map_err(map_mem)?;
        let sealed_memory = mem.seal();
        let writer = match pool.admit_buffered(JsonWriterPolicy { bytes, depth }) {
            Ok(w) => w,
            Err(e) => {
                drop(pool);
                sealed_memory.close();
                drop(sealed_memory);
                return Err(map_mem(e));
            }
        };
        let cap = self.writer_handle_cap();
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.writers.try_insert_in(
            &self.alloc,
            cap,
            id,
            JsonWriterSlot::OpenPrepared {
                writer: Box::new(writer),
                pool: Box::new(pool),
                sealed_memory,
            },
            "json writer handle table refused",
        ) {
            rejected.close_and_drop();
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn json_writer_mutate(
        &self,
        writer_id: u64,
        op: impl FnOnce(&mut JsonWriter) -> Result<(), SchemaIssue>,
    ) -> BridgeResult<()> {
        self.writers
            .get_mut_with(&writer_id, |slot| {
                let writer = match slot {
                    JsonWriterSlot::OpenOrdinary(w)
                    | JsonWriterSlot::OpenPrepared { writer: w, .. } => w.as_mut(),
                    JsonWriterSlot::Finished(_) => {
                        return Err((MandrillStatus::Closed, "json writer already finished"));
                    }
                };
                op(writer).map_err(|e| map_schema_issue(&e))
            })
            .unwrap_or(Err((
                MandrillStatus::NotFound,
                "json writer handle not found",
            )))
    }

    pub fn json_writer_f64(&self, writer_id: u64, value: f64) -> BridgeResult<()> {
        if !value.is_finite() {
            return Err((MandrillStatus::InvalidArg, "JSON number must be finite"));
        }
        let mut buf = StackFmt::<512>::new();
        let _ = memory_write! { into: buf, format: format_args!("{value}"), };
        self.json_writer_mutate(writer_id, |w| w.number(buf.as_str()))
    }

    pub fn json_writer_release(&self, writer_id: u64) -> BridgeResult<()> {
        self.writers.remove(&writer_id).map_or(
            Err((MandrillStatus::NotFound, "json writer handle not found")),
            |slot| {
                slot.close_and_drop();
                Ok(())
            },
        )
    }

    /// Non-destructive two-phase finalize: caches finished bytes on underbudget and consumes on fit.
    pub fn json_writer_finish(
        &self,
        writer_id: u64,
        out_cap: usize,
    ) -> BridgeResult<(Vec<u8>, bool)> {
        let finish_res = self
            .writers
            .get_mut_with(&writer_id, |slot| -> BridgeResult<(Vec<u8>, bool)> {
                let current = core::mem::replace(slot, JsonWriterSlot::Finished(Vec::new()));
                let bytes = match current {
                    JsonWriterSlot::OpenOrdinary(w) => {
                        w.finish().map_err(|e| map_schema_issue(&e))?
                    }
                    JsonWriterSlot::OpenPrepared {
                        writer,
                        pool,
                        sealed_memory,
                    } => {
                        let out_res = writer
                            .finish_prepared()
                            .map(|o| o.as_bytes().to_vec())
                            .map_err(|e| map_schema_issue(&e));
                        drop(pool);
                        sealed_memory.close();
                        drop(sealed_memory);
                        out_res?
                    }
                    JsonWriterSlot::Finished(cached) => cached,
                };
                if out_cap >= bytes.len() {
                    return Ok((bytes, true));
                }
                *slot = JsonWriterSlot::Finished(bytes.clone());
                Ok((bytes, false))
            });
        let (bytes, consumed) = match finish_res {
            Some(Ok(pair)) => pair,
            Some(Err(err)) => {
                let _ = self.writers.remove(&writer_id);
                return Err(err);
            }
            None => return Err((MandrillStatus::NotFound, "json writer handle not found")),
        };
        if consumed {
            let _ = self.writers.remove(&writer_id);
        }
        Ok((bytes, consumed))
    }
}

/// Convert a finite f64 gauge value into `MetricValue::Gauge`.
pub const fn finite_gauge_value(val: f64) -> BridgeResult<MetricValue> {
    if !val.is_finite() {
        return Err((MandrillStatus::InvalidArg, "gauge value must be finite"));
    }
    Ok(MetricValue::Gauge(GaugeValue::Float(val)))
}

/// Convert a non-negative finite f64 duration/sample into `MetricValue::Latency`.
pub fn finite_histogram_value(val: f64) -> BridgeResult<MetricValue> {
    if !val.is_finite() || val < 0.0 {
        return Err((
            MandrillStatus::InvalidArg,
            "histogram observation must be finite and non-negative",
        ));
    }
    Duration::try_from_secs_f64(val)
        .map(MetricValue::Latency)
        .map_err(|_| (MandrillStatus::InvalidArg, "histogram duration overflow"))
}
