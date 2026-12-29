//! Core `MandrillRuntimeEnv` (`#[derive(EffectEnvironment)]`), per-operation `OpEnv`,
//! framed regional execution (`effect! { run_with_frames; ... }` /
//! `effect! { run_cancellable_with_frames; ... }`), and `MandrillRuntimeInner` lifecycle owner.

use crate::abi::{
    MANDRILL_REGION_PROCESS, MandrillBudgetConfig, MandrillErrorDetail, MandrillEvent,
    MandrillEventKind, MandrillMemoryReportFull, MandrillMemoryStats,
    MandrillProgramAllocatorUsage, MandrillRegionUsage, MandrillRunFramesUsage,
    MandrillShutdownReport, MandrillStatus, MandrillSubsystem,
};
use crate::cms::CmsState;
use crate::effect_concurrency::EffectConcurrencyState;
use crate::effect_ops::{EffectOpsState, EnvConfigSource};
use crate::effect_transport::EffectTransportState;
use crate::engines_a::EnginesAState;
use crate::engines_b::EnginesBState;
use crate::event_ring::{EventRing, InFlightGuard};
use crate::ffi::{BridgeResult, RegionalByteStore, map_memory_status};
use crate::html::HtmlState;
use crate::http::ServerState;
use crate::identity::IdentityState;
use crate::memory::{
    EventRingShape, REGION_CMS, REGION_EVENT_RING, REGION_HTML, REGION_IDENTITY, REGION_OTEL,
    REGION_RAYON, REGION_SERVER, REGION_SQL, REGION_TOKIO, REGION_TRACING, REGION_WEB,
    RuntimePolicy, aws_lc_allocation_calls, compute_foundation_demand_with_policy,
    memory_report_to_abi, memory_usage_to_abi, prepare_runtime_memory_with_policy,
    process_region_usage, program_allocator_usage, program_allocator_usage_to_abi,
    run_frames_usage_to_abi, run_frames_work_count, run_frames_work_layout,
    runtime_region_from_index,
};
use crate::memory_pools::MemoryPoolsState;
use crate::otel::{OtelState, prepare_tracing_foundation};
use crate::sql::SqlState;
use crate::tokio_ops::PreparedTestClockState;
use crate::web::WebState;
use effect::memory::{
    Buffer, Bytes, FixedIndex, FramePool, MemoryError, MetadataLock, PreparedMemory,
    RegionAllocator, RegionId, RunFrames,
};
use effect::{
    AdmissionCapacity, AsyncQueue, Cancellation, ClockError, CpuExecutor, Defect, Deferred,
    DiagnosticCapacity, Diagnostics, Effect, EffectEnvironment, Exit, GaugeValue, LogLevel, Logger,
    MemoryMetricRecorder, MetricCapacity, MetricKind, MetricValue, PreparedCancellationPool,
    PreparedConsole, ProviderAdmission, QueueError, QueueShutdown, ScheduledJob, StandardConsole,
    TestWallClock, Tracer, UtcMillis, WallClock, effect, effect_future, effect_sync,
};
use effect_otel::{OtelBackend, OtelContext, OtelMetricRecorder};
use effect_rayon::RayonCpu;
use effect_rayon::native::{ThreadPool as RayonThreadPool, ThreadPoolBuilder as RayonPoolBuilder};
use effect_tokio::native::{Builder as TokioBuilder, Runtime as TokioRuntime};
use effect_tokio::{
    PreparedTokioClock, PreparedTokioClockError, PreparedTokioDeadline, RuntimeOwner,
    TokioBlocking, TokioClock, TokioTasks,
};
use effect_tracing::native::{Dispatch, with_default as with_tracing_default};
use effect_tracing::{
    SharedDispatch, SinkFieldValue, clear_worker_dispatch, install_worker_dispatch,
};
use native_interop::BorrowedSlice;
use std::alloc::Layout;
use std::future::Future;
use std::num::NonZeroUsize;
use std::pin::pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::task::{Context, Poll, Waker};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// Result of racing two futures locally inside `mandrill_runtime` (`core::future::poll_fn`).
pub enum Either<L, R> {
    Left(L),
    Right(R),
}

/// Race two futures without importing `tokio::select!`.
pub async fn race_futures<L, R>(left: L, right: R) -> Either<L::Output, R::Output>
where
    L: Future,
    R: Future,
{
    let mut left = pin!(left);
    let mut right = pin!(right);
    core::future::poll_fn(|cx| {
        if let Poll::Ready(v) = left.as_mut().poll(cx) {
            return Poll::Ready(Either::Left(v));
        }
        if let Poll::Ready(v) = right.as_mut().poll(cx) {
            return Poll::Ready(Either::Right(v));
        }
        Poll::Pending
    })
    .await
}

/// Timeout a future using regional `effect_tokio::PreparedTokioClock::reserve_sleep`
/// (honoring `cancel` cooperatively without importing `tokio::time::timeout`).
pub async fn timeout_on_clock<F: Future>(
    clock: &PreparedTokioClock,
    duration: Duration,
    cancel: Cancellation,
    future: F,
) -> Result<F::Output, MandrillStatus> {
    if cancel.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    let sleep = clock.reserve_sleep(duration).map_err(|err| match err {
        PreparedTokioClockError::Clock(ClockError::Interrupted) => MandrillStatus::Cancelled,
        PreparedTokioClockError::Clock(ClockError::Overflow) => MandrillStatus::InvalidArg,
        PreparedTokioClockError::Clock(ClockError::Defect(_)) => MandrillStatus::InternalDefect,
        PreparedTokioClockError::Memory(mem) => map_memory_status(mem),
    })?;
    let mut future = pin!(future);
    let mut sleep = pin!(sleep);
    let mut cancelled = cancel.reserve_wait_owned().map_err(map_memory_status)?;
    core::future::poll_fn(|cx| {
        if let Poll::Ready(val) = future.as_mut().poll(cx) {
            return Poll::Ready(Ok(val));
        }
        if cancel.is_requested() || cancelled.poll_wait(cx).is_ready() {
            return Poll::Ready(Err(MandrillStatus::Cancelled));
        }
        if sleep.as_mut().poll(cx).is_ready() {
            return Poll::Ready(Err(MandrillStatus::Timeout));
        }
        Poll::Pending
    })
    .await
}

/// Completion handle for a tracked background task spawned on `TokioTasks::runtime()`,
/// backed strictly by `effect::Deferred` + `AtomicBool` (zero `tokio::task::JoinHandle`).
pub struct TrackedTask {
    finished: Arc<AtomicBool>,
    done: Deferred<(), ()>,
    op_id: u64,
    spawned_at: Instant,
}

impl TrackedTask {
    #[must_use]
    pub(crate) fn is_finished(&self) -> bool {
        self.finished.load(Ordering::Acquire)
    }

    #[must_use]
    pub(crate) fn age_ms(&self) -> u64 {
        u64::try_from(self.spawned_at.elapsed().as_millis()).unwrap_or(u64::MAX)
    }

    pub(crate) async fn join_bounded(&self, env: &Arc<MandrillRuntimeEnv>, limit: Duration) {
        if self.is_finished() {
            return;
        }
        let Ok(cancel) = Cancellation::try_new() else {
            return;
        };
        let Ok(timer_cancel) = Cancellation::try_new() else {
            return;
        };
        let _ = timeout_on_clock(
            &env.prepared_clock,
            limit,
            timer_cancel,
            env.await_deferred(&self.done, cancel),
        )
        .await;
    }
}

static OS_SIGNAL_RECEIVED: AtomicBool = AtomicBool::new(false);

#[cfg(unix)]
extern "C" fn mandrill_os_signal_handler(_sig: core::ffi::c_int) {
    OS_SIGNAL_RECEIVED.store(true, Ordering::Release);
}

#[cfg(unix)]
fn install_posix_signal_handlers() {
    use core::ffi::c_int;
    const SIGINT_NUM: c_int = 2;
    const SIGTERM_NUM: c_int = 15;
    unsafe extern "C" {
        fn signal(sig: c_int, handler: extern "C" fn(c_int)) -> usize;
    }
    OS_SIGNAL_RECEIVED.store(false, Ordering::Release);
    // SAFETY: `mandrill_os_signal_handler` performs only an async-signal-safe atomic store.
    unsafe {
        let _ = signal(SIGINT_NUM, mandrill_os_signal_handler);
        let _ = signal(SIGTERM_NUM, mandrill_os_signal_handler);
    }
}

#[cfg(not(unix))]
fn install_posix_signal_handlers() {}

/// Monotonic unique runtime instance identifier (`1..=u32::MAX`) for foreign-runtime checks.
static NEXT_RUNTIME_INSTANCE_ID: AtomicU64 = AtomicU64::new(1);

/// Optional `RayonCpu` wired directly as `HasCpuExecutor` on `MandrillRuntimeEnv`.
pub struct OptionalRayonCpu(pub(crate) Option<RayonCpu>);

impl OptionalRayonCpu {
    #[must_use]
    pub(crate) const fn as_ref(&self) -> Option<&RayonCpu> {
        self.0.as_ref()
    }
}

impl CpuExecutor for OptionalRayonCpu {
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect> {
        self.0
            .as_ref()
            .map_or_else(|| Err(Defect::new("RayonCpu disabled")), |cpu| cpu.submit(job))
    }
}

/// Real UTC system wall clock with optional `effect::TestWallClock` override.
pub struct RuntimeWallClock(MetadataLock<Option<TestWallClock>>);

impl RuntimeWallClock {
    #[must_use]
    pub(crate) const fn new() -> Self {
        Self(MetadataLock::new(None))
    }

    pub(crate) fn set_test_ms(&self, epoch_ms: i64) {
        self.0.with(|slot| match slot {
            Some(clock) => clock.set(UtcMillis::new(epoch_ms)),
            None => *slot = Some(TestWallClock::new(UtcMillis::new(epoch_ms))),
        });
    }

    pub(crate) fn advance_test_ms(&self, delta_ms: u64) -> BridgeResult<i64> {
        self.0.with(|slot| {
            let Some(clock) = slot.as_ref() else {
                return Err((MandrillStatus::NotFound, "TestWallClock not installed"));
            };
            clock
                .advance(Duration::from_millis(delta_ms))
                .map(UtcMillis::value)
                .map_err(|_| (MandrillStatus::InvalidArg, "TestWallClock advance overflow"))
        })
    }

    pub(crate) fn clear_test(&self) {
        self.0.with(|slot| {
            *slot = None;
        });
    }

    #[must_use]
    pub(crate) fn now_utc_millis(&self) -> UtcMillis {
        if let Some(instant) = self.0.with(|slot| slot.as_ref().map(TestWallClock::instant)) {
            return instant;
        }
        system_utc_millis()
    }
}

impl WallClock for RuntimeWallClock {
    type Error = core::convert::Infallible;

    fn now(&self) -> Effect<UtcMillis, Self::Error> {
        let instant = self.now_utc_millis();
        effect_sync! { body: move || instant, }
    }
}

fn system_utc_millis() -> UtcMillis {
    let truncated = match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(d) => UNIX_EPOCH + Duration::from_millis(u64::try_from(d.as_millis()).unwrap_or(u64::MAX)),
        Err(e) => {
            let d = e.duration();
            UNIX_EPOCH
                .checked_sub(Duration::from_millis(u64::try_from(d.as_millis()).unwrap_or(0)))
                .unwrap_or(UNIX_EPOCH)
        }
    };
    UtcMillis::from_system_time(truncated).unwrap_or(UtcMillis::new(0))
}

/// Regional error-detail record storing the most recent diagnostic message in `REGION_EVENT_RING`.
pub struct ErrorDetailStore {
    pub(crate) subsystem: MandrillSubsystem,
    pub(crate) status: MandrillStatus,
    pub(crate) trace_id_hi: u64,
    pub(crate) trace_id_lo: u64,
    pub(crate) span_id: u64,
    pub(crate) parent_span_id: u64,
    pub(crate) buffer: Buffer<'static>,
}

impl ErrorDetailStore {
    pub(crate) const fn new(buffer: Buffer<'static>) -> Self {
        Self {
            subsystem: MandrillSubsystem::Runtime,
            status: MandrillStatus::Ok,
            trace_id_hi: 0,
            trace_id_lo: 0,
            span_id: 0,
            parent_span_id: 0,
            buffer,
        }
    }

