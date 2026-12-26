//! Core `MandrillRuntimeEnv` (`#[derive(EffectEnvironment)]`), framed regional execution
//! (`effect! { run_with_frames; ... }`), and `MandrillRuntimeInner` lifecycle owner.

use crate::abi::{
    MandrillBudgetConfig, MandrillErrorDetail, MandrillEvent, MandrillEventKind,
    MandrillMemoryStats, MandrillShutdownReport, MandrillStatus, MandrillSubsystem,
};
use crate::cms::CmsState;
use crate::effect_ops::{EffectOpsState, EnvConfigSource};
use crate::event_ring::{EventRing, InFlightGuard};
use crate::ffi::{BridgeResult, RegionalByteStore, map_memory_status};
use crate::html::HtmlState;
use crate::http::ServerState;
use crate::identity::IdentityState;
use crate::otel::{OtelState, prepare_tracing_foundation};
use crate::sql::SqlState;
use crate::web::WebState;
use effect_tracing::{SharedDispatch, clear_worker_dispatch, install_worker_dispatch};
use crate::memory::{
    EventRingShape, PROVIDER_DRAIN_OBSERVERS, REGION_EVENT_RING, REGION_RAYON, REGION_TOKIO,
    RUN_FRAMES_CANCELLATION_LISTENERS, aws_lc_allocation_calls, compute_foundation_demand,
    prepare_runtime_memory, program_allocator_usage, run_frames_child_groups,
    run_frames_work_count, run_frames_work_layout,
};
use effect::memory::{
    Buffer, Bytes, MemoryError, MetadataLock, PreparedMemory, RegionId, RunFrames,
};
use effect::{
    AdmissionCapacity, Cancellation, DiagnosticCapacity, DiagnosticOverflow, Diagnostics, Effect,
    EffectEnvironment, Exit, Logger, MemoryMetricRecorder, MetricCapacity, ProviderAdmission,
    Tracer, effect,
};
use effect_rayon::RayonCpu;
use effect_tokio::{PreparedTokioClock, RuntimeOwner, TokioBlocking, TokioClock, TokioTasks};
use native_interop::BorrowedSlice;
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

/// Regional error-detail record storing the most recent diagnostic message in `REGION_EVENT_RING`.
pub struct ErrorDetailStore {
    pub(crate) subsystem: MandrillSubsystem,
    pub(crate) status: MandrillStatus,
    pub(crate) trace_id_hi: u64,
    pub(crate) trace_id_lo: u64,
    pub(crate) span_id: u64,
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
            buffer,
        }
    }

    pub(crate) fn record(
        &mut self,
        subsystem: MandrillSubsystem,
        status: MandrillStatus,
        trace_id_hi: u64,
        trace_id_lo: u64,
        span_id: u64,
        msg: &str,
    ) {
        self.subsystem = subsystem;
        self.status = status;
        self.trace_id_hi = trace_id_hi;
        self.trace_id_lo = trace_id_lo;
        self.span_id = span_id;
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
    pub(crate) rayon_cpu: Option<RayonCpu>,
    pub(crate) logger: Logger,
    pub(crate) tracer: Tracer,
    pub(crate) dispatch: tracing::Dispatch,
    pub(crate) metrics: MemoryMetricRecorder,
    pub(crate) config_source: EnvConfigSource,
    pub(crate) diagnostics: Diagnostics,
    pub(crate) event_ring: EventRing,
    pub(crate) payloads: RegionalByteStore,
    pub(crate) run_frames: RunFrames,
    pub(crate) shutdown_requested: AtomicBool,
    pub(crate) active_trace: MetadataLock<(u64, u64, u64)>,
    pub(crate) tracked_tasks: MetadataLock<Vec<tokio::task::JoinHandle<()>>>,
}

impl MandrillRuntimeEnv {
    /// Return whether cooperative runtime shutdown has been requested.
    #[must_use]
    pub(crate) fn is_shutdown_requested(&self) -> bool {
        self.shutdown_requested.load(Ordering::Acquire)
    }

    /// Read the active W3C trace context `(trace_id_hi, trace_id_lo, span_id)` for this runtime.
    #[must_use]
    pub(crate) fn current_trace_ids(&self) -> (u64, u64, u64) {
        self.active_trace.with(|ids| *ids)
    }

    /// Update the active W3C trace context `(trace_id_hi, trace_id_lo, span_id)` for this runtime.
    pub(crate) fn set_active_trace_ids(&self, trace_id_hi: u64, trace_id_lo: u64, span_id: u64) {
        self.active_trace.with(|ids| {
            *ids = (trace_id_hi, trace_id_lo, span_id);
        });
    }

