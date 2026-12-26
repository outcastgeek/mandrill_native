//! Thin C-ABI exports for `crates/effect` core services:
//! `Cron`, `Cache`, `MemoryMetricRecorder`, `Config`, `JsonWriter`, `PureCodec::parse_str` -> TLV,
//! and `NativeOsRandomBytes`.

use crate::abi::MandrillStatus;
use crate::ffi::{BridgeResult, map_defect_status, map_memory_status};
use crate::memory::GLOBAL;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use effect::memory::{Bytes, MemoryError, MemoryPlan, MetadataLock, Partition, RegionId, RunFrames};
use effect::{
    Cache, CacheCapacity, CacheConfig, CalendarTransitionPolicy, Config, ConfigError, ConfigPath,
    ConfigSource, Cron, CronSearchBudget, DayMatch, DuplicateFields, Effect, Exit, FixedOffsetZone,
    GapPolicy, GaugeValue, JsonValue, JsonWriter, JsonWriterPolicy, MetricDescriptor, MetricDomain,
    MetricError, MetricKind, MetricLabels, MetricName, MetricSample, MetricValue, OverlapPolicy,
    PanicMessageOverflow, ParseLimits, ParsePolicy, PreparedCleanupConfig, PreparedCleanupPool,
    PreparedPanicConfig, PreparedPanicPool, PreparedScopeLimits, SchemaErrorMode, SchemaIssue,
    SharedValue, UnknownFields, UtcMillis, codec, effect, effect_fail, effect_future, effect_scope,
    effect_try_sync, json_string,
};
use effect_server::partition_demand::{
    frame_pool_demand, layout_envelope, prepared_cleanup_pool_demand, prepared_panic_pool_demand,
    run_frames_demand,
};
use effect_server_identity::presets::{NativeOsRandomBytes, NativeRandomBytes};
use std::alloc::Layout;
use std::collections::BTreeMap;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio::sync::oneshot;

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

/// Typed cache-miss sentinel used with `effect::Cache` (never cached on failure).
#[derive(Clone, Copy, Debug)]
struct CacheMiss;

#[derive(Clone)]
struct CachedEntry {
    bytes: Arc<[u8]>,
    expires_at: Option<Duration>,
}

const REGION_CACHE_SCOPE: RegionId = RegionId::named("mandrill.cache.scope");

static CACHE_ACTOR_SEQ: AtomicU64 = AtomicU64::new(1);

type RuntimeCache = Cache<Vec<u8>, CachedEntry, CacheMiss>;

struct LiveCache {
    cache: RuntimeCache,
    op_frames: Option<RunFrames>,
    max_total_bytes: usize,
    total_bytes: MetadataLock<BTreeMap<Vec<u8>, usize>>,
    close_tx: Option<oneshot::Sender<()>>,
    join_handle: Option<tokio::task::JoinHandle<()>>,
}

type CacheScopeFunding = (
    effect::memory::Memory<'static>,
    effect::EffectConstruction<MandrillRuntimeEnv, SharedValue<CacheMiss>>,
    effect::PreparedScopedExecution<SharedValue<CacheMiss>>,
    RunFrames,
);