    pub(crate) fn record(
        &mut self,
        subsystem: MandrillSubsystem,
        status: MandrillStatus,
        trace: (u64, u64, u64, u64),
        msg: &str,
    ) {
        let (trace_id_hi, trace_id_lo, span_id, parent_span_id) = trace;
        self.subsystem = subsystem;
        self.status = status;
        self.trace_id_hi = trace_id_hi;
        self.trace_id_lo = trace_id_lo;
        self.span_id = span_id;
        self.parent_span_id = parent_span_id;
        self.buffer.clear();
        let cap = self.buffer.capacity().get();
        let slice = if msg.len() <= cap {
            msg.as_bytes()
        } else {
            let mut end = cap;
            while end > 0 && !msg.is_char_boundary(end) {
                end -= 1;
            }
            msg.as_bytes().get(..end).unwrap_or(&[])
        };
        let _ = self.buffer.extend_from_slice(slice);
    }

    pub(crate) fn as_detail(&self) -> MandrillErrorDetail {
        MandrillErrorDetail {
            subsystem: self.subsystem as u32,
            status: self.status.as_i32(),
            trace_id_hi: self.trace_id_hi,
            trace_id_lo: self.trace_id_lo,
            span_id: self.span_id,
            message: BorrowedSlice::from_slice(self.buffer.as_slice()),
        }
    }
}

/// Core `Effect<A, E, R>` execution environment backing `MandrillRuntime`.
#[derive(EffectEnvironment)]
#[effect_environment(
    cancellation = cancellation,
    task_spawner(provider = TokioTasks, get = tasks),
    blocking_executor(provider = TokioBlocking, get = blocking),
    clock(provider = TokioClock, get = clock),
    wall_clock(provider = RuntimeWallClock, get = wall_clock),
    cpu_executor(provider = OptionalRayonCpu, get = rayon_cpu),
    console(provider = StandardConsole, get = console),
    logger = logger,
    tracer = tracer,
    metric_recorder(provider = MemoryMetricRecorder, get = metrics),
    config_source(provider = EnvConfigSource, get = config_source),
)]
pub struct MandrillRuntimeEnv {
    pub(crate) cancellation: Cancellation,
    pub(crate) tasks: TokioTasks,
    pub(crate) blocking: TokioBlocking,
    pub(crate) clock: TokioClock,
    pub(crate) prepared_clock: PreparedTokioClock,
    pub(crate) wall_clock: RuntimeWallClock,
    pub(crate) rayon_cpu: OptionalRayonCpu,
    pub(crate) console: StandardConsole,
    pub(crate) prepared_console: PreparedConsole,
    pub(crate) policy: RuntimePolicy,
    pub(crate) op_cancel_pool: PreparedCancellationPool,
    pub(crate) op_cancellations: MetadataLock<FixedIndex<'static, u64, Cancellation>>,
    pub(crate) deadlines: MetadataLock<FixedIndex<'static, u64, PreparedTokioDeadline>>,
    pub(crate) next_deadline_seq: AtomicU64,
    pub(crate) next_actor_seq: AtomicU64,
    pub(crate) runtime_instance_id: u64,
    pub(crate) logger: Logger,
    pub(crate) tracer: Tracer,
    pub(crate) dispatch_slot: SharedDispatch,
    pub(crate) otel_backend: MetadataLock<Option<OtelBackend>>,
    pub(crate) otel_tracer: MetadataLock<Option<Tracer>>,
    pub(crate) otel_metrics: MetadataLock<Option<OtelMetricRecorder>>,
    pub(crate) rayon_diagnostics: Arc<crate::rayon_ops::RayonDiagnosticCounters>,
    pub(crate) metrics: MemoryMetricRecorder,
    pub(crate) config_source: EnvConfigSource,
    pub(crate) diagnostics: Diagnostics,
    pub(crate) event_ring: EventRing,
    pub(crate) payloads: RegionalByteStore,
    pub(crate) run_frames: RunFrames,
    pub(crate) otel_frames: FramePool<'static>,
    pub(crate) shutdown_requested: AtomicBool,
    pub(crate) signal_stop: Cancellation,
    pub(crate) tracked_tasks: MetadataLock<FixedIndex<'static, u64, TrackedTask>>,
    pub(crate) next_tracked_task_seq: AtomicU64,
}

/// Per-operation `EffectEnvironment` carrying an independent `Cancellation` token
/// from `op_cancel_pool` while delegating every service directly to `MandrillRuntimeEnv`.
#[derive(EffectEnvironment)]
#[effect_environment(
    cancellation = cancellation,
    task_spawner(provider = TokioTasks, get = &self.inner.tasks),
    blocking_executor(provider = TokioBlocking, get = &self.inner.blocking),
    clock(provider = TokioClock, get = &self.inner.clock),
    wall_clock(provider = RuntimeWallClock, get = &self.inner.wall_clock),
    cpu_executor(provider = OptionalRayonCpu, get = &self.inner.rayon_cpu),
    console(provider = StandardConsole, get = &self.inner.console),
    logger = &self.inner.logger,
    tracer = &self.inner.tracer,
    metric_recorder(provider = MemoryMetricRecorder, get = &self.inner.metrics),
    config_source(provider = EnvConfigSource, get = &self.inner.config_source),
)]
pub struct OpEnv {
    pub(crate) cancellation: Cancellation,
    pub(crate) inner: Arc<MandrillRuntimeEnv>,
}

/// Per-operation `EffectEnvironment` carrying an independent `Cancellation` token,
/// live regional `OtelBackend` (`HasOtel`), and matching `OTel` `Tracer`, while delegating
/// every other service directly to `MandrillRuntimeEnv`.
#[derive(EffectEnvironment)]
#[effect_environment(
    cancellation = cancellation,
    task_spawner(provider = TokioTasks, get = &self.inner.tasks),
    blocking_executor(provider = TokioBlocking, get = &self.inner.blocking),
    clock(provider = TokioClock, get = &self.inner.clock),
    wall_clock(provider = RuntimeWallClock, get = &self.inner.wall_clock),
    cpu_executor(provider = OptionalRayonCpu, get = &self.inner.rayon_cpu),
    console(provider = StandardConsole, get = &self.inner.console),
    logger = &self.inner.logger,
    tracer = tracer,
    otel = otel,
    metric_recorder(provider = MemoryMetricRecorder, get = &self.inner.metrics),
    config_source(provider = EnvConfigSource, get = &self.inner.config_source),
)]
pub struct OtelOpEnv {
    pub(crate) cancellation: Cancellation,
    pub(crate) otel: OtelBackend,
    pub(crate) tracer: Tracer,
    pub(crate) inner: Arc<MandrillRuntimeEnv>,
}

#[must_use]
pub fn u64_to_i64_sat(val: u64) -> i64 {
    i64::try_from(val).unwrap_or(i64::MAX)
}

#[must_use]
pub fn usize_to_i64_sat(val: usize) -> i64 {
    i64::try_from(val).unwrap_or(i64::MAX)
}

#[must_use]
pub const fn status_name(status: MandrillStatus) -> &'static str {
    match status {
        MandrillStatus::Ok => "ok",
        MandrillStatus::InvalidArg => "invalid_arg",
        MandrillStatus::InvalidConfig => "invalid_config",
        MandrillStatus::MemoryUnderbudget => "memory_underbudget",
        MandrillStatus::NoSlot => "no_slot",
        MandrillStatus::Closed => "closed",
        MandrillStatus::Timeout => "timeout",
        MandrillStatus::Cancelled => "cancelled",
        MandrillStatus::NotFound => "not_found",
        MandrillStatus::Conflict => "conflict",
        MandrillStatus::Unauthorized => "unauthorized",
        MandrillStatus::Forbidden => "forbidden",
        MandrillStatus::CommitOutcomeUnknown => "commit_outcome_unknown",
        MandrillStatus::IoError => "io_error",
        MandrillStatus::ProtocolError => "protocol_error",
        MandrillStatus::InternalDefect => "internal_defect",
        MandrillStatus::AbiMismatch => "abi_mismatch",
        MandrillStatus::SubsystemDisabled => "subsystem_disabled",
        MandrillStatus::RowLimit => "row_limit",
        MandrillStatus::MaintenanceRequired => "maintenance_required",
        MandrillStatus::ReplicaNotAuthoritative => "replica_not_authoritative",
        MandrillStatus::RequiresTwoFactor => "requires_two_factor",
        MandrillStatus::MissingCapability => "missing_capability",
        MandrillStatus::StaleGrant => "stale_grant",
    }
}

const _: () = {
    const fn assert_otel_env<
        T: effect_otel::HasOtel
            + effect::HasLogger
            + effect::HasTracer
            + effect::HasMetricRecorder
            + effect::HasClock,
    >() {
    }
    const fn assert_base_env<
        T: effect::HasLogger
            + effect::HasTracer
            + effect::HasMetricRecorder
            + effect::HasClock,
    >() {
    }
    assert_otel_env::<OtelOpEnv>();
    assert_base_env::<MandrillRuntimeEnv>();
    assert_base_env::<OpEnv>();
};

impl MandrillRuntimeEnv {
    /// Allocate a non-colliding background actor op ID for `EventRing::inflight`.
    #[must_use]
    pub(crate) fn next_actor_op_id(&self) -> u64 {
        let seq = self.next_actor_seq.fetch_add(1, Ordering::Relaxed);
        crate::event_ring::EFFECT_ACTOR_OP_BASE | (seq & 0x0FFF_FFFF_FFFF_FFFF)
    }

    /// Return whether cooperative runtime shutdown has been requested.
    #[must_use]
    pub(crate) fn is_shutdown_requested(&self) -> bool {
        self.shutdown_requested.load(Ordering::Acquire)
    }

    /// Return the consumer-configured bounded handle slab capacity (`ring.inflight_capacity`).
    #[must_use]
    pub(crate) fn handle_capacity(&self) -> usize {
        self.op_cancellations.with(|idx| idx.capacity())
    }

    /// Reserve an independent per-op `Cancellation` from `op_cancel_pool` and index it by `op_id`.
    pub(crate) fn register_op_cancellation(&self, op_id: u64) -> BridgeResult<Cancellation> {
        if self.is_shutdown_requested() {
            return Err((MandrillStatus::Closed, "runtime shutdown requested"));
        }
        let cancel = match self.op_cancel_pool.reserve() {
            Ok(c) => c,
            Err(e) => {
                let (active, max) = self.op_cancellations.with(|idx| (idx.len(), idx.capacity()));
                self.otel_emit_borrowed(
                    LogLevel::Warn,
                    "mandrill_runtime::cancel",
                    "cancel.pool_exhausted",
                    &[
                        ("active", SinkFieldValue::I64(usize_to_i64_sat(active))),
                        ("max", SinkFieldValue::I64(usize_to_i64_sat(max))),
                        ("op_id", SinkFieldValue::U64(op_id)),
                    ],
                );
                return Err((map_memory_status(e), "op cancellation pool exhausted"));
            }
        };
        if op_id != 0 {
            let stored = cancel
                .try_clone()
                .map_err(|e| (map_memory_status(e), "op cancellation clone refused"))?;
            let inserted = self.op_cancellations.with(|idx| idx.insert(op_id, stored));
            if let Err((_, dropped)) = inserted {
                drop(dropped);
                let (active, max) = self.op_cancellations.with(|idx| (idx.len(), idx.capacity()));
                self.otel_emit_borrowed(
                    LogLevel::Warn,
                    "mandrill_runtime::cancel",
                    "cancel.pool_exhausted",
                    &[
                        ("active", SinkFieldValue::I64(usize_to_i64_sat(active))),
                        ("max", SinkFieldValue::I64(usize_to_i64_sat(max))),
                        ("op_id", SinkFieldValue::U64(op_id)),
                    ],
                );
                return Err((MandrillStatus::NoSlot, "op cancellation index full"));
            }
        }
        Ok(cancel)
    }

    /// Remove `op_id` from `op_cancellations` so its slot returns immediately to `op_cancel_pool`.
    pub(crate) fn unregister_op_cancellation(&self, op_id: u64) {
        if op_id == 0 {
            return;
        }
        let _ = self.op_cancellations.with(|idx| idx.remove(&op_id));
    }

    /// Install or clear the live regional `OtelBackend`, cached `Tracer`, and prepared
    /// `OtelMetricRecorder` on `MandrillRuntimeEnv`.
    pub(crate) fn set_otel_backend(
        &self,
        backend: Option<OtelBackend>,
        tracer: Option<Tracer>,
        metrics: Option<OtelMetricRecorder>,
    ) {
        self.otel_backend.with(|slot| *slot = backend);
        self.otel_tracer.with(|slot| *slot = tracer);
        self.otel_metrics.with(|slot| *slot = metrics);
    }

    /// Clear the live regional `OtelBackend`, cached `Tracer`, and `OtelMetricRecorder`
    /// prior to provider close or memory seal.
    pub(crate) fn clear_otel_backend(&self) {
        self.otel_backend.with(|slot| *slot = None);
        self.otel_tracer.with(|slot| *slot = None);
        self.otel_metrics.with(|slot| *slot = None);
    }