    /// Spawn a Tokio task and register its `JoinHandle` so `MandrillRuntimeInner::destroy`
    /// deterministically joins every background task before sealing `PreparedMemory`.
    pub(crate) fn spawn_tracked_task<F>(&self, future: F)
    where
        F: core::future::Future<Output = ()> + Send + 'static,
    {
        let join = self.tasks.runtime().handle().spawn(future);
        self.tracked_tasks.with(|tasks| {
            tasks.retain(|h| !h.is_finished());
            tasks.push(join);
        });
    }

    /// Spawn an async operation tracked in `EventRing::inflight` with the active W3C trace context,
    /// rejecting submissions once shutdown is requested and guaranteeing `end_inflight` on drop.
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
        let (trace_hi, trace_lo, span_id) = self.current_trace_ids();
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

    /// Spawn an async operation tracked in `EventRing::inflight` with explicit W3C trace IDs,
    /// rejecting submissions once shutdown is requested and guaranteeing `end_inflight` on drop.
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
        let guard = InFlightGuard::begin(Arc::clone(self), meta);
        self.spawn_tracked_task(async move {
            let _guard = guard;
            future.await;
        });
        Ok(())
    }

    /// Take all currently tracked task handles for deterministic teardown drain.
    pub(crate) fn take_tracked_tasks(&self) -> Vec<tokio::task::JoinHandle<()>> {
        self.tracked_tasks.with(core::mem::take)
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
        let frames = self.run_frames.try_clone()?;
        Ok(effect! {
            run_with_frames;
            program: program,
            environment: Arc::clone(self),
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
        let frames = self.run_frames.try_clone()?;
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
        let dispatch = self.dispatch.clone();
        tracing::dispatcher::with_default(&dispatch, || {
            self.tasks.runtime().block_on(effect! {
                run_with_frames;
                program: program,
                environment: env,
                frames: frames,
            })
        })
    }
}

type PreparedTokioProviders = (
    TokioTasks,
    TokioBlocking,
    TokioClock,
    PreparedTokioClock,
    Diagnostics,
    RunFrames,
    Cancellation,
);

/// Live native runtime owned across the C-ABI boundary until `mandrill_runtime_destroy`.
pub struct MandrillRuntimeInner {
    pub(crate) config: MandrillBudgetConfig,
    pub(crate) memory: PreparedMemory<'static>,
    pub(crate) regions: Vec<RegionId>,
    pub(crate) env: Arc<MandrillRuntimeEnv>,
    pub(crate) effect_ops: EffectOpsState,
    pub(crate) server: ServerState,
    pub(crate) web: Arc<WebState>,
    pub(crate) html: Arc<HtmlState>,
    pub(crate) sql: Arc<SqlState>,
    pub(crate) identity: Arc<IdentityState>,
    pub(crate) otel: Arc<OtelState>,
    pub(crate) cms: Arc<CmsState>,
    pub(crate) last_error: MetadataLock<ErrorDetailStore>,
    pub(crate) shutdown_requested: AtomicBool,
}

impl MandrillRuntimeInner {
    /// Provision `PreparedMemory`, regional Tokio/Rayon providers, `RunFrames`, and `EventRing`.
    pub(crate) fn create(cfg: &MandrillBudgetConfig) -> BridgeResult<Box<Self>> {
        let demand = compute_foundation_demand(cfg)?;
        let (memory, regions) = prepare_runtime_memory(cfg, &demand)?;
        let ring_shape = EventRingShape::from_config(cfg)?;
        let map_mem = |e: MemoryError| (map_memory_status(e), "runtime regional preparation failed");

        // 1. EventRing + ErrorDetailStore + EventPayloadStore inside `REGION_EVENT_RING`.
        let event_ring = EventRing::prepare(&memory, REGION_EVENT_RING, &ring_shape).map_err(map_mem)?;
        let err_buf = memory
            .buffer(REGION_EVENT_RING, Bytes::new(ring_shape.error_detail_bytes))
            .map_err(map_mem)?;
        let payloads = RegionalByteStore::prepare(
            memory.allocator(REGION_EVENT_RING).map_err(map_mem)?,
            ring_shape.payload_slots,
        )
        .map_err(map_mem)?;

        let dispatch_slot = SharedDispatch::new();
        let worker_dispatch = dispatch_slot.as_dispatch();

        let (tasks, blocking, clock, prepared_clock, diagnostics, run_frames, cancellation) =
            Self::prepare_tokio_providers(cfg, &memory, &worker_dispatch)?;
        let rayon_cpu = Self::prepare_rayon_cpu(cfg, &memory, &diagnostics, &worker_dispatch)?;
        let (logger, tracer, tracing_foundation) = prepare_tracing_foundation(
            &memory,
            cfg.otel_bytes,
            cfg.tracing_bytes,
            cfg.tokio_task_admission,
            &diagnostics,
            &dispatch_slot,
        )?;

        let metric_cap = usize::try_from(cfg.diagnostic_capacity)
            .ok()
            .and_then(NonZeroUsize::new)
            .map_or(MetricCapacity::Unbounded, MetricCapacity::Bounded);
        let env = Arc::new(MandrillRuntimeEnv {
            cancellation,
            tasks,
            blocking,
            clock,
            prepared_clock,
            rayon_cpu,
            logger,
            tracer,
            dispatch: worker_dispatch,
            metrics: MemoryMetricRecorder::new(metric_cap),
            config_source: EnvConfigSource,
            diagnostics,
            event_ring,
            payloads,
            run_frames,
            shutdown_requested: AtomicBool::new(false),
            active_trace: MetadataLock::new((0, 0, 0)),
            tracked_tasks: MetadataLock::new(Vec::new()),
        });

        let server = ServerState::new(Arc::clone(&env));
        let web = Arc::new(WebState::new());
        let html = Arc::new(HtmlState::new(Arc::clone(&env)));
        let sql = Arc::new(SqlState::new(Arc::clone(&env)));
        let identity = Arc::new(IdentityState::new(Arc::clone(&env)));
        let otel = Arc::new(OtelState::prepare(
            &memory,
            crate::otel::OtelPrepareArgs {
                env: Arc::clone(&env),
                otel_bytes: cfg.otel_bytes,
                tracing_bytes: cfg.tracing_bytes,
                diagnostic_capacity: cfg.diagnostic_capacity,
                foundation: tracing_foundation,
                dispatch_slot,
            },
        )?);
        let cms = Arc::new(CmsState::new(Arc::clone(&env), Arc::clone(&html), cfg.cms_bytes));
        let web_hooks: Arc<dyn crate::http::WebRequestHooks> = web.clone();
        server.set_web_hooks(web_hooks);
        let html_writer: Arc<dyn crate::web::HtmlTextWriter> = html.clone();
        web.set_html_writer(html_writer);
        Ok(Box::new(Self {
            config: *cfg,
            memory,
            regions,
            env,
            effect_ops: EffectOpsState::new(),
            server,
            web,
            html,
            sql,
            identity,
            otel,
            cms,
            last_error: MetadataLock::new(ErrorDetailStore::new(err_buf)),
            shutdown_requested: AtomicBool::new(false),
        }))
    }

    fn prepare_tokio_providers(
        cfg: &MandrillBudgetConfig,
        memory: &PreparedMemory<'static>,
        worker_dispatch: &tracing::Dispatch,
    ) -> BridgeResult<PreparedTokioProviders> {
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

        let start_dispatch = worker_dispatch.clone();
        let tokio_rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(tokio_workers)
            .enable_io()
            .enable_time()
            .on_thread_start(move || install_worker_dispatch(&start_dispatch))
            .on_thread_stop(clear_worker_dispatch)
            .build()
            .map_err(|_| (MandrillStatus::InternalDefect, "failed to build Tokio runtime"))?;
        let rt_frame = memory
            .frames(REGION_TOKIO, 1, Layout::new::<tokio::runtime::Runtime>())
            .map_err(map_mem)?
            .reserve::<tokio::runtime::Runtime>()
            .map_err(map_mem)?
            .initialize_shared(tokio_rt);
        let rt_owner = RuntimeOwner::from(rt_frame);

        let task_admission = ProviderAdmission::prepare(
            memory,
            REGION_TOKIO,
            AdmissionCapacity::Bounded(task_adm_cap),
            PROVIDER_DRAIN_OBSERVERS,
        )
        .map_err(map_mem)?;
        let blocking_admission = ProviderAdmission::prepare(
            memory,
            REGION_TOKIO,
            AdmissionCapacity::Bounded(block_adm_cap),
            PROVIDER_DRAIN_OBSERVERS,
        )
        .map_err(map_mem)?;
        let diagnostics = Diagnostics::new(
            DiagnosticCapacity::Bounded(diag_cap),
            DiagnosticOverflow::DiscardOldest,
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

        let (run_frames, cancellation) = Self::prepare_run_frames(memory, task_adm_cap)?;
        Ok((
            tasks,
            blocking,
            clock,
            prepared_clock,
            diagnostics,
            run_frames,
            cancellation,
        ))
    }

    fn prepare_run_frames(
        memory: &PreparedMemory<'static>,
        task_adm_cap: NonZeroUsize,
    ) -> BridgeResult<(RunFrames, Cancellation)> {
        let map_mem = |e: MemoryError| (map_memory_status(e), "Tokio RunFrames preparation failed");
        let work_layout = run_frames_work_layout().map_err(map_mem)?;
        let groups = NonZeroUsize::new(run_frames_child_groups(task_adm_cap.get()))
            .unwrap_or(NonZeroUsize::MIN);
        let work_frames = run_frames_work_count(task_adm_cap.get())?;
        let run_frames = RunFrames::new(
            memory
                .frames(REGION_TOKIO, work_frames, work_layout)
                .map_err(map_mem)?,
            memory
                .frames(REGION_TOKIO, task_adm_cap.get(), work_layout)
                .map_err(map_mem)?,
        )
        .and_then(|rf| {
            rf.with_cancellation(
                memory,
                REGION_TOKIO,
                task_adm_cap.get(),
                RUN_FRAMES_CANCELLATION_LISTENERS,
            )
        })
        .and_then(|rf| {
            rf.with_child_cancellation_groups(
                memory,
                REGION_TOKIO,
                task_adm_cap.get(),
                RUN_FRAMES_CANCELLATION_LISTENERS,
                groups,
                task_adm_cap,
            )
        })
        .map_err(map_mem)?;
        let cancellation = run_frames.reserve_cancellation().map_err(map_mem)?;
        Ok((run_frames, cancellation))
    }

    fn prepare_rayon_cpu(
        cfg: &MandrillBudgetConfig,
        memory: &PreparedMemory<'static>,
        diagnostics: &Diagnostics,
        worker_dispatch: &tracing::Dispatch,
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
        let pool = rayon::ThreadPoolBuilder::new()
            .num_threads(workers)
            .start_handler(move |_| install_worker_dispatch(&start_dispatch))
            .exit_handler(|_| clear_worker_dispatch())
            .build()
            .map_err(|_| (MandrillStatus::InternalDefect, "failed to build Rayon pool"))?;
        let pool_frame = memory
            .frames(REGION_RAYON, 1, Layout::new::<rayon::ThreadPool>())
            .map_err(map_mem)?
            .reserve::<rayon::ThreadPool>()
            .map_err(map_mem)?
            .initialize_shared(pool);
        let rayon_adm = ProviderAdmission::prepare(
            memory,
            REGION_RAYON,
            AdmissionCapacity::Bounded(adm),
            PROVIDER_DRAIN_OBSERVERS,
        )
        .map_err(map_mem)?;
        Ok(Some(RayonCpu::with_prepared_pool(
            pool_frame,
            rayon_adm,
            diagnostics.clone(),
        )))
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
        let (hi, lo, sid) = if trace_id_hi == 0 && trace_id_lo == 0 && span_id == 0 {
            self.env.current_trace_ids()
        } else {
            (trace_id_hi, trace_id_lo, span_id)
        };
        self.last_error.with(|store| {
            store.record(subsystem, status, hi, lo, sid, msg);
        });
    }

    /// Snapshot the most recent diagnostic error detail.
    #[must_use]
    pub(crate) fn last_error_detail(&self) -> MandrillErrorDetail {
        self.last_error.with(|store| store.as_detail())
    }

    /// Spawn a tracked async driver on `TokioTasks`'s runtime, registering it in `EventRing`
    /// with active trace correlation and retaining its `JoinHandle` for deterministic teardown.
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
            let _ = env.run_framed(program).await;
        })
    }

    /// Enqueue a `PingComplete` event via unified `EventRing::push_effect` on `MandrillRuntimeEnv`.
    pub(crate) fn submit_ping(&self, op_id: u64, aux_id: u64) -> BridgeResult<()> {
        let (trace_id_hi, trace_id_lo, _) = self.env.current_trace_ids();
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

    /// Pull up to `out.len()` events from `EventRing`, waiting at most `timeout_ms`.
    pub(crate) fn wait_batch(
        &self,
        out: &mut [MandrillEvent],
        timeout_ms: u32,
    ) -> BridgeResult<usize> {
        let dispatch = self.env.dispatch.clone();
        tracing::dispatcher::with_default(&dispatch, || {
            self.env
                .tasks
                .runtime()
                .block_on(self.env.event_ring.wait_batch(out, timeout_ms))
        })
    }

    /// Request cooperative runtime shutdown and enqueue `LifespanShutdown` on `EventRing`.
    pub(crate) fn request_shutdown(&self) -> BridgeResult<()> {
        let first = !self.shutdown_requested.swap(true, Ordering::AcqRel);
        self.env.shutdown_requested.store(true, Ordering::Release);
        let _ = self.env.cancellation.request();
        if first {
            let (trace_id_hi, trace_id_lo, _) = self.env.current_trace_ids();
            let event = MandrillEvent {
                kind: MandrillEventKind::LifespanShutdown as u32,
                status: MandrillStatus::Ok.as_i32(),
                trace_id_hi,
                trace_id_lo,
                ..MandrillEvent::empty()
            };
            let dispatch = self.env.dispatch.clone();
            tracing::dispatcher::with_default(&dispatch, || {
                self.env
                    .tasks
                    .runtime()
                    .block_on(self.env.event_ring.push_async(event))
            })
            .map_err(|st| (st, "failed to enqueue LifespanShutdown event"))?;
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

    /// Execute a framed `Effect<A, MandrillStatus, MandrillRuntimeEnv>` synchronously, mapping `Exit` to `BridgeResult<A>`.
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
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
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

    /// Deterministically drain providers, release regional handles, and audit all partitions for 0 leaks.
    pub(crate) fn destroy(self: Box<Self>) -> MandrillShutdownReport {
        self.shutdown_requested.store(true, Ordering::Release);
        self.env.shutdown_requested.store(true, Ordering::Release);
        let _ = self.env.cancellation.request();
        self.server.shutdown();
        self.cms.shutdown();
        self.html.shutdown();
        self.identity.shutdown();
        self.otel.shutdown();
        self.sql.shutdown();
        self.effect_ops.shutdown(&self.env);

        let unsettled_payloads = u64::try_from(self.env.payloads.active_count()).unwrap_or(u64::MAX);
        self.env.payloads.clear();
        self.env.event_ring.shutdown();

        // Drain all tracked async tasks (timers, blocking reads, Rayon/SQL/HTTP/CMS/OTel ops)
        // so every task releases its `Arc<MandrillRuntimeEnv>` and regional frames before `memory.seal()`.
        let task_drain = self.env.tasks.stop().ok();
        let blocking_drain = self.env.blocking.stop().ok();
        let rayon_drain = self.env.rayon_cpu.as_ref().and_then(|r| r.stop().ok());
        self.env.tasks.runtime().block_on(async {
            loop {
                let batch = self.env.take_tracked_tasks();
                if batch.is_empty() {
                    break;
                }
                for mut handle in batch {
                    if tokio::time::timeout(Duration::from_millis(250), &mut handle)
                        .await
                        .is_err()
                    {
                        handle.abort();
                        let _ = handle.await;
                    }
                }
            }
            let drain_limit = Duration::from_secs(5);
            if let Some(d) = task_drain {
                let _ = tokio::time::timeout(drain_limit, d.wait()).await;
            }
            if let Some(d) = blocking_drain {
                let _ = tokio::time::timeout(drain_limit, d.wait()).await;
            }
            if let Some(d) = rayon_drain {
                let _ = tokio::time::timeout(drain_limit, d.wait()).await;
            }
            for handle in self.env.take_tracked_tasks() {
                if !handle.is_finished() {
                    handle.abort();
                }
                let _ = handle.await;
            }
        });
        self.env.payloads.clear();

        let Self {
            memory,
            regions,
            env,
            effect_ops,
            server,
            web,
            html,
            sql,
            identity,
            otel,
            cms,
            last_error,
            ..
        } = *self;

        // Drop every subsystem holding `Arc<MandrillRuntimeEnv>` or regional allocations
        // BEFORE sealing `PreparedMemory` so the zero-leak audit sees 0 active bytes/handles.
        drop(cms);
        drop(otel);
        drop(identity);
        drop(sql);
        drop(html);
        drop(web);
        drop(server);
        drop(effect_ops);
        drop(last_error);
        drop(env);

        let sealed = memory.seal();
        sealed.close();
        Self::audit_sealed_regions(&sealed, &regions, unsettled_payloads)
    }
}