type CacheOpenResult =
    Result<Cache<Vec<u8>, CachedEntry, CacheMiss>, (MandrillStatus, &'static str)>;
type CacheReadySlot = Arc<MetadataLock<Option<oneshot::Sender<CacheOpenResult>>>>;
type CacheCloseSlot = Arc<MetadataLock<Option<oneshot::Receiver<()>>>>;

impl LiveCache {
    fn prepare_scope_funding() -> BridgeResult<CacheScopeFunding> {
        let map_mem = |e: MemoryError| (map_memory_status(e), "effect::Cache scope memory refused");
        let base_layout = Layout::from_size_align(4096, 64)
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid cache scope frame layout"))?;
        let cache_work =
            Cache::<Vec<u8>, CachedEntry, CacheMiss>::work_frame_layout().map_err(map_mem)?;
        let layout = layout_envelope(&[base_layout, cache_work]).map_err(map_mem)?;
        let panic_cfg = PreparedPanicConfig {
            slots: 16,
            bytes_per_message: Bytes::new(128),
            overflow: PanicMessageOverflow::Utf8Prefix,
        };
        let demand = frame_pool_demand(16, layout)
            .and_then(|d| d.checked_add(frame_pool_demand(16, layout)?))
            .and_then(|d| d.checked_add(run_frames_demand(64, layout, 16, layout, 8, 8, 16, 4)?))
            .and_then(|d| {
                d.checked_add(prepared_cleanup_pool_demand::<SharedValue<CacheMiss>>(16, 8)?)
            })
            .and_then(|d| d.checked_add(prepared_panic_pool_demand(panic_cfg)?))
            .map_err(map_mem)?;
        let scope_bytes = Bytes::new(demand.bytes.get().saturating_add(128 * 1024));
        let partitions = [Partition { id: REGION_CACHE_SCOPE, capacity: scope_bytes }];
        let plan = MemoryPlan::new(scope_bytes, &partitions)
            .and_then(|p| p.metadata(REGION_CACHE_SCOPE)?.alignment(64))
            .map_err(map_mem)?;
        let scope_mem = match GLOBAL.active_region_allocator() {
            Some(alloc) => plan.prepare_in(alloc.try_clone().map_err(map_mem)?),
            None => plan.prepare(),
        }
        .map_err(map_mem)?;

        let recipes = scope_mem.frames(REGION_CACHE_SCOPE, 16, layout).map_err(map_mem)?;
        let run_frames = RunFrames::new(
            scope_mem.frames(REGION_CACHE_SCOPE, 64, layout).map_err(map_mem)?,
            scope_mem.frames(REGION_CACHE_SCOPE, 16, layout).map_err(map_mem)?,
        )
        .and_then(|rf| rf.with_cancellation(&scope_mem, REGION_CACHE_SCOPE, 8, 8))
        .and_then(|rf| {
            rf.with_child_cancellation_groups(
                &scope_mem,
                REGION_CACHE_SCOPE,
                16,
                8,
                NonZeroUsize::MIN.saturating_add(3),
                NonZeroUsize::MIN.saturating_add(15),
            )
        })
        .map_err(map_mem)?;
        let cleanup = PreparedCleanupConfig::new(
            PreparedCleanupPool::<SharedValue<CacheMiss>>::prepare(
                &scope_mem, REGION_CACHE_SCOPE, 16, 8,
            )
            .map_err(map_mem)?,
            scope_mem
                .frames(
                    REGION_CACHE_SCOPE,
                    16,
                    PreparedCleanupPool::<SharedValue<CacheMiss>>::frame_layout(),
                )
                .map_err(map_mem)?,
        );
        let panics =
            PreparedPanicPool::prepare(&scope_mem, REGION_CACHE_SCOPE, panic_cfg).map_err(map_mem)?;
        let pool = effect_scope! {
            prepare_pool;
            memory: &scope_mem,
            metadata: REGION_CACHE_SCOPE,
            scopes: 2,
            limits: PreparedScopeLimits { finalizers: 8, segments: 0 },
            callbacks: scope_mem.frames(REGION_CACHE_SCOPE, 16, layout).map_err(map_mem)?,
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
            on_capacity: |_| SharedValue::new(CacheMiss),
        }
        .map_err(map_mem)?;
        Ok((scope_mem.seal(), storage, execution, run_frames))
    }

    fn map_open_exit(exit: &Exit<(), SharedValue<CacheMiss>>) -> (MandrillStatus, &'static str) {
        match exit {
            Exit::Fail(_) => (MandrillStatus::InternalDefect, "effect::Cache make returned Fail"),
            Exit::Interrupted => (MandrillStatus::Cancelled, "effect::Cache make interrupted"),
            Exit::Die(d) => {
                let msg = match d.memory_error() {
                    Some(MemoryError::ValueTooLarge { .. }) => "effect::Cache make died: ValueTooLarge",
                    Some(MemoryError::NoSlot) => "effect::Cache make died: NoSlot",
                    Some(MemoryError::MissingRuntimeStorage) => "effect::Cache make died: MissingRuntimeStorage",
                    Some(MemoryError::CapacityExceeded { .. }) => "effect::Cache make died: CapacityExceeded",
                    Some(MemoryError::UnsupportedRunContract) => "effect::Cache make died: UnsupportedRunContract",
                    Some(MemoryError::BudgetExceeded { .. }) => "effect::Cache make died: BudgetExceeded",
                    Some(_) => "effect::Cache make died: other MemoryError",
                    None => "effect::Cache make died: non-memory Defect",
                };
                (map_defect_status(d), msg)
            }
            Exit::FinalizationFailed(_) => (
                MandrillStatus::InternalDefect,
                "effect::Cache make finalization failed",
            ),
            Exit::Success(()) => (
                MandrillStatus::InternalDefect,
                "effect::Cache exited without sending",
            ),
        }
    }

    fn build_lifecycle_program(
        storage: &effect::EffectConstruction<MandrillRuntimeEnv, SharedValue<CacheMiss>>,
        execution: &effect::PreparedScopedExecution<SharedValue<CacheMiss>>,
        max_entries: NonZeroUsize,
        ready_slot: CacheReadySlot,
        close_slot: CacheCloseSlot,
    ) -> Effect<(), SharedValue<CacheMiss>, MandrillRuntimeEnv> {
        let cfg = CacheConfig::<Vec<u8>, CacheMiss> {
            equal: Arc::new(|a, b| a == b),
            ttl: None,
            capacity: CacheCapacity::Bounded(max_entries),
            cache_failure: Arc::new(|_| false),
        };
        effect_scope! {
            storage: storage,
            execution: execution,
            body: move |scope| {
                let ready_slot = Arc::clone(&ready_slot);
                let close_slot = Arc::clone(&close_slot);
                let cache_eff = Cache::make(scope, cfg.clone(), |_| effect_fail! { error: CacheMiss });
                effect! {
                    bind;
                    program: cache_eff,
                    body: move |cache| {
                        let ready_slot = Arc::clone(&ready_slot);
                        let close_slot = Arc::clone(&close_slot);
                        effect_future! {
                            exit_with_context;
                            body: move |_env, _ctx| {
                                let tx = ready_slot.with(Option::take);
                                let rx = close_slot.with(Option::take);
                                let cache = cache.try_clone();
                                async move {
                                    if let Some(tx) = tx {
                                        match cache {
                                            Ok(c) => {
                                                let _ = tx.send(Ok(c));
                                            }
                                            Err(mem) => {
                                                let _ = tx.send(Err((
                                                    map_memory_status(mem),
                                                    "effect::Cache handle clone failed",
                                                )));
                                            }
                                        }
                                    }
                                    if let Some(rx) = rx {
                                        let _ = rx.await;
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

    fn open(
        env: &Arc<MandrillRuntimeEnv>,
        max_entries: NonZeroUsize,
        max_total_bytes: usize,
    ) -> BridgeResult<Self> {
        let (sealed_scope_mem, storage, execution, cache_frames) = Self::prepare_scope_funding()?;
        let (ready_tx, ready_rx) =
            oneshot::channel::<Result<Cache<Vec<u8>, CachedEntry, CacheMiss>, (MandrillStatus, &'static str)>>();
        let (close_tx, close_rx) = oneshot::channel::<()>();
        let ready_slot = Arc::new(MetadataLock::new(Some(ready_tx)));
        let ready_slot_err = Arc::clone(&ready_slot);
        let close_slot = Arc::new(MetadataLock::new(Some(close_rx)));
        let lifecycle = Self::build_lifecycle_program(
            &storage,
            &execution,
            max_entries,
            ready_slot,
            close_slot,
        );
        if env.is_shutdown_requested() {
            return Err((MandrillStatus::Closed, "runtime shutdown requested"));
        }
        let op_frames = cache_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "effect::Cache op_frames clone refused"))?;
        let env_clone = Arc::clone(env);
        let cache_actor_id = CACHE_ACTOR_SEQ.fetch_add(1, Ordering::Relaxed);
        let (trace_hi, trace_lo, span_id) = env.current_trace_ids();
        let inflight_guard = crate::event_ring::InFlightGuard::begin(
            Arc::clone(env),
            crate::event_ring::InFlightMeta {
                op_id: crate::event_ring::CACHE_ACTOR_OP_BASE | cache_actor_id,
                subsystem: "cache",
                label: "scope_actor",
                resource_id: cache_actor_id,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id,
            },
        );
        let handle = env.tasks.runtime().handle().clone();
        let join_handle = handle.spawn(async move {
            let _inflight = inflight_guard;
            let keep_mem = sealed_scope_mem;
            let exit = effect! {
                run_with_frames;
                program: lifecycle,
                environment: env_clone,
                frames: cache_frames,
            }
            .await;
            if let Some(tx) = ready_slot_err.with(Option::take) {
                let _ = tx.send(Err(Self::map_open_exit(&exit)));
            }
            drop(keep_mem);
        });
        let cache = env
            .tasks
            .runtime()
            .block_on(async { tokio::time::timeout(Duration::from_secs(2), ready_rx).await })
            .map_err(|_| (MandrillStatus::Timeout, "timed out opening effect::Cache"))?
            .map_err(|_| (MandrillStatus::InternalDefect, "effect::Cache startup channel dropped"))??;
        Ok(Self {
            cache,
            op_frames: Some(op_frames),
            max_total_bytes,
            total_bytes: MetadataLock::new(BTreeMap::new()),
            close_tx: Some(close_tx),
            join_handle: Some(join_handle),
        })
    }

    fn clone_handle(&self) -> Result<(RuntimeCache, RunFrames), MandrillStatus> {
        let cache = self.cache.try_clone().map_err(map_memory_status)?;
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
        if let Some(tx) = self.close_tx.take() {
            let _ = tx.send(());
        }
        if let Some(mut join) = self.join_handle.take() {
            env.tasks.runtime().block_on(async {
                if tokio::time::timeout(Duration::from_secs(5), &mut join)
                    .await
                    .is_err()
                {
                    join.abort();
                    let _ = join.await;
                }
            });
        }
    }
}

enum JsonWriterSlot {
    Open(Box<JsonWriter>),
    Finished(Vec<u8>),
}

/// Core `crates/effect` runtime services state owned by `MandrillRuntimeInner`.
pub struct EffectOpsState {
    cache: MetadataLock<Option<LiveCache>>,
    writers: MetadataLock<BTreeMap<u64, JsonWriterSlot>>,
    next_writer_id: AtomicU64,
}

impl EffectOpsState {
    #[must_use]
    pub const fn new() -> Self {
        Self {
            cache: MetadataLock::new(None),
            writers: MetadataLock::new(BTreeMap::new()),
            next_writer_id: AtomicU64::new(1),
        }
    }

    /// Deterministically close any active `effect::Cache` scope and release open writers.
    pub fn shutdown(&self, env: &Arc<MandrillRuntimeEnv>) {
        if let Some(live) = self.cache.with(Option::take) {
            live.close(env);
        }
        self.writers.with(BTreeMap::clear);
    }

    /// Evaluate the next UTC occurrence after `after_epoch_ms` using `effect::Cron`.
    pub fn cron_next_utc(expr: &str, after_epoch_ms: i64) -> BridgeResult<i64> {
        let cron = Cron::parse(expr, DayMatch::Either)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid cron expression"))?;
        let utc = FixedOffsetZone::east_seconds(0)
            .map_err(|_| (MandrillStatus::InternalDefect, "UTC offset invalid"))?;
        let transitions = CalendarTransitionPolicy {
            gap: GapPolicy::Skip,
            overlap: OverlapPolicy::Earlier,
        };
        let budget = CronSearchBudget {
            days: NonZeroUsize::MIN.saturating_add(1499),
            candidates: NonZeroUsize::MIN.saturating_add(1_999_999),
        };
        let after = after_epoch_ms
            .checked_add(1)
            .map(UtcMillis::new)
            .ok_or((MandrillStatus::InvalidArg, "cron timestamp overflow"))?;
        for span_days in [7_u64, 62, 366, 1466] {
            let window = Duration::from_hours(span_days.saturating_mul(24));
            let through = after
                .checked_add(window)
                .map_err(|_| (MandrillStatus::InvalidArg, "cron search window overflow"))?;
            let occurrences = cron
                .occurrences_between(after, through, &utc, transitions, budget)
                .map_err(|_| (MandrillStatus::NotFound, "cron evaluation found no occurrence"))?;
            if let Some(occ) = occurrences.first() {
                return Ok(occ.instant.value());
            }
        }
        Err((MandrillStatus::NotFound, "no upcoming cron occurrence"))
    }

    /// Configure (or reconfigure) the live `effect::Cache` with explicit bounds.
    pub fn cache_configure(
        &self,
        rt: &MandrillRuntimeInner,
        max_entries: usize,
        max_total_bytes: usize,
    ) -> BridgeResult<()> {
        let cap = NonZeroUsize::new(max_entries)
            .ok_or((MandrillStatus::InvalidConfig, "cache max_entries must be > 0"))?;
        if max_total_bytes == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "cache max_total_bytes must be > 0",
            ));
        }
        let next = LiveCache::open(&rt.env, cap, max_total_bytes)?;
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
        let entries = usize::try_from(rt.config.event_ring_capacity).unwrap_or(64).max(1);
        let max_bytes = usize::try_from(rt.config.event_ring_bytes)
            .unwrap_or(65_536)
            .max(1024);
        self.cache_configure(rt, entries, max_bytes)
    }

    /// Insert or replace a cached byte slice through `effect::Cache::set`.
    pub fn cache_put(
        &self,
        rt: &MandrillRuntimeInner,
        key: &[u8],
        val: &[u8],
        ttl_ms: u64,
    ) -> BridgeResult<()> {
        self.ensure_cache(rt)?;
        let entry_bytes = key.len().saturating_add(val.len());
        let cache_clone = self.cache.with(|slot| -> BridgeResult<_> {
            let live = slot
                .as_ref()
                .ok_or((MandrillStatus::Closed, "cache unavailable"))?;
            let current_total: usize = live.total_bytes.with(|m| {
                let prev = m.get(key).copied().unwrap_or(0);
                let sum: usize = m.values().copied().sum();
                sum.saturating_sub(prev).saturating_add(entry_bytes)
            });
            if current_total > live.max_total_bytes {
                return Err((
                    MandrillStatus::MemoryUnderbudget,
                    "cache entry exceeds configured max_total_bytes",
                ));
            }
            live.total_bytes.with(|m| {
                let _ = m.insert(key.to_vec(), entry_bytes);
            });
            live.clone_handle()
                .map_err(|st| (st, "cache clone refused"))
        })?;
        let (cache_clone, frames) = cache_clone;

        let expires_at = (ttl_ms > 0).then(|| {
            rt.env
                .prepared_clock
                .now()
                .saturating_add(Duration::from_millis(ttl_ms))
        });
        let entry = CachedEntry {
            bytes: Arc::from(val),
            expires_at,
        };
        let eff = cache_clone.set::<MandrillRuntimeEnv>(key.to_vec(), entry);
        let exit = rt.env.block_on_with_frames(&eff, frames);
        match exit {
            Exit::Success(()) => Ok(()),
            Exit::Fail(_) => Err((MandrillStatus::InternalDefect, "cache set failed")),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "cache set interrupted")),
            Exit::Die(d) => Err((map_defect_status(&d), "cache set defect")),
            Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "cache set finalization failed"))
            }
        }
    }

    /// Lookup a cached byte slice through `effect::Cache::get`, enforcing per-entry TTL.
    pub fn cache_get(&self, rt: &MandrillRuntimeInner, key: &[u8]) -> BridgeResult<Arc<[u8]>> {
        let Some(cache_clone) = self.cache.with(|slot| slot.as_ref().map(LiveCache::clone_handle))
        else {
            return Err((MandrillStatus::NotFound, "cache miss"));
        };
        let (cache, frames) = cache_clone.map_err(|st| (st, "cache clone refused"))?;
        let eff = cache.get::<MandrillRuntimeEnv>(key.to_vec());
        let exit = rt.env.block_on_with_frames(&eff, frames);
        let shared = match exit {
            Exit::Success(val) => val,
            Exit::Fail(_) => return Err((MandrillStatus::NotFound, "cache miss")),
            Exit::Interrupted => return Err((MandrillStatus::Cancelled, "cache get interrupted")),
            Exit::Die(d) => return Err((map_defect_status(&d), "cache get defect")),
            Exit::FinalizationFailed(_) => {
                return Err((MandrillStatus::InternalDefect, "cache get finalization failed"));
            }
        };
        let (bytes, expires_at) = shared
            .with(|e| (Arc::clone(&e.bytes), e.expires_at))
            .map_err(|d| (map_defect_status(&d), "cache value read defect"))?;
        if let Some(exp) = expires_at
            && rt.env.prepared_clock.now() >= exp
        {
            let _ = self.cache_invalidate(rt, key);
            return Err((MandrillStatus::NotFound, "cache entry expired"));
        }
        Ok(bytes)
    }

    /// Invalidate one key through `effect::Cache::invalidate`.
    pub fn cache_invalidate(&self, rt: &MandrillRuntimeInner, key: &[u8]) -> BridgeResult<()> {
        let Some((was_present, cache_clone)) = self.cache.with(|slot| {
            slot.as_ref().map(|live| {
                let removed = live.total_bytes.with(|m| m.remove(key).is_some());
                (removed, live.clone_handle())
            })
        }) else {
            return Err((MandrillStatus::NotFound, "cache key not found"));
        };
        let (cache, frames) = cache_clone.map_err(|st| (st, "cache clone refused"))?;
        let eff = cache.invalidate::<MandrillRuntimeEnv>(key.to_vec());
        let exit = rt.env.block_on_with_frames(&eff, frames);
        match exit {
            Exit::Success(()) if was_present => Ok(()),
            Exit::Success(()) => Err((MandrillStatus::NotFound, "cache key not found")),
            Exit::Fail(_) | Exit::Die(_) | Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "cache invalidate failed"))
            }
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "cache invalidate interrupted")),
        }
    }

    /// Clear all cached entries through `effect::Cache::clear`.
    pub fn cache_clear(&self, rt: &MandrillRuntimeInner) -> BridgeResult<()> {
        let Some(cache_clone) = self.cache.with(|slot| {
            slot.as_ref().map(|live| {
                live.total_bytes.with(BTreeMap::clear);
                live.clone_handle()
            })
        }) else {
            return Ok(());
        };
        let (cache, frames) = cache_clone.map_err(|st| (st, "cache clone refused"))?;
        let eff = cache.clear::<MandrillRuntimeEnv>();
        let exit = rt.env.block_on_with_frames(&eff, frames);
        match exit {
            Exit::Success(()) => Ok(()),
            Exit::Fail(_) | Exit::Die(_) | Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "cache clear failed"))
            }
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "cache clear interrupted")),
        }
    }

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
            Ok(Exit::Fail(_)) => Err((MandrillStatus::InvalidArg, "metric sample rejected")),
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
        let path = ConfigPath::new([Arc::<str>::from(key)])
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid config key"))?;
        let eff = Config::new(path, json_string()).load::<MandrillRuntimeEnv>();
        match rt.env.block_on_framed(&eff) {
            Ok(Exit::Success(val)) => Ok(val),
            Ok(Exit::Fail(ConfigError::Missing { .. })) => {
                Err((MandrillStatus::NotFound, "environment variable not set"))
            }
            Ok(Exit::Fail(ConfigError::Source { error, .. })) => {
                Err((error, "config source error"))
            }
            Ok(Exit::Fail(_)) => Err((MandrillStatus::ProtocolError, "config decode error")),
            Ok(Exit::Interrupted) => Err((MandrillStatus::Cancelled, "config load interrupted")),
            Ok(Exit::Die(d)) => Err((map_defect_status(&d), "config load defect")),
            Ok(Exit::FinalizationFailed(_)) => {
                Err((MandrillStatus::InternalDefect, "config load finalization failed"))
            }
            Err(mem) => Err((map_memory_status(mem), "config frame refused")),
        }
    }

    // -----------------------------------------------------------------------
    // `effect::JsonWriter` handle lifecycle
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
        let id = self.next_writer_id.fetch_add(1, Ordering::Relaxed);
        self.writers.with(|m| {
            let _ = m.insert(id, JsonWriterSlot::Open(Box::new(writer)));
        });
        Ok(id)
    }

    pub fn json_writer_mutate(
        &self,
        writer_id: u64,
        op: impl FnOnce(&mut JsonWriter) -> Result<(), SchemaIssue>,
    ) -> BridgeResult<()> {
        self.writers.with(|m| {
            let Some(slot) = m.get_mut(&writer_id) else {
                return Err((MandrillStatus::NotFound, "json writer handle not found"));
            };
            let JsonWriterSlot::Open(writer) = slot else {
                return Err((MandrillStatus::Closed, "json writer already finished"));
            };
            op(writer).map_err(|_| (MandrillStatus::ProtocolError, "json writer grammar or limit error"))
        })
    }

    pub fn json_writer_f64(&self, writer_id: u64, value: f64) -> BridgeResult<()> {
        if !value.is_finite() {
            return Err((MandrillStatus::InvalidArg, "JSON number must be finite"));
        }
        let formatted = format!("{value}");
        self.json_writer_mutate(writer_id, |w| w.number(&formatted))
    }

    pub fn json_writer_release(&self, writer_id: u64) -> BridgeResult<()> {
        let existed = self.writers.with(|m| m.remove(&writer_id).is_some());
        if existed {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "json writer handle not found"))
        }
    }

    /// Non-destructive two-phase finalize: caches finished bytes on underbudget and consumes on fit.
    pub fn json_writer_finish(
        &self,
        writer_id: u64,
        out_cap: usize,
    ) -> BridgeResult<(Vec<u8>, bool)> {
        self.writers.with(|m| {
            let Some(slot) = m.get_mut(&writer_id) else {
                return Err((MandrillStatus::NotFound, "json writer handle not found"));
            };
            if matches!(slot, JsonWriterSlot::Open(_)) {
                let Some(JsonWriterSlot::Open(writer)) = m.remove(&writer_id) else {
                    return Err((MandrillStatus::NotFound, "json writer handle not found"));
                };
                let bytes = writer
                    .finish()
                    .map_err(|_| (MandrillStatus::ProtocolError, "incomplete JSON document"))?;
                if out_cap >= bytes.len() {
                    return Ok((bytes, true));
                }
                let _ = m.insert(writer_id, JsonWriterSlot::Finished(bytes.clone()));
                return Ok((bytes, false));
            }
            if let Some(JsonWriterSlot::Finished(bytes)) = m.get(&writer_id) {
                if out_cap >= bytes.len()
                    && let Some(JsonWriterSlot::Finished(owned)) = m.remove(&writer_id)
                {
                    return Ok((owned, true));
                }
                if let Some(JsonWriterSlot::Finished(bytes)) = m.get(&writer_id) {
                    return Ok((bytes.clone(), false));
                }
            }
            Err((MandrillStatus::NotFound, "json writer handle not found"))
        })
    }
}