    /// Clone the currently active regional `OtelBackend`, if `OTel` providers are live.
    #[must_use]
    pub(crate) fn current_otel_backend(&self) -> Option<OtelBackend> {
        self.otel_backend
            .with(|slot| slot.as_ref().and_then(|b| b.try_clone().ok()))
    }

    /// Emit a zero-allocation borrowed structured log directly through the live `OtelBackend`
    /// with active thread-local W3C trace correlation (fast-rejecting via `allows` when disabled).
    pub(crate) fn otel_emit_borrowed(
        &self,
        level: LogLevel,
        target: &'static str,
        event: &'static str,
        fields: &[(&'static str, SinkFieldValue<'_>)],
    ) {
        let otel_level = crate::otel::log_level_to_otel_level(level);
        let backend = self.otel_backend.with(|slot| {
            let b = slot.as_ref()?;
            if !b.allows(target, otel_level) {
                return None;
            }
            b.try_clone().ok()
        });
        if let Some(backend) = backend {
            crate::otel::emit_structured_borrowed_on_backend(
                &backend, level, target, event, fields,
            );
        }
    }

    /// Record a metric sample ONCE directly into the live prepared `OtelMetricRecorder`
    /// (zero `SyncWake`, zero `BTreeMap`, zero duplicate `MemoryMetricRecorder` writes).
    pub(crate) fn otel_record_metric_once(
        &self,
        name: &'static str,
        kind: MetricKind,
        labels: &[(&'static str, &str)],
        value: MetricValue,
    ) {
        let recorder = self
            .otel_metrics
            .with(|slot| slot.as_ref().and_then(|m| m.try_clone().ok()));
        if let Some(recorder) = recorder {
            crate::otel::record_metric_on_recorder(&recorder, name, kind, labels, value);
        }
    }

    /// Lock-free check whether `target` at `level` passes the live `OTel` filter.
    #[must_use]
    pub(crate) fn otel_allows(&self, target: &str, level: LogLevel) -> bool {
        let otel_level = crate::otel::log_level_to_otel_level(level);
        self.otel_backend
            .with(|slot| slot.as_ref().is_some_and(|b| b.allows(target, otel_level)))
    }

    /// Observe `run_frames` slot exhaustion on `mandrill_runtime::memory`.
    pub(crate) fn observe_run_frames_no_slot(&self, pool: &'static str) {
        self.otel_emit_borrowed(
            LogLevel::Error,
            "mandrill_runtime::memory",
            "run_frames.no_slot",
            &[("pool", SinkFieldValue::Str(pool))],
        );
        self.otel_record_metric_once(
            "mandrill_memory_exhausted_total",
            MetricKind::Counter,
            &[("region", pool)],
            MetricValue::Counter(1),
        );
    }

    /// Observe task completion 3-leg timings and metrics on `mandrill_runtime::task`
    /// and `mandrill_runtime::event_ring`.
    pub(crate) fn observe_inflight_completion(
        &self,
        comp: &crate::event_ring::InFlightCompletion,
        from_pickup: bool,
    ) {
        self.otel_record_metric_once(
            "mandrill_tasks_inflight",
            MetricKind::Gauge,
            &[("subsystem", comp.subsystem)],
            MetricValue::Gauge(GaugeValue::Integer(i128::from(
                u64::try_from(comp.remaining).unwrap_or(u64::MAX),
            ))),
        );
        self.otel_record_metric_once(
            "mandrill_task_queue_wait_ms",
            MetricKind::Latency,
            &[("subsystem", comp.subsystem)],
            MetricValue::Latency(Duration::from_millis(comp.queue_wait_ms)),
        );
        self.otel_record_metric_once(
            "mandrill_task_exec_ms",
            MetricKind::Latency,
            &[("subsystem", comp.subsystem)],
            MetricValue::Latency(Duration::from_millis(comp.exec_ms)),
        );
        if from_pickup {
            self.otel_record_metric_once(
                "mandrill_event_ring_pickup_wait_ms",
                MetricKind::Latency,
                &[],
                MetricValue::Latency(Duration::from_millis(comp.pickup_wait_ms)),
            );
            if comp.pickup_wait_ms > 100 {
                self.otel_emit_borrowed(
                    LogLevel::Warn,
                    "mandrill_runtime::event_ring",
                    "event_ring.pickup_slow",
                    &[
                        ("op_id", SinkFieldValue::U64(comp.op_id)),
                        (
                            "pickup_wait_ms",
                            SinkFieldValue::I64(u64_to_i64_sat(comp.pickup_wait_ms)),
                        ),
                        ("subsystem", SinkFieldValue::Str(comp.subsystem)),
                    ],
                );
            }
        }
        if comp.queue_wait_ms > 50 || comp.pickup_wait_ms > 100 {
            self.otel_emit_borrowed(
                LogLevel::Warn,
                "mandrill_runtime::task",
                "task.pending_slow",
                &[
                    ("op_id", SinkFieldValue::U64(comp.op_id)),
                    ("subsystem", SinkFieldValue::Str(comp.subsystem)),
                    ("op_kind", SinkFieldValue::Str(comp.op_kind)),
                    (
                        "queue_wait_ms",
                        SinkFieldValue::I64(u64_to_i64_sat(comp.queue_wait_ms)),
                    ),
                    (
                        "pickup_wait_ms",
                        SinkFieldValue::I64(u64_to_i64_sat(comp.pickup_wait_ms)),
                    ),
                ],
            );
        }
        self.otel_emit_borrowed(
            LogLevel::Debug,
            "mandrill_runtime::task",
            "task.completed",
            &[
                ("op_id", SinkFieldValue::U64(comp.op_id)),
                ("subsystem", SinkFieldValue::Str(comp.subsystem)),
                ("op_kind", SinkFieldValue::Str(comp.op_kind)),
                (
                    "queue_wait_ms",
                    SinkFieldValue::I64(u64_to_i64_sat(comp.queue_wait_ms)),
                ),
                ("exec_ms", SinkFieldValue::I64(u64_to_i64_sat(comp.exec_ms))),
                (
                    "pickup_wait_ms",
                    SinkFieldValue::I64(u64_to_i64_sat(comp.pickup_wait_ms)),
                ),
            ],
        );
        if self.event_ring.is_trace_enabled() {
            self.emit_inflight_complete_debug(comp);
        }
    }

    fn emit_inflight_complete_debug(&self, comp: &crate::event_ring::InFlightCompletion) {
        self.otel_emit_borrowed(
            LogLevel::Debug,
            "mandrill_runtime::event_ring",
            "event_ring.inflight.complete",
            &[
                ("op_id", SinkFieldValue::U64(comp.op_id)),
                ("subsystem", SinkFieldValue::Str(comp.subsystem)),
                ("label", SinkFieldValue::Str(comp.label)),
                (
                    "queue_wait_ms",
                    SinkFieldValue::I64(u64_to_i64_sat(comp.queue_wait_ms)),
                ),
                ("exec_ms", SinkFieldValue::I64(u64_to_i64_sat(comp.exec_ms))),
                (
                    "pickup_wait_ms",
                    SinkFieldValue::I64(u64_to_i64_sat(comp.pickup_wait_ms)),
                ),
                (
                    "remaining",
                    SinkFieldValue::I64(usize_to_i64_sat(comp.remaining)),
                ),
            ],
        );
    }

    /// Emit `task.defect` (`ERROR`) on `mandrill_runtime::task` for `Die`/`FinalizationFailed`/panic.
    pub(crate) fn observe_task_defect(&self, op_id: u64, subsystem: &'static str, kind: &'static str) {
        self.otel_emit_borrowed(
            LogLevel::Error,
            "mandrill_runtime::task",
            "task.defect",
            &[
                ("op_id", SinkFieldValue::U64(op_id)),
                ("subsystem", SinkFieldValue::Str(subsystem)),
                ("kind", SinkFieldValue::Str(kind)),
            ],
        );
    }

    /// Construct a scoped [`OtelOpEnv`] carrying a live `HasOtel` backend and matching `Tracer`.
    #[must_use]
    pub(crate) fn try_otel_op_env(self: &Arc<Self>, op_cancel: Cancellation) -> Option<OtelOpEnv> {
        let base_otel = self.current_otel_backend()?;
        let (hi, lo, sid, parent_sid) = crate::otel::call_trace_quad();
        let otel = if hi != 0 || lo != 0 {
            let eff_sid = if sid != 0 { sid } else { 1 };
            let ctx = OtelContext::from_trace_ids_with_parent(hi, lo, eff_sid, parent_sid, 0x01);
            base_otel.with_context(ctx).unwrap_or(base_otel)
        } else {
            base_otel
        };
        let tracer = self
            .otel_tracer
            .with(|slot| slot.as_ref().and_then(|t| t.try_clone().ok()))?;
        Some(OtelOpEnv {
            cancellation: op_cancel,
            otel,
            tracer,
            inner: Arc::clone(self),
        })
    }

    /// Cooperatively cancel an active operation by `op_id`.
    pub(crate) fn cancel_op(&self, op_id: u64) -> BridgeResult<()> {
        if op_id == 0 {
            return Err((MandrillStatus::InvalidArg, "op_id must be non-zero"));
        }
        let cloned = self
            .op_cancellations
            .with(|idx| idx.get(&op_id).map(Cancellation::try_clone));
        match cloned {
            Some(Ok(cancel)) => {
                self.event_ring.mark_inflight_cancelling(op_id);
                let _ = cancel.request();
                self.otel_emit_borrowed(
                    LogLevel::Debug,
                    "mandrill_runtime::cancel",
                    "cancel.requested",
                    &[("op_id", SinkFieldValue::U64(op_id))],
                );
                Ok(())
            }
            Some(Err(mem)) => Err((map_memory_status(mem), "op cancellation clone refused")),
            None => Err((MandrillStatus::NotFound, "active op_id not found")),
        }
    }

    /// Request cooperative cancellation across every currently indexed active operation.
    pub(crate) fn cancel_all_ops(&self) {
        let _ = self.cancel_all_ops_counted();
    }

    /// Request cooperative cancellation across all active ops and return count cancelled.
    pub(crate) fn cancel_all_ops_counted(&self) -> usize {
        let entries: Vec<(u64, Cancellation)> = self.op_cancellations.with(|idx| {
            idx.entries()
                .iter()
                .filter_map(|(id, c)| c.try_clone().ok().map(|tok| (*id, tok)))
                .collect()
        });
        let count = entries.len();
        for (op_id, cancel) in entries {
            self.event_ring.mark_inflight_cancelling(op_id);
            let _ = cancel.request();
        }
        count
    }

    /// Execute an immediate synchronous framed `Effect` (`Deferred::complete`, non-blocking
    /// `AsyncQueue::offer`, `AsyncQueue::shutdown`) strictly through `effect! { run_with_frames; ... }`
    /// with `Waker::noop()` (zero heap waker allocation, zero `SyncWake` spin-poll rigs).
    fn poll_once_framed<A, E>(
        self: &Arc<Self>,
        program: &Effect<A, E, Self>,
    ) -> Option<Exit<A, E>>
    where
        A: Send + 'static,
        E: Send + 'static,
    {
        let frames = self.run_frames.try_clone().ok()?;
        let mut fut = pin!(effect! {
            run_with_frames;
            program: program,
            environment: Arc::clone(self),
            frames: frames,
        });
        let mut cx = Context::from_waker(Waker::noop());
        for _ in 0..4u8 {
            if let Poll::Ready(exit) = fut.as_mut().poll(&mut cx) {
                return Some(exit);
            }
        }
        None
    }

    /// Wait synchronously (with an uncancelled bounded timeout) for a `TrackedTask` to finish
    /// strictly via framed `Effect` execution.
    pub(crate) fn join_task_sync(self: &Arc<Self>, task: &TrackedTask, limit: Duration) {
        if task.is_finished() {
            return;
        }
        let cloned = TrackedTask {
            finished: Arc::clone(&task.finished),
            done: task.done.clone(),
            op_id: task.op_id,
            spawned_at: task.spawned_at,
        };
        let env = Arc::clone(self);
        let eff: Effect<(), (), Self> = effect_future! {
            once;
            body: move |_cancel| async move {
                cloned.join_bounded(&env, limit).await;
            },
        };
        let _ = self.block_on_framed(&eff);
    }

    /// Complete an `effect::Deferred` synchronously via framed `Effect` execution.
    pub(crate) fn complete_deferred_now<A, E>(
        self: &Arc<Self>,
        deferred: &Deferred<A, E>,
        exit: Exit<A, E>,
    ) -> bool
    where
        A: Send + 'static,
        E: Send + 'static,
    {
        let eff = deferred.complete::<Self>(exit);
        matches!(self.poll_once_framed(&eff), Some(Exit::Success(true)))
    }

    /// Await an `effect::Deferred` asynchronously via framed cancellable `Effect` execution.
    pub(crate) async fn await_deferred<A, E>(
        self: &Arc<Self>,
        deferred: &Deferred<A, E>,
        cancel: Cancellation,
    ) -> Exit<A, E>
    where
        A: Send + 'static,
        E: Send + 'static,
    {
        match self
            .run_cancellable_framed(cancel, deferred.await_value::<OpEnv>())
            .await
        {
            Ok(exit) => exit,
            Err(mem) => Exit::Die(mem.into()),
        }
    }

    /// Non-blocking single-poll offer onto an `effect::AsyncQueue` via framed `Effect` execution.
    pub(crate) fn try_offer_queue_now<A>(
        self: &Arc<Self>,
        queue: &AsyncQueue<A>,
        value: A,
    ) -> Result<(), MandrillStatus>
    where
        A: Send + 'static,
    {
        let eff = queue.offer::<Self>(value);
        match self.poll_once_framed(&eff) {
            Some(Exit::Success(())) => Ok(()),
            Some(Exit::Fail(QueueError::Shutdown)) => Err(MandrillStatus::Closed),
            Some(Exit::Interrupted) => Err(MandrillStatus::Cancelled),
            Some(Exit::Die(_) | Exit::FinalizationFailed(_)) => Err(MandrillStatus::InternalDefect),
            None => Err(MandrillStatus::NoSlot),
        }
    }

    /// Take from an `effect::AsyncQueue` asynchronously via framed cancellable `Effect` execution.
    pub(crate) async fn take_queue<A>(
        self: &Arc<Self>,
        queue: &AsyncQueue<A>,
        cancel: Cancellation,
    ) -> Exit<A, QueueError>
    where
        A: Send + 'static,
    {
        match self
            .run_cancellable_framed(cancel, queue.take::<OpEnv>())
            .await
        {
            Ok(exit) => exit,
            Err(mem) => Exit::Die(mem.into()),
        }
    }

    /// Shut down an `effect::AsyncQueue` synchronously via framed `Effect` execution.
    pub(crate) fn shutdown_queue_now<A>(
        self: &Arc<Self>,
        queue: &AsyncQueue<A>,
        mode: QueueShutdown,
    ) where
        A: Send + 'static,
    {
        let eff = queue.shutdown::<Self>(mode);
        let _ = self.poll_once_framed(&eff);
    }

    /// Spawn a background task tracked by an `effect::Deferred` completion handle and return it.
    pub(crate) fn spawn_tracked_handle<F>(self: &Arc<Self>, future: F) -> TrackedTask
    where
        F: Future<Output = ()> + Send + 'static,
    {
        self.spawn_tracked_handle_for_op(0, future)
    }

    fn spawn_tracked_handle_for_op<F>(self: &Arc<Self>, op_id: u64, future: F) -> TrackedTask
    where
        F: Future<Output = ()> + Send + 'static,
    {
        type TaskDonePayload = (Arc<MandrillRuntimeEnv>, Arc<AtomicBool>, Deferred<(), ()>, u64);
        let finished = Arc::new(AtomicBool::new(false));
        let done = Deferred::<(), ()>::new();
        let finished_task = Arc::clone(&finished);
        let done_task = done.clone();
        let env_done = Arc::clone(self);
        let drop_payload: TaskDonePayload = (env_done, finished_task, done_task, op_id);
        let cleanup: fn(TaskDonePayload) = |(env, flag, deferred, task_op_id)| {
            if std::thread::panicking() {
                env.observe_task_defect(task_op_id, "runtime", "panic");
            }
            flag.store(true, Ordering::Release);
            let _ = env.complete_deferred_now(&deferred, Exit::Success(()));
        };
        drop(self.tasks.runtime().spawn(async move {
            let _complete_guard = effect::effect_drop_guard! {
                value: drop_payload,
                cleanup: cleanup,
            };
            future.await;
        }));
        TrackedTask {
            finished,
            done,
            op_id,
            spawned_at: Instant::now(),
        }
    }

    /// Spawn a background task and register its `TrackedTask` in `REGION_TOKIO` so
    /// `MandrillRuntimeInner::destroy` deterministically joins every task before sealing `PreparedMemory`.
    pub(crate) fn spawn_tracked_task<F>(self: &Arc<Self>, future: F)
    where
        F: Future<Output = ()> + Send + 'static,
    {
        self.spawn_tracked_task_for_op(0, future);
    }

    fn spawn_tracked_task_for_op<F>(self: &Arc<Self>, op_id: u64, future: F)
    where
        F: Future<Output = ()> + Send + 'static,
    {
        let task = self.spawn_tracked_handle_for_op(op_id, future);
        let seq = self.next_tracked_task_seq.fetch_add(1, Ordering::Relaxed);
        self.tracked_tasks.with(|tasks| {
            reap_finished_tracked_tasks(tasks);
            let _ = tasks.insert(seq, task);
        });
    }

    /// Spawn an async operation tracked in `EventRing::inflight` with the active W3C trace context.
    pub(crate) fn spawn_tracked_async_op<F>(
        self: &Arc<Self>,
        op_id: u64,
        subsystem: &'static str,
        label: &'static str,
        resource_id: u64,
        future: F,
    ) -> BridgeResult<()>
    where
        F: core::future::Future<Output = ()> + Send + 'static,
    {
        let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
        self.spawn_tracked_async_op_with_trace(
            crate::event_ring::InFlightMeta {
                op_id,
                subsystem,
                label,
                resource_id,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id,
            },
            future,
        )
    }

    /// Spawn an async operation tracked in `EventRing::inflight` with explicit W3C trace IDs.
    pub(crate) fn spawn_tracked_async_op_with_trace<F>(
        self: &Arc<Self>,
        meta: crate::event_ring::InFlightMeta,
        future: F,
    ) -> BridgeResult<()>
    where
        F: core::future::Future<Output = ()> + Send + 'static,
    {
        if self.is_shutdown_requested() {
            return Err((MandrillStatus::Closed, "runtime shutdown requested"));
        }
        let op_id = meta.op_id;
        let (_, _, _, parent_span_id) = crate::otel::call_trace_quad();
        let guard = InFlightGuard::begin_with_parent(Arc::clone(self), meta, parent_span_id, meta.label);
        let env_mark = Arc::clone(self);
        self.spawn_tracked_task_for_op(op_id, async move {
            let _guard = guard;
            env_mark.event_ring.mark_inflight_running(op_id);
            future.await;
        });
        Ok(())
    }

    /// Remove and return one tracked task handle from `REGION_TOKIO` for deterministic teardown drain.
    fn take_one_tracked_task(&self) -> Option<TrackedTask> {
        self.tracked_tasks.with(|tasks| {
            let key = tasks.entries().first().map(|(k, _)| *k)?;
            tasks.remove(&key).map(|(_, handle)| handle)
        })
    }

    /// Run a typed `Effect` directly on the shared regional `RunFrames` via `effect!`.
    pub(crate) async fn run_framed<A, E>(
        self: &Arc<Self>,
        program: Effect<A, E, Self>,
    ) -> Result<Exit<A, E>, MemoryError>
    where
        A: Send + 'static,
        E: Send + 'static,
    {
        let frames = match self.run_frames.try_clone() {
            Ok(f) => f,
            Err(err) => {
                if matches!(err, MemoryError::NoSlot) {
                    self.observe_run_frames_no_slot("run_frames");
                }
                return Err(err);
            }
        };
        Ok(effect! {
            run_with_frames;
            program: program,
            environment: Arc::clone(self),
            frames: frames,
        }
        .await)
    }

    /// Run a cancellable typed `Effect` on per-op [`OpEnv`] via `run_cancellable_with_frames`.
    pub(crate) async fn run_cancellable_framed<A, E>(
        self: &Arc<Self>,
        op_cancel: Cancellation,
        program: Effect<A, E, OpEnv>,
    ) -> Result<Exit<A, E>, MemoryError>
    where
        A: Send + 'static,
        E: Send + 'static,
    {
        let frames = match self.run_frames.try_clone() {
            Ok(f) => f,
            Err(err) => {
                if matches!(err, MemoryError::NoSlot) {
                    self.observe_run_frames_no_slot("run_frames");
                }
                return Err(err);
            }
        };
        let op_env = Arc::new(OpEnv {
            cancellation: op_cancel,
            inner: Arc::clone(self),
        });
        Ok(effect! {
            run_cancellable_with_frames;
            program: program,
            environment: op_env,
            frames: frames,
        }
        .await)
    }

    /// Run a typed `Effect` on scoped [`OtelOpEnv`] (`HasOtel`) via `run_with_frames`.
    pub(crate) async fn run_otel_framed<A, E>(
        self: &Arc<Self>,
        program: Effect<A, E, OtelOpEnv>,
    ) -> Result<Exit<A, E>, MemoryError>
    where
        A: Send + 'static,
        E: Send + 'static,
    {
        let cancel = self.cancellation.try_clone()?;
        let otel_env = self
            .try_otel_op_env(cancel)
            .ok_or(MemoryError::MissingRuntimeStorage)?;
        let frames = self.run_frames.try_clone()?;
        Ok(effect! {
            run_with_frames;
            program: program,
            environment: Arc::new(otel_env),
            frames: frames,
        }
        .await)
    }

    /// Run a cancellable typed `Effect` on scoped [`OtelOpEnv`] (`HasOtel`) via `run_cancellable_with_frames`.
    pub(crate) async fn run_otel_cancellable_framed<A, E>(
        self: &Arc<Self>,
        op_cancel: Cancellation,
        program: Effect<A, E, OtelOpEnv>,
    ) -> Result<Exit<A, E>, MemoryError>
    where
        A: Send + 'static,
        E: Send + 'static,
    {
        let otel_env = self
            .try_otel_op_env(op_cancel)
            .ok_or(MemoryError::MissingRuntimeStorage)?;
        let frames = self.run_frames.try_clone()?;
        Ok(effect! {
            run_cancellable_with_frames;
            program: program,
            environment: Arc::new(otel_env),
            frames: frames,
        }
        .await)
    }

    /// Run a typed `Effect` synchronously on the runtime's Tokio executor using `run_with_frames`.
    pub(crate) fn block_on_framed<A, E>(
        self: &Arc<Self>,
        program: &Effect<A, E, Self>,
    ) -> Result<Exit<A, E>, MemoryError>
    where
        A: Send + 'static,
        E: Send + 'static,
    {
        let frames = match self.run_frames.try_clone() {
            Ok(f) => f,
            Err(err) => {
                if matches!(err, MemoryError::NoSlot) {
                    self.observe_run_frames_no_slot("run_frames");
                }
                return Err(err);
            }
        };
        Ok(self.block_on_with_frames(program, frames))
    }

    /// Run a typed `Effect` synchronously on the runtime's Tokio executor using caller-owned `RunFrames`.
    pub(crate) fn block_on_with_frames<A, E>(
        self: &Arc<Self>,
        program: &Effect<A, E, Self>,
        frames: RunFrames,
    ) -> Exit<A, E>
    where
        A: Send + 'static,
        E: Send + 'static,
    {
        let env = Arc::clone(self);
        let dispatch = self.dispatch_slot.as_dispatch();
        with_tracing_default(&dispatch, || {
            self.tasks.runtime().block_on(effect! {
                run_with_frames;
                program: program,
                environment: env,
                frames: frames,
            })
        })
    }
}

fn reap_finished_tracked_tasks(tasks: &mut FixedIndex<'static, u64, TrackedTask>) {
    loop {
        let mut done_keys = [0u64; 32];
        let mut done_len = 0usize;
        for (key, handle) in tasks.entries() {
            if handle.is_finished()
                && let Some(slot) = done_keys.get_mut(done_len)
            {
                *slot = *key;
                done_len += 1;
                if done_len == done_keys.len() {
                    break;
                }
            }
        }
        if done_len == 0 {
            break;
        }
        for key in done_keys.iter().take(done_len) {
            let _ = tasks.remove(key);
        }
    }
}

struct PreparedTokioBundle {
    tasks: TokioTasks,
    blocking: TokioBlocking,
    clock: TokioClock,
    prepared_clock: PreparedTokioClock,
    diagnostics: Diagnostics,
    run_frames: RunFrames,
    otel_frames: FramePool<'static>,
    sleep_frames: FramePool<'static>,
    cancellation: Cancellation,
    op_cancel_pool: PreparedCancellationPool,
    op_cancellations: FixedIndex<'static, u64, Cancellation>,
    deadlines: FixedIndex<'static, u64, PreparedTokioDeadline>,
    tracked_tasks: FixedIndex<'static, u64, TrackedTask>,
}

struct RuntimeBuffers {
    err_buf: Buffer<'static>,
    diag_drain_buf: Buffer<'static>,
}

struct RuntimeEnvParts<'a> {
    cfg: &'a MandrillBudgetConfig,
    policy: RuntimePolicy,
    tb: PreparedTokioBundle,
    rayon_cpu: OptionalRayonCpu,
    prepared_console: PreparedConsole,
    logger: Logger,
    tracer: Tracer,
    dispatch_slot: SharedDispatch,
    signal_stop: Cancellation,
    event_ring: EventRing,
    payloads: RegionalByteStore,
}

/// Live native runtime owned across the C-ABI boundary until `mandrill_runtime_destroy`.
pub struct MandrillRuntimeInner {
    pub(crate) config: MandrillBudgetConfig,
    pub(crate) memory: PreparedMemory<'static>,
    pub(crate) regions: Vec<RegionId>,
    pub(crate) env: Arc<MandrillRuntimeEnv>,
    pub(crate) effect_ops: EffectOpsState,
    pub(crate) effect_concurrency: EffectConcurrencyState,
    pub(crate) effect_transport: Arc<EffectTransportState>,
    pub(crate) engines_a: EnginesAState,
    pub(crate) engines_b: EnginesBState,
    pub(crate) memory_pools: MemoryPoolsState,
    pub(crate) test_clocks: PreparedTestClockState,
    pub(crate) server: ServerState,
    pub(crate) web: Arc<WebState>,
    pub(crate) html: Arc<HtmlState>,
    pub(crate) sql: Arc<SqlState>,
    pub(crate) identity: Arc<IdentityState>,
    pub(crate) otel: Arc<OtelState>,
    pub(crate) cms: Arc<CmsState>,
    pub(crate) last_error: MetadataLock<ErrorDetailStore>,
    pub(crate) pending_diag_drain: MetadataLock<(bool, Buffer<'static>)>,
    pub(crate) shutdown_requested: AtomicBool,
}

fn spawn_os_signal_canceller(env: &Arc<MandrillRuntimeEnv>, sleep_frames: FramePool<'static>) {
    install_posix_signal_handlers();
    let Ok(stop) = env.signal_stop.try_clone() else {
        return;
    };
    let env_task = Arc::clone(env);
    let inflight = crate::event_ring::InFlightGuard::begin_actor(
        Arc::clone(env),
        crate::event_ring::InFlightMeta {
            op_id: env.next_actor_op_id(),
            subsystem: "runtime",
            label: "os_signal_canceller",
            resource_id: 0,
            trace_id_hi: 0,
            trace_id_lo: 0,
            span_id: 0,
        },
    );
    let program: Effect<(), (), MandrillRuntimeEnv> = effect_future! {
        once;
        body: move |_cancel| async move {
            let _inflight = inflight;
            while !stop.is_requested() && !env_task.is_shutdown_requested() {
                if OS_SIGNAL_RECEIVED.swap(false, Ordering::AcqRel) {
                    env_task.shutdown_requested.store(true, Ordering::Release);
                    let _ = env_task.cancellation.request();
                    env_task.cancel_all_ops();
                    break;
                }
                let Ok(sleep_cancel) = stop.try_clone() else {
                    break;
                };
                let Ok(sleep_fut) = effect::Clock::sleep(
                    &env_task.clock,
                    Duration::from_millis(50),
                    sleep_cancel,
                    Some(&sleep_frames),
                ) else {
                    break;
                };
                let _ = race_futures(sleep_fut, stop.cancelled()).await;
            }
        },
    };
    let env_exec = Arc::clone(env);
    env.spawn_tracked_task(async move {
        let _ = env_exec.run_framed(program).await;
    });
}

fn prepare_tokio_runtime_owner(
    tokio_workers: usize,
    policy: &RuntimePolicy,
    memory: &PreparedMemory<'static>,
    worker_dispatch: &Dispatch,
) -> BridgeResult<RuntimeOwner> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "Tokio runtime frame reservation failed");
    let start_dispatch = worker_dispatch.clone();
    let mut builder = TokioBuilder::new_multi_thread();
    builder
        .worker_threads(tokio_workers)
        .enable_all()
        .on_thread_start(move || install_worker_dispatch(&start_dispatch))
        .on_thread_stop(clear_worker_dispatch);
    if policy.tokio_max_blocking_threads > 0 {
        builder.max_blocking_threads(policy.tokio_max_blocking_threads);
    }
    if policy.tokio_worker_stack_bytes > 0 {
        builder.thread_stack_size(policy.tokio_worker_stack_bytes);
    }
    if policy.tokio_thread_keep_alive_ms > 0 {
        builder.thread_keep_alive(Duration::from_millis(u64::from(
            policy.tokio_thread_keep_alive_ms,
        )));
    }
    let raw_rt = builder
        .build()
        .map_err(|_| (MandrillStatus::InternalDefect, "failed to build Tokio runtime"))?;
    let rt_pool = memory
        .frames(REGION_TOKIO, 1, Layout::new::<TokioRuntime>())
        .map_err(map_mem)?;
    let rt_res = rt_pool.reserve::<TokioRuntime>().map_err(map_mem)?;
    Ok(RuntimeOwner::Regional(rt_res.initialize_shared(raw_rt)))
}