/// Strictly parse RFC 8259 JSON via `effect::PureCodec::parse_str`.
pub fn parse_json_value(raw: &str, max_depth: u32) -> Result<JsonValue, MandrillStatus> {
    let depth = usize::try_from(max_depth)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or(MandrillStatus::InvalidArg)?;
    let bytes_limit = NonZeroUsize::new(raw.len().max(1)).ok_or(MandrillStatus::InvalidArg)?;
    let nodes = NonZeroUsize::new(raw.len().saturating_add(16)).ok_or(MandrillStatus::InvalidArg)?;
    let policy = ParsePolicy {
        limits: ParseLimits {
            bytes: bytes_limit,
            depth,
            nodes,
            collection: nodes,
            issues: NonZeroUsize::MIN,
        },
        errors: SchemaErrorMode::First,
        unknown_fields: UnknownFields::Ignore,
        duplicate_fields: DuplicateFields::Reject,
    };
    let json_codec = codec! {
        pure;
        decode: |v: &JsonValue| Ok(v.clone()),
        encode: |v: &JsonValue| Ok(v.clone()),
    };
    json_codec
        .parse_str(raw, policy)
        .map_err(|_| MandrillStatus::ProtocolError)
}

/// Strictly parse RFC 8259 JSON via `effect::PureCodec::parse_str`
/// and encode into the 7-tag binary TLV consumed by `cl/effect/json-codec.lisp`.
pub fn parse_json_to_tlv(raw: &str, max_depth: u32) -> Result<Vec<u8>, MandrillStatus> {
    let val = parse_json_value(raw, max_depth).map_err(|_| MandrillStatus::InvalidArg)?;
    let mut out = Vec::with_capacity(raw.len());
    encode_tlv(&val, &mut out)?;
    Ok(out)
}

fn encode_tlv(val: &JsonValue, out: &mut Vec<u8>) -> Result<(), MandrillStatus> {
    match val {
        JsonValue::Null => out.push(0),
        JsonValue::Bool(b) => {
            out.push(1);
            out.push(u8::from(*b));
        }
        JsonValue::Number(n) => {
            if let Some(i) = n.as_i64() {
                out.push(2);
                out.extend_from_slice(&i.to_le_bytes());
            } else if let Some(f) = n.as_f64() {
                out.push(3);
                out.extend_from_slice(&f.to_le_bytes());
            } else {
                return Err(MandrillStatus::ProtocolError);
            }
        }
        JsonValue::String(s) => {
            let len = u32::try_from(s.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
            out.push(4);
            out.extend_from_slice(&len.to_le_bytes());
            out.extend_from_slice(s.as_bytes());
        }
        JsonValue::Array(items) => {
            let len = u32::try_from(items.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
            out.push(5);
            out.extend_from_slice(&len.to_le_bytes());
            for item in items {
                encode_tlv(item, out)?;
            }
        }
        JsonValue::Object(map) => {
            let len = u32::try_from(map.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
            out.push(6);
            out.extend_from_slice(&len.to_le_bytes());
            for (k, v) in map {
                let klen = u32::try_from(k.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
                out.extend_from_slice(&klen.to_le_bytes());
                out.extend_from_slice(k.as_bytes());
                encode_tlv(v, out)?;
            }
        }
    }
    Ok(())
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