struct SubsystemAllocators {
    event_ring: RegionAllocator<'static>,
    transport: RegionAllocator<'static>,
    otel: Option<RegionAllocator<'static>>,
    server: Option<RegionAllocator<'static>>,
    web: Option<RegionAllocator<'static>>,
    html: Option<RegionAllocator<'static>>,
    cms: Option<RegionAllocator<'static>>,
    sql: Option<RegionAllocator<'static>>,
    identity: Option<RegionAllocator<'static>>,
}

fn prepare_subsystem_allocators(
    cfg: &MandrillBudgetConfig,
    memory: &PreparedMemory<'static>,
) -> BridgeResult<SubsystemAllocators> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "subsystem allocator binding refused");
    let event_ring = memory.allocator(REGION_EVENT_RING).map_err(map_mem)?;
    let transport = memory.allocator(REGION_EVENT_RING).map_err(map_mem)?;
    let otel = if cfg.otel_bytes > 0 {
        Some(memory.allocator(REGION_OTEL).map_err(map_mem)?)
    } else if cfg.tracing_bytes > 0 {
        Some(memory.allocator(REGION_TRACING).map_err(map_mem)?)
    } else {
        None
    };
    let opt = |bytes: u64, region: RegionId| -> BridgeResult<Option<RegionAllocator<'static>>> {
        if bytes > 0 {
            Ok(Some(memory.allocator(region).map_err(map_mem)?))
        } else {
            Ok(None)
        }
    };
    Ok(SubsystemAllocators {
        event_ring,
        transport,
        otel,
        server: opt(cfg.server_bytes, REGION_SERVER)?,
        web: opt(cfg.web_bytes, REGION_WEB)?,
        html: opt(cfg.html_bytes, REGION_HTML)?,
        cms: opt(cfg.cms_bytes, REGION_CMS)?,
        sql: opt(cfg.sql_bytes, REGION_SQL)?,
        identity: opt(cfg.identity_bytes, REGION_IDENTITY)?,
    })
}

impl MandrillRuntimeInner {
    /// Provision a runtime with default [`RuntimePolicy`].
    pub(crate) fn create(cfg: &MandrillBudgetConfig) -> BridgeResult<Box<Self>> {
        Self::create_with_policy(cfg, RuntimePolicy::default())
    }

    /// Provision `PreparedMemory`, regional Tokio/Rayon providers, `RunFrames`, and `EventRing`
    /// honoring an explicitly validated [`RuntimePolicy`].
    pub(crate) fn create_with_policy(
        cfg: &MandrillBudgetConfig,
        policy: RuntimePolicy,
    ) -> BridgeResult<Box<Self>> {
        let boot_start = Instant::now();
        let demand = compute_foundation_demand_with_policy(cfg, &policy)?;
        let (memory, regions) = prepare_runtime_memory_with_policy(cfg, &policy, &demand)?;
        let ring_shape = EventRingShape::from_config_with_policy(cfg, &policy)?;
        let map_mem = |e: MemoryError| (map_memory_status(e), "runtime regional preparation failed");

        let event_ring =
            EventRing::prepare(&memory, REGION_EVENT_RING, &ring_shape).map_err(map_mem)?;
        let err_buf = memory
            .buffer(REGION_EVENT_RING, Bytes::new(ring_shape.error_detail_bytes))
            .map_err(map_mem)?;
        let diag_drain_buf = memory
            .buffer(REGION_EVENT_RING, Bytes::new(ring_shape.diag_drain_bytes))
            .map_err(map_mem)?;
        let prepared_console = PreparedConsole::prepare(
            &memory,
            REGION_EVENT_RING,
            NonZeroUsize::MIN,
            Bytes::new(ring_shape.error_detail_bytes),
        )
        .map_err(map_mem)?;
        let payloads = RegionalByteStore::prepare(
            memory.allocator(REGION_EVENT_RING).map_err(map_mem)?,
            ring_shape.payload_slots,
        )
        .map_err(map_mem)?;

        let dispatch_slot = SharedDispatch::new();
        let worker_dispatch = dispatch_slot.as_dispatch();
        let tokio_bundle =
            Self::prepare_tokio_providers(cfg, &ring_shape, &policy, &memory, &worker_dispatch)?;
        let rayon_cpu = OptionalRayonCpu(Self::prepare_rayon_cpu(
            cfg,
            &policy,
            &memory,
            &tokio_bundle.diagnostics,
            &worker_dispatch,
        )?);
        let (logger, tracer, tracing_foundation) = prepare_tracing_foundation(
            &memory,
            cfg.otel_bytes,
            cfg.tracing_bytes,
            cfg.tokio_task_admission,
            &tokio_bundle.diagnostics,
            &dispatch_slot,
        )?;
        let signal_stop = Cancellation::try_new().map_err(map_mem)?;
        let sleep_frames = tokio_bundle
            .sleep_frames
            .try_clone()
            .map_err(map_mem)?;
        let env = Self::build_runtime_env(RuntimeEnvParts {
            cfg,
            policy,
            tb: tokio_bundle,
            rayon_cpu,
            prepared_console,
            logger,
            tracer,
            dispatch_slot: dispatch_slot.clone(),
            signal_stop,
            event_ring,
            payloads,
        });
        if env.policy.install_os_signal_cancel {
            spawn_os_signal_canceller(&env, sleep_frames);
        } else {
            drop(sleep_frames);
        }
        let rt = Self::assemble_subsystems(
            cfg,
            memory,
            regions,
            env,
            RuntimeBuffers {
                err_buf,
                diag_drain_buf,
            },
            tracing_foundation,
            dispatch_slot,
        )?;
        rt.emit_boot_telemetry(boot_start);
        Ok(rt)
    }

    fn emit_boot_telemetry(&self, boot_start: Instant) {
        let dur_ms = u64::try_from(boot_start.elapsed().as_millis()).unwrap_or(u64::MAX);
        let committed_mb =
            u64::try_from(self.memory.report().committed.get() / (1024 * 1024)).unwrap_or(u64::MAX);
        let regions_count = self.regions.len();
        let instance_id = self.env.runtime_instance_id;
        let tokio_workers = self.config.tokio_workers;
        let rayon_workers = self.config.rayon_workers;
        let ring_cap = self.config.event_ring_capacity;
        self.env.otel_emit_borrowed(
            LogLevel::Info,
            "mandrill_runtime::runtime",
            "runtime.boot.completed",
            &[
                ("instance", SinkFieldValue::I64(u64_to_i64_sat(instance_id))),
                ("regions", SinkFieldValue::I64(usize_to_i64_sat(regions_count))),
                (
                    "committed_mb",
                    SinkFieldValue::I64(u64_to_i64_sat(committed_mb)),
                ),
                ("tokio_workers", SinkFieldValue::I64(i64::from(tokio_workers))),
                ("rayon_workers", SinkFieldValue::I64(i64::from(rayon_workers))),
                ("ring_cap", SinkFieldValue::I64(i64::from(ring_cap))),
                ("dur_ms", SinkFieldValue::I64(u64_to_i64_sat(dur_ms))),
            ],
        );
    }

    fn build_runtime_env(parts: RuntimeEnvParts<'_>) -> Arc<MandrillRuntimeEnv> {
        let RuntimeEnvParts {
            cfg,
            policy,
            tb,
            rayon_cpu,
            prepared_console,
            logger,
            tracer,
            dispatch_slot,
            signal_stop,
            event_ring,
            payloads,
        } = parts;
        let metric_cap = usize::try_from(cfg.diagnostic_capacity)
            .ok()
            .and_then(NonZeroUsize::new)
            .map_or(MetricCapacity::Unbounded, MetricCapacity::Bounded);
        let instance_id = NEXT_RUNTIME_INSTANCE_ID.fetch_add(1, Ordering::Relaxed) & 0xFFFF_FFFF;
        let runtime_instance_id = if instance_id == 0 { 1 } else { instance_id };
        Arc::new(MandrillRuntimeEnv {
            cancellation: tb.cancellation,
            tasks: tb.tasks,
            blocking: tb.blocking,
            clock: tb.clock,
            prepared_clock: tb.prepared_clock,
            wall_clock: RuntimeWallClock::new(),
            rayon_cpu,
            console: StandardConsole,
            prepared_console,
            policy,
            op_cancel_pool: tb.op_cancel_pool,
            op_cancellations: MetadataLock::new(tb.op_cancellations),
            deadlines: MetadataLock::new(tb.deadlines),
            next_deadline_seq: AtomicU64::new(1),
            next_actor_seq: AtomicU64::new(1),
            runtime_instance_id,
            logger,
            tracer,
            dispatch_slot,
            otel_backend: MetadataLock::new(None),
            otel_tracer: MetadataLock::new(None),
            otel_metrics: MetadataLock::new(None),
            rayon_diagnostics: Arc::new(crate::rayon_ops::RayonDiagnosticCounters::new()),
            metrics: MemoryMetricRecorder::new(metric_cap),
            config_source: EnvConfigSource,
            diagnostics: tb.diagnostics,
            event_ring,
            payloads,
            run_frames: tb.run_frames,
            otel_frames: tb.otel_frames,
            shutdown_requested: AtomicBool::new(false),
            signal_stop,
            tracked_tasks: MetadataLock::new(tb.tracked_tasks),
            next_tracked_task_seq: AtomicU64::new(1),
        })
    }

    fn assemble_subsystems(
        cfg: &MandrillBudgetConfig,
        memory: PreparedMemory<'static>,
        regions: Vec<RegionId>,
        env: Arc<MandrillRuntimeEnv>,
        buffers: RuntimeBuffers,
        tracing_foundation: Option<crate::otel::TracingFoundation>,
        dispatch_slot: SharedDispatch,
    ) -> BridgeResult<Box<Self>> {
        let allocs = prepare_subsystem_allocators(cfg, &memory)?;
        let effect_transport = Arc::new(EffectTransportState::new(
            Arc::clone(&env),
            allocs.transport,
            allocs.otel,
        ));
        let otel = Arc::new(OtelState::prepare(
            &memory,
            crate::otel::OtelPrepareArgs {
                env: Arc::clone(&env),
                effect_transport: Arc::clone(&effect_transport),
                otel_bytes: cfg.otel_bytes,
                tracing_bytes: cfg.tracing_bytes,
                diagnostic_capacity: cfg.diagnostic_capacity,
                foundation: tracing_foundation,
                dispatch_slot,
            },
        )?);
        let server = ServerState::new(Arc::clone(&env), allocs.server, Arc::clone(&otel));
        let web = Arc::new(WebState::new(Arc::clone(&env), allocs.web));
        let html = Arc::new(HtmlState::new(Arc::clone(&env), allocs.html));
        let sql = Arc::new(SqlState::new(Arc::clone(&env), allocs.sql));
        let identity = Arc::new(IdentityState::new(Arc::clone(&env), allocs.identity));
        let cms = Arc::new(CmsState::new(
            Arc::clone(&env),
            Arc::clone(&html),
            cfg.cms_bytes,
            allocs.cms,
        ));
        let web_hooks: Arc<dyn crate::http::WebRequestHooks> = web.clone();
        server.set_web_hooks(web_hooks);
        let html_writer: Arc<dyn crate::web::HtmlTextWriter> = html.clone();
        web.set_html_writer(html_writer);
        let ops_alloc = crate::memory::clone_region_alloc(
            &allocs.event_ring,
            "effect_ops allocator clone refused",
        )?;
        let conc_alloc = crate::memory::clone_region_alloc(
            &allocs.event_ring,
            "effect_concurrency allocator clone refused",
        )?;
        let engines_a_alloc = crate::memory::clone_region_alloc(
            &allocs.event_ring,
            "engines_a allocator clone refused",
        )?;
        let pools_alloc = crate::memory::clone_region_alloc(
            &allocs.event_ring,
            "memory_pools allocator clone refused",
        )?;
        let handle_cap = env.handle_capacity();
        Ok(Box::new(Self {
            config: *cfg,
            memory,
            regions,
            effect_ops: EffectOpsState::new(Arc::clone(&env), ops_alloc, handle_cap)?,
            effect_concurrency: EffectConcurrencyState::new(conc_alloc, handle_cap),
            effect_transport,
            engines_a: EnginesAState::new(engines_a_alloc),
            engines_b: EnginesBState::new(Arc::clone(&env), allocs.event_ring),
            memory_pools: MemoryPoolsState::new(Arc::clone(&env), pools_alloc, handle_cap),
            env,
            test_clocks: PreparedTestClockState::new(),
            server,
            web,
            html,
            sql,
            identity,
            otel,
            cms,
            last_error: MetadataLock::new(ErrorDetailStore::new(buffers.err_buf)),
            pending_diag_drain: MetadataLock::new((false, buffers.diag_drain_buf)),
            shutdown_requested: AtomicBool::new(false),
        }))
    }

    fn prepare_tokio_providers(
        cfg: &MandrillBudgetConfig,
        ring: &EventRingShape,
        policy: &RuntimePolicy,
        memory: &PreparedMemory<'static>,
        worker_dispatch: &Dispatch,
    ) -> BridgeResult<PreparedTokioBundle> {
        let map_mem = |e: MemoryError| (map_memory_status(e), "Tokio regional preparation failed");
        let tokio_workers = usize::try_from(cfg.tokio_workers)
            .map_err(|_| (MandrillStatus::InvalidConfig, "tokio_workers overflow"))?;
        let task_adm_cap = usize::try_from(cfg.tokio_task_admission)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, "tokio_task_admission must be > 0"))?;
        let block_adm_cap = usize::try_from(cfg.tokio_blocking_admission)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, "tokio_blocking_admission must be > 0"))?;
        let timers = usize::try_from(cfg.tokio_timers)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, "tokio_timers must be > 0"))?;
        let diag_cap = usize::try_from(cfg.diagnostic_capacity)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, "diagnostic_capacity must be > 0"))?;

        let rt_owner = prepare_tokio_runtime_owner(tokio_workers, policy, memory, worker_dispatch)?;

        let task_admission = ProviderAdmission::prepare(
            memory,
            REGION_TOKIO,
            AdmissionCapacity::Bounded(task_adm_cap),
            policy.provider_drain_observers,
        )
        .map_err(map_mem)?;
        let blocking_admission = ProviderAdmission::prepare(
            memory,
            REGION_TOKIO,
            AdmissionCapacity::Bounded(block_adm_cap),
            policy.provider_drain_observers,
        )
        .map_err(map_mem)?;
        let diagnostics = Diagnostics::new(
            DiagnosticCapacity::Bounded(diag_cap),
            policy.diagnostic_overflow,
        );
        let tasks =
            TokioTasks::with_admission(rt_owner.try_clone().map_err(map_mem)?, task_admission)
                .map_err(|_| (MandrillStatus::InvalidConfig, "TokioTasks rejected runtime"))?;
        let blocking = TokioBlocking::with_admission(
            rt_owner.try_clone().map_err(map_mem)?,
            blocking_admission,
            diagnostics.clone(),
        );
        let clock = TokioClock::new(rt_owner.try_clone().map_err(map_mem)?);
        let prepared_clock =
            TokioClock::prepare(rt_owner, memory, REGION_TOKIO, timers).map_err(map_mem)?;

        let (run_frames, otel_frames, sleep_frames, cancellation) =
            Self::prepare_run_frames(memory, task_adm_cap, policy)?;
        let op_cancel_pool = PreparedCancellationPool::prepare(
            memory,
            REGION_TOKIO,
            ring.inflight_capacity,
            policy.effective_op_cancel_listeners(),
        )
        .map_err(map_mem)?;
        let op_cancellations =
            FixedIndex::prepare(memory.allocator(REGION_TOKIO).map_err(map_mem)?, ring.inflight_capacity)
                .map_err(map_mem)?;
        let deadlines =
            FixedIndex::prepare(memory.allocator(REGION_TOKIO).map_err(map_mem)?, timers.get())
                .map_err(map_mem)?;
        let tracked_tasks = FixedIndex::prepare(
            memory.allocator(REGION_TOKIO).map_err(map_mem)?,
            ring.tracked_task_capacity,
        )
        .map_err(map_mem)?;

        Ok(PreparedTokioBundle {
            tasks,
            blocking,
            clock,
            prepared_clock,
            diagnostics,
            run_frames,
            otel_frames,
            sleep_frames,
            cancellation,
            op_cancel_pool,
            op_cancellations,
            deadlines,
            tracked_tasks,
        })
    }

    fn prepare_run_frames(
        memory: &PreparedMemory<'static>,
        task_adm_cap: NonZeroUsize,
        policy: &RuntimePolicy,
    ) -> BridgeResult<(RunFrames, FramePool<'static>, FramePool<'static>, Cancellation)> {
        let map_mem = |e: MemoryError| (map_memory_status(e), "Tokio RunFrames preparation failed");
        let work_layout = run_frames_work_layout().map_err(map_mem)?;
        let groups = NonZeroUsize::new(policy.effective_child_groups(task_adm_cap.get()))
            .unwrap_or(NonZeroUsize::MIN);
        let work_frames = run_frames_work_count(task_adm_cap.get())?;
        let work_pool = memory
            .frames(REGION_TOKIO, work_frames, work_layout)
            .map_err(map_mem)?;
        let otel_frames = work_pool.try_clone().map_err(map_mem)?;
        let sleep_frames = work_pool.try_clone().map_err(map_mem)?;
        let run_frames = RunFrames::new(
            work_pool,
            memory
                .frames(REGION_TOKIO, task_adm_cap.get(), work_layout)
                .map_err(map_mem)?,
        )
        .and_then(|rf| {
            rf.with_cancellation(
                memory,
                REGION_TOKIO,
                task_adm_cap.get(),
                policy.run_frames_cancellation_listeners,
            )
        })
        .and_then(|rf| {
            rf.with_child_cancellation_groups(
                memory,
                REGION_TOKIO,
                task_adm_cap.get(),
                policy.run_frames_cancellation_listeners,
                groups,
                task_adm_cap,
            )
        })
        .map_err(map_mem)?;
        let cancellation = run_frames.reserve_cancellation().map_err(map_mem)?;
        Ok((run_frames, otel_frames, sleep_frames, cancellation))
    }

    fn prepare_rayon_cpu(
        cfg: &MandrillBudgetConfig,
        policy: &RuntimePolicy,
        memory: &PreparedMemory<'static>,
        diagnostics: &Diagnostics,
        worker_dispatch: &Dispatch,
    ) -> BridgeResult<Option<RayonCpu>> {
        if cfg.rayon_workers == 0 {
            return Ok(None);
        }
        let map_mem = |e: MemoryError| (map_memory_status(e), "Rayon regional preparation failed");
        let workers = usize::try_from(cfg.rayon_workers)
            .map_err(|_| (MandrillStatus::InvalidConfig, "rayon_workers overflow"))?;
        let adm = usize::try_from(cfg.rayon_admission)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, "rayon_admission must be > 0"))?;
        let start_dispatch = worker_dispatch.clone();
        let rayon_adm = ProviderAdmission::prepare(
            memory,
            REGION_RAYON,
            AdmissionCapacity::Bounded(adm),
            policy.provider_drain_observers,
        )
        .map_err(map_mem)?;
        let mut builder = RayonPoolBuilder::new()
            .num_threads(workers)
            .start_handler(move |_| install_worker_dispatch(&start_dispatch))
            .exit_handler(|_| clear_worker_dispatch());
        if policy.rayon_stack_bytes > 0 {
            builder = builder.stack_size(policy.rayon_stack_bytes);
        }
        if !policy.rayon_thread_name_prefix.is_empty() {
            let prefix = policy.rayon_thread_name_prefix.clone();
            builder = builder.thread_name(move |idx| format!("{prefix}-{idx}"));
        }
        let raw_pool = builder
            .build()
            .map_err(|_| (MandrillStatus::InternalDefect, "failed to build Rayon pool"))?;
        let pool_frames = memory
            .frames(REGION_RAYON, 1, Layout::new::<RayonThreadPool>())
            .map_err(map_mem)?;
        let pool_res = pool_frames.reserve::<RayonThreadPool>().map_err(map_mem)?;
        let cpu = RayonCpu::with_prepared_pool(
            pool_res.initialize_shared(raw_pool),
            rayon_adm,
            diagnostics.clone(),
        );
        Ok(Some(cpu))
    }

    /// Record the latest diagnostic detail in `REGION_EVENT_RING`, inheriting active W3C trace IDs.
    pub(crate) fn record_error(
        &self,
        subsystem: MandrillSubsystem,
        status: MandrillStatus,
        trace_id_hi: u64,
        trace_id_lo: u64,
        span_id: u64,
        msg: &str,
    ) {
        let (q_hi, q_lo, q_sid, q_parent_sid) = crate::otel::call_trace_quad();
        let (hi, lo, sid, parent_sid) = if trace_id_hi == 0 && trace_id_lo == 0 && span_id == 0 {
            (q_hi, q_lo, q_sid, q_parent_sid)
        } else {
            let inherited_parent = if q_hi == trace_id_hi && q_lo == trace_id_lo {
                q_parent_sid
            } else {
                0
            };
            (trace_id_hi, trace_id_lo, span_id, inherited_parent)
        };
        self.last_error.with(|store| {
            store.record(subsystem, status, (hi, lo, sid, parent_sid), msg);
        });
        if matches!(subsystem, MandrillSubsystem::EffectCore) {
            if msg.starts_with("cron ")
                && (msg.contains("budget") || msg.contains("DST") || msg.contains("missed"))
            {
                self.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect::cron",
                    "cron.run_missed",
                    &[
                        ("status", SinkFieldValue::Str(status_name(status))),
                        ("reason", SinkFieldValue::Str(msg)),
                    ],
                );
            } else if msg.contains("SchemaBinary")
                || msg.contains("schema")
                || msg.contains("JSON")
                || msg.contains("NDJSON")
                || msg.contains("binary")
                || msg.contains("frame")
            {
                self.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect::schema",
                    "schema.decode.failed",
                    &[
                        ("status", SinkFieldValue::Str(status_name(status))),
                        ("reason", SinkFieldValue::Str(msg)),
                    ],
                );
            }
        }
    }

    /// Return the 64-bit `parent_span_id` captured for the most recent diagnostic error detail.
    #[must_use]
    pub(crate) fn last_error_parent_span_id(&self) -> u64 {
        self.last_error.with(|store| store.parent_span_id)
    }

    /// Snapshot the most recent diagnostic error detail.
    #[must_use]
    pub(crate) fn last_error_detail(&self) -> MandrillErrorDetail {
        self.last_error.with(|store| store.as_detail())
    }

    /// Spawn a tracked async driver on `TokioTasks`'s runtime.
    pub(crate) fn spawn_tracked_driver<F>(
        &self,
        op_id: u64,
        subsystem: &'static str,
        label: &'static str,
        resource_id: u64,
        driver: impl FnOnce(Arc<MandrillRuntimeEnv>) -> F + Send + 'static,
    ) -> BridgeResult<()>
    where
        F: std::future::Future<Output = ()> + Send + 'static,
    {
        if self.shutdown_requested.load(Ordering::Acquire) {
            return Err((MandrillStatus::Closed, "runtime shutdown requested"));
        }
        let env = Arc::clone(&self.env);
        self.env
            .spawn_tracked_async_op(op_id, subsystem, label, resource_id, async move {
                driver(env).await;
            })
    }

    /// Reserve per-op cancellation and spawn a tracked async driver with atomic error rollback.
    pub(crate) fn spawn_cancellable_driver<F>(
        &self,
        op_id: u64,
        subsystem: &'static str,
        label: &'static str,
        resource_id: u64,
        driver: impl FnOnce(Arc<MandrillRuntimeEnv>, Cancellation) -> F + Send + 'static,
    ) -> BridgeResult<()>
    where
        F: std::future::Future<Output = ()> + Send + 'static,
    {
        let op_cancel = self.env.register_op_cancellation(op_id)?;
        let res = self.spawn_tracked_driver(op_id, subsystem, label, resource_id, move |env| {
            driver(env, op_cancel)
        });
        if res.is_err() {
            self.env.unregister_op_cancellation(op_id);
        }
        res
    }

    /// Submit a framed `Effect` to run asynchronously on `TokioTasks` and track it in `EventRing`.
    pub(crate) fn spawn_tracked_effect<E>(
        &self,
        op_id: u64,
        subsystem: &'static str,
        label: &'static str,
        resource_id: u64,
        program: Effect<(), E, MandrillRuntimeEnv>,
    ) -> BridgeResult<()>
    where
        E: Send + 'static,
    {
        self.spawn_tracked_driver(op_id, subsystem, label, resource_id, move |env| async move {
            match env.run_framed(program).await {
                Ok(Exit::Die(_)) => env.observe_task_defect(op_id, subsystem, "die"),
                Ok(Exit::FinalizationFailed(_)) => {
                    env.observe_task_defect(op_id, subsystem, "finalization_failed");
                }
                _ => {}
            }
        })
    }

    /// Enqueue a `PingComplete` event via unified `EventRing::push_effect` on `MandrillRuntimeEnv`.
    pub(crate) fn submit_ping(&self, op_id: u64, aux_id: u64) -> BridgeResult<()> {
        let (trace_id_hi, trace_id_lo, _) = crate::otel::call_trace_triplet();
        let event = MandrillEvent {
            kind: MandrillEventKind::PingComplete as u32,
            status: MandrillStatus::Ok.as_i32(),
            op_id,
            aux_id,
            trace_id_hi,
            trace_id_lo,
            ..MandrillEvent::empty()
        };
        let eff = EventRing::push_effect(event);
        self.spawn_tracked_effect(op_id, "runtime", "ping", 0, eff)
    }

    /// Pull up to `out.len()` events from `EventRing`, waiting at most `timeout_ms`
    /// through framed `Effect` execution.
    pub(crate) fn wait_batch(
        &self,
        out: &mut [MandrillEvent],
        timeout_ms: u32,
    ) -> BridgeResult<usize> {
        if out.is_empty() {
            return Ok(0);
        }
        let eff = EventRing::wait_batch_effect(timeout_ms);
        let first_ev = match self
            .env
            .block_on_framed(&eff)
            .map_err(|e| (map_memory_status(e), "wait_batch frame reservation refused"))?
        {
            Exit::Success(ev) => ev,
            Exit::Fail(err) => return Err(err),
            Exit::Interrupted => {
                return Err((MandrillStatus::Cancelled, "event ring wait interrupted"));
            }
            Exit::Die(d) => {
                self.env.observe_task_defect(0, "event_ring", "die");
                return Err((
                    d.memory_error()
                        .map_or(MandrillStatus::InternalDefect, map_memory_status),
                    "event ring wait defect",
                ));
            }
            Exit::FinalizationFailed(_) => {
                self.env
                    .observe_task_defect(0, "event_ring", "finalization_failed");
                return Err((MandrillStatus::InternalDefect, "event ring wait defect"));
            }
        };
        let count = self
            .env
            .event_ring
            .finish_wait_batch_observed(&self.env, first_ev, out)?;
        for ev in out.iter().take(count) {
            if ev.op_id != 0
                && ev.kind != MandrillEventKind::CmsCapabilityCall as u32
                && ev.kind != MandrillEventKind::OtelExportRequest as u32
            {
                self.env.unregister_op_cancellation(ev.op_id);
            }
        }
        Ok(count)
    }

    /// Request cooperative runtime shutdown and enqueue `LifespanShutdown` on `EventRing`
    /// via framed `EventRing::push_effect`.
    pub(crate) fn request_shutdown(&self) -> BridgeResult<()> {
        let start = Instant::now();
        let first = !self.shutdown_requested.swap(true, Ordering::AcqRel);
        self.env.shutdown_requested.store(true, Ordering::Release);
        let _ = self.env.cancellation.request();
        let cancelled_ops = self.env.cancel_all_ops_counted();
        let _ = self.env.signal_stop.request();
        if first {
            let dur_ms = u64::try_from(start.elapsed().as_millis()).unwrap_or(u64::MAX);
            self.env.otel_emit_borrowed(
                LogLevel::Info,
                "mandrill_runtime::runtime",
                "runtime.shutdown.completed",
                &[
                    ("trigger", SinkFieldValue::Str("request_shutdown")),
                    ("dur_ms", SinkFieldValue::I64(u64_to_i64_sat(dur_ms))),
                    (
                        "cancelled_ops",
                        SinkFieldValue::I64(usize_to_i64_sat(cancelled_ops)),
                    ),
                    ("hung_tasks", SinkFieldValue::I64(0)),
                ],
            );
            let (trace_id_hi, trace_id_lo, _) = crate::otel::call_trace_triplet();
            let event = MandrillEvent {
                kind: MandrillEventKind::LifespanShutdown as u32,
                status: MandrillStatus::Ok.as_i32(),
                trace_id_hi,
                trace_id_lo,
                ..MandrillEvent::empty()
            };
            let eff = EventRing::push_effect(event);
            let exit = self.env.block_on_framed(&eff).map_err(|e| {
                (
                    map_memory_status(e),
                    "failed to reserve frames for LifespanShutdown",
                )
            })?;
            match exit {
                Exit::Success(()) => {}
                Exit::Fail(QueueError::Shutdown) => {
                    return Err((
                        MandrillStatus::Closed,
                        "failed to enqueue LifespanShutdown event",
                    ));
                }
                Exit::Interrupted => {
                    return Err((
                        MandrillStatus::Cancelled,
                        "failed to enqueue LifespanShutdown event",
                    ));
                }
                Exit::Die(defect) => {
                    let st = defect
                        .memory_error()
                        .map_or(MandrillStatus::InternalDefect, map_memory_status);
                    return Err((st, "failed to enqueue LifespanShutdown event"));
                }
                Exit::FinalizationFailed(_) => {
                    return Err((
                        MandrillStatus::InternalDefect,
                        "failed to enqueue LifespanShutdown event",
                    ));
                }
            }
        }
        Ok(())
    }

    /// Aggregate exact regional memory stats + `ProgramAllocator` + AWS-LC counters.
    #[must_use]
    pub(crate) fn memory_stats(&self) -> MandrillMemoryStats {
        let report = self.memory.report();
        let mut active_payload: u64 = 0;
        let mut active_backing: u64 = 0;
        let mut active_allocs: u64 = 0;
        let mut rejected_allocs: u64 = 0;
        for &region in &self.regions {
            if let Ok(u) = self.memory.usage(region) {
                active_payload = active_payload
                    .saturating_add(u64::try_from(u.active_payload.get()).unwrap_or(u64::MAX));
                active_backing = active_backing
                    .saturating_add(u64::try_from(u.active_backing.get()).unwrap_or(u64::MAX));
                active_allocs = active_allocs
                    .saturating_add(u64::try_from(u.active_allocations).unwrap_or(u64::MAX));
                rejected_allocs = rejected_allocs
                    .saturating_add(u64::try_from(u.rejected_allocations).unwrap_or(u64::MAX));
            }
        }
        let prog = program_allocator_usage();
        MandrillMemoryStats {
            root_committed_bytes: u64::try_from(report.committed.get()).unwrap_or(u64::MAX),
            active_payload_bytes: active_payload,
            active_backing_bytes: active_backing,
            active_allocations: active_allocs,
            rejected_allocations: rejected_allocs,
            program_live_payload_bytes: u64::try_from(prog.live_payload.get()).unwrap_or(u64::MAX),
            aws_lc_allocation_calls: aws_lc_allocation_calls(),
        }
    }

    /// Snapshot per-region usage for canonical partition index `0..=11`.
    pub(crate) fn region_usage(&self, region_idx: u32) -> BridgeResult<MandrillRegionUsage> {
        if region_idx == MANDRILL_REGION_PROCESS {
            return process_region_usage()
                .map(memory_usage_to_abi)
                .ok_or((MandrillStatus::NotFound, "process region not activated"));
        }
        let region = runtime_region_from_index(region_idx)
            .ok_or((MandrillStatus::NotFound, "unknown region index"))?;
        let usage = self
            .memory
            .usage(region)
            .map_err(|_| (MandrillStatus::NotFound, "region not enabled in runtime"))?;
        crate::memory::observe_region_usage(&self.env, crate::memory::region_label(region_idx), usage);
        Ok(memory_usage_to_abi(usage))
    }

    /// Snapshot full startup layout accounting from `PreparedMemory::report()`.
    #[must_use]
    pub(crate) const fn memory_report_full(&self) -> MandrillMemoryReportFull {
        memory_report_to_abi(self.memory.report())
    }

    /// Snapshot live `RunFrames` work/cleanup/cancellation pool counters.
    #[must_use]
    pub(crate) fn run_frames_usage(&self) -> MandrillRunFramesUsage {
        run_frames_usage_to_abi(self.env.run_frames.usage())
    }

    /// Snapshot process-wide `ProgramAllocatorUsage` counters.
    #[must_use]
    pub(crate) fn program_allocator_usage_abi() -> MandrillProgramAllocatorUsage {
        program_allocator_usage_to_abi(program_allocator_usage())
    }

    /// Losslessly drain `Diagnostics` into newline-delimited UTF-8 for two-phase FFI sizing,
    /// retaining pending bytes inside `REGION_EVENT_RING`.
    pub(crate) fn drain_diagnostics_bytes(&self, out_cap: usize) -> Vec<u8> {
        self.pending_diag_drain.with(|(has_pending, buf)| {
            if *has_pending {
                let bytes = buf.as_slice().to_vec();
                if out_cap >= bytes.len() {
                    buf.clear();
                    *has_pending = false;
                }
                return bytes;
            }
            buf.clear();
            let entries = self.env.diagnostics.drain();
            let mut overflow: Option<Vec<u8>> = None;
            for defect in entries {
                let msg = defect.message().as_bytes();
                let needed = buf.len().saturating_add(msg.len()).saturating_add(1);
                if overflow.is_none() && needed <= buf.capacity().get() {
                    let _ = buf.extend_from_slice(msg);
                    let _ = buf.extend_from_slice(b"\n");
                } else {
                    let extra = overflow.get_or_insert_with(|| buf.as_slice().to_vec());
                    extra.extend_from_slice(msg);
                    extra.push(b'\n');
                }
            }
            if let Some(bytes) = overflow {
                if out_cap < bytes.len() {
                    buf.clear();
                    let cap = buf.capacity().get().min(bytes.len());
                    if let Some(prefix) = bytes.get(..cap) {
                        let _ = buf.extend_from_slice(prefix);
                        *has_pending = true;
                    }
                }
                return bytes;
            }
            let bytes = buf.as_slice().to_vec();
            if out_cap < bytes.len() {
                *has_pending = true;
            } else {
                buf.clear();
            }
            bytes
        })
    }

    /// Execute a framed `Effect<A, MandrillStatus, MandrillRuntimeEnv>` synchronously.
    pub(crate) fn run_sync_effect<A: Send + 'static>(
        &self,
        program: &Effect<A, MandrillStatus, MandrillRuntimeEnv>,
        label: &'static str,
    ) -> BridgeResult<A> {
        let exit = self
            .env
            .block_on_framed(program)
            .map_err(|e| (map_memory_status(e), label))?;
        match exit {
            Exit::Success(val) => Ok(val),
            Exit::Fail(st) => Err((st, label)),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, label)),
            Exit::Die(_) => {
                self.env.observe_task_defect(0, "runtime", "die");
                Err((MandrillStatus::InternalDefect, label))
            }
            Exit::FinalizationFailed(_) => {
                self.env
                    .observe_task_defect(0, "runtime", "finalization_failed");
                Err((MandrillStatus::InternalDefect, label))
            }
        }
    }

    fn audit_sealed_regions(
        sealed: &effect::memory::Memory<'static>,
        regions: &[RegionId],
        unsettled_payloads: u64,
    ) -> MandrillShutdownReport {
        let mut leaked_bytes: u64 = 0;
        let mut unsettled_allocs: u64 = unsettled_payloads;
        let mut audited: u32 = 0;
        for &region in regions {
            if let Ok(u) = sealed.usage(region) {
                audited = audited.saturating_add(1);
                leaked_bytes = leaked_bytes
                    .saturating_add(u64::try_from(u.active_backing.get()).unwrap_or(u64::MAX));
                unsettled_allocs = unsettled_allocs
                    .saturating_add(u64::try_from(u.active_allocations).unwrap_or(u64::MAX));
            }
        }
        let status = if leaked_bytes == 0 && unsettled_allocs == 0 {
            MandrillStatus::Ok
        } else {
            MandrillStatus::InternalDefect
        };
        MandrillShutdownReport {
            leaked_bytes,
            unsettled_handles: unsettled_allocs,
            audited_partitions: audited,
            status: status.as_i32(),
        }
    }

    async fn join_tracked_or_warn_hung(
        env: &Arc<MandrillRuntimeEnv>,
        handle: TrackedTask,
        abort_wait: Duration,
        hung_counter: &AtomicU64,
    ) {
        handle.join_bounded(env, abort_wait).await;
        if !handle.is_finished() {
            hung_counter.fetch_add(1, Ordering::Relaxed);
            let op_id = handle.op_id;
            let age_ms = handle.age_ms();
            env.otel_emit_borrowed(
                LogLevel::Warn,
                "mandrill_runtime::runtime",
                "runtime.shutdown.task_hung",
                &[
                    ("op_id", SinkFieldValue::U64(op_id)),
                    ("age_ms", SinkFieldValue::I64(u64_to_i64_sat(age_ms))),
                    ("cancel_requested", SinkFieldValue::Bool(true)),
                ],
            );
        }
    }

    fn drain_tasks_and_providers(&self) -> u64 {
        let abort_wait = Duration::from_millis(u64::from(self.env.policy.teardown_task_abort_ms));
        let drain_limit =
            Duration::from_millis(u64::from(self.env.policy.teardown_drain_timeout_ms));
        let task_drain = self.env.tasks.stop().ok();
        let blocking_drain = self.env.blocking.stop().ok();
        let rayon_drain = self.env.rayon_cpu.as_ref().and_then(|r| r.stop().ok());
        let env = Arc::clone(&self.env);
        let hung_counter = Arc::new(AtomicU64::new(0));
        let hung_in_task = Arc::clone(&hung_counter);
        let run_drain = async move {
            while let Some(handle) = env.take_one_tracked_task() {
                Self::join_tracked_or_warn_hung(&env, handle, abort_wait, &hung_in_task).await;
            }
            for drain in [task_drain, blocking_drain, rayon_drain].into_iter().flatten() {
                if let Ok(c) = Cancellation::try_new() {
                    let _ = timeout_on_clock(&env.prepared_clock, drain_limit, c, drain.wait()).await;
                }
            }
            while let Some(handle) = env.take_one_tracked_task() {
                Self::join_tracked_or_warn_hung(&env, handle, abort_wait, &hung_in_task).await;
            }
        };
        if let Ok(frames) = self.env.run_frames.try_clone() {
            let eff: Effect<(), (), MandrillRuntimeEnv> = effect_future! {
                once;
                body: move |_cancel| run_drain,
            };
            let _ = self.env.block_on_with_frames(&eff, frames);
        } else {
            self.env.tasks.runtime().block_on(run_drain);
        }
        hung_counter.load(Ordering::Acquire)
    }

    fn emit_pre_close_shutdown_telemetry(&self, shutdown_start: Instant, cancelled_ops: usize) {
        let orphaned_tasks = self.env.event_ring.inflight_len();
        if orphaned_tasks > 0 {
            self.env.event_ring.observe_orphans(&self.env, orphaned_tasks);
        }
        let mut active_bytes: u64 = 0;
        let mut peak_bytes: u64 = 0;
        let mut cap_bytes: u64 = 0;
        let mut leaked_handles: u64 =
            u64::try_from(self.env.payloads.active_count()).unwrap_or(u64::MAX);
        for &region in &self.regions {
            if let Ok(u) = self.memory.usage(region) {
                active_bytes = active_bytes
                    .saturating_add(u64::try_from(u.active_backing.get()).unwrap_or(u64::MAX));
                peak_bytes = peak_bytes
                    .saturating_add(u64::try_from(u.high_water_backing.get()).unwrap_or(u64::MAX));
                cap_bytes = cap_bytes
                    .saturating_add(u64::try_from(u.committed.get()).unwrap_or(u64::MAX));
                leaked_handles = leaked_handles
                    .saturating_add(u64::try_from(u.active_allocations).unwrap_or(u64::MAX));
            }
        }
        let hung_tasks = self.env.tracked_tasks.with(|tasks| {
            tasks
                .entries()
                .iter()
                .filter(|(_, t)| !t.is_finished())
                .count()
        });
        if hung_tasks > 0 {
            self.env.tracked_tasks.with(|tasks| {
                for (_, t) in tasks.entries() {
                    if !t.is_finished() {
                        let op_id = t.op_id;
                        let age_ms = t.age_ms();
                        self.env.otel_emit_borrowed(
                            LogLevel::Warn,
                            "mandrill_runtime::runtime",
                            "runtime.shutdown.task_hung",
                            &[
                                ("op_id", SinkFieldValue::U64(op_id)),
                                ("age_ms", SinkFieldValue::I64(u64_to_i64_sat(age_ms))),
                                ("cancel_requested", SinkFieldValue::Bool(true)),
                            ],
                        );
                    }
                }
            });
        }
        self.env.otel_emit_borrowed(
            LogLevel::Info,
            "mandrill_runtime::memory",
            "memory.shutdown.summary",
            &[
                ("active_bytes", SinkFieldValue::I64(u64_to_i64_sat(active_bytes))),
                (
                    "leaked_handles",
                    SinkFieldValue::I64(u64_to_i64_sat(leaked_handles)),
                ),
                (
                    "orphaned_tasks",
                    SinkFieldValue::I64(usize_to_i64_sat(orphaned_tasks)),
                ),
                ("peak_bytes", SinkFieldValue::I64(u64_to_i64_sat(peak_bytes))),
                ("cap_bytes", SinkFieldValue::I64(u64_to_i64_sat(cap_bytes))),
            ],
        );
        let dur_ms = u64::try_from(shutdown_start.elapsed().as_millis()).unwrap_or(u64::MAX);
        self.env.otel_emit_borrowed(
            LogLevel::Info,
            "mandrill_runtime::runtime",
            "runtime.shutdown.completed",
            &[
                ("trigger", SinkFieldValue::Str("destroy")),
                ("dur_ms", SinkFieldValue::I64(u64_to_i64_sat(dur_ms))),
                (
                    "cancelled_ops",
                    SinkFieldValue::I64(usize_to_i64_sat(cancelled_ops)),
                ),
                ("hung_tasks", SinkFieldValue::I64(usize_to_i64_sat(hung_tasks))),
            ],
        );
    }

    /// Deterministically drain providers, release regional handles, and audit all partitions for 0 leaks.
    pub(crate) fn destroy(self: Box<Self>) -> MandrillShutdownReport {
        let shutdown_start = Instant::now();
        self.shutdown_requested.store(true, Ordering::Release);
        self.env.shutdown_requested.store(true, Ordering::Release);
        let _ = self.env.cancellation.request();
        let cancelled_ops = self.env.cancel_all_ops_counted();
        let _ = self.env.signal_stop.request();
        self.server.shutdown();
        self.web.shutdown();
        self.cms.shutdown();
        self.html.shutdown();
        self.identity.shutdown();
        self.effect_transport.shutdown();
        self.emit_pre_close_shutdown_telemetry(shutdown_start, cancelled_ops);
        self.otel.shutdown();
        self.env.clear_otel_backend();
        self.sql.shutdown();
        self.engines_a.shutdown();
        self.engines_b.shutdown();
        self.effect_concurrency.shutdown();
        self.effect_ops.shutdown(&self.env);
        self.test_clocks.shutdown();
        self.memory_pools.shutdown();

        let unsettled_payloads = u64::try_from(self.env.payloads.active_count()).unwrap_or(u64::MAX);
        self.env.payloads.clear();
        self.env.event_ring.shutdown();
        let _hung = self.drain_tasks_and_providers();
        self.env.payloads.clear();
        self.env.deadlines.with(FixedIndex::clear);
        self.env.op_cancellations.with(FixedIndex::clear);
        self.env.tracked_tasks.with(FixedIndex::clear);

        let Self {
            memory,
            regions,
            env,
            effect_ops,
            effect_concurrency,
            effect_transport,
            engines_a,
            engines_b,
            memory_pools,
            test_clocks,
            server,
            web,
            html,
            sql,
            identity,
            otel,
            cms,
            last_error,
            pending_diag_drain,
            ..
        } = *self;

        drop(cms);
        drop(otel);
        drop(identity);
        drop(sql);
        drop(html);
        drop(web);
        drop(server);
        drop(effect_transport);
        drop(engines_b);
        drop(engines_a);
        drop(effect_concurrency);
        drop(effect_ops);
        drop(test_clocks);
        drop(memory_pools);
        drop(last_error);
        drop(pending_diag_drain);
        drop(env);

        let sealed = memory.seal();
        sealed.close();
        Self::audit_sealed_regions(&sealed, &regions, unsettled_payloads)
    }
}
