//! Core `MandrillRuntimeEnv` (`#[derive(EffectEnvironment)]`), Phase 2 subsystem composition,
//! and deterministic reverse-order teardown auditing 0 leaked bytes / 0 unsettled handles.

use crate::abi::{
    MandrillBudgetConfig, MandrillErrorDetail, MandrillEvent, MandrillEventKind,
    MandrillMemoryStats, MandrillShutdownReport, MandrillStatus, MandrillSubsystem,
};
use crate::cms::CmsSubsystemState;
use crate::effect_ops::EffectOpsState;
use crate::event_ring::EventRing;
use crate::html::HtmlEngineState;
use crate::http::HttpServerState;
use crate::identity::IdentitySubsystemState;
use crate::memory::{
    REGION_RAYON, REGION_TOKIO, prepare_error_buffer, prepare_runtime_memory,
    program_allocator_counters,
};
use crate::otel::OtelSubsystemState;
use crate::rayon_ops::RayonOpsState;
use crate::sql::SqlSubsystemState;
use crate::tokio_ops::TokioOpsState;
use crate::web::WebSubsystemState;
use core::num::NonZeroUsize;
use core::time::Duration;
use effect::memory::{Buffer, Memory, RegionId};
use effect::{
    AdmissionCapacity, AdmissionError, Cancellation, DiagnosticCapacity, DiagnosticOverflow,
    Diagnostics, EffectEnvironment, Exit, MetricCapacity, ProviderAdmission, effect,
};
use effect_rayon::RayonCpu;
use effect_tokio::{
    PreparedTokioClock, RuntimeOwner, TokioBlocking, TokioClock, TokioProviders, TokioTasks,
};
use native_interop::BorrowedSlice;
use std::alloc::Layout;
use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

/// Regional error-detail record storing the most recent diagnostic message in `REGION_EVENT_RING`.
pub struct ErrorDetailStore {
    /// Originating subsystem.
    subsystem: MandrillSubsystem,
    /// Stable status code.
    status: MandrillStatus,
    /// Correlated W3C trace ID upper 64 bits.
    trace_id_hi: u64,
    /// Correlated W3C trace ID lower 64 bits.
    trace_id_lo: u64,
    /// Correlated span ID.
    span_id: u64,
    /// Fixed regional UTF-8 message buffer inside `REGION_EVENT_RING`.
    buffer: Buffer<'static>,
}

impl ErrorDetailStore {
    /// Write a diagnostic message into the fixed regional buffer (truncating at UTF-8 boundary).
    fn record(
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

    /// Borrow the current error detail as a zero-copy C-ABI struct.
    fn as_detail(&self) -> MandrillErrorDetail {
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

/// Pinned immutable byte payloads referenced by `MandrillEvent::payload_ptr` until explicitly
/// released via `mandrill_event_release_payload`.
pub struct EventPayloadStore {
    next_id: AtomicU64,
    payloads: Mutex<BTreeMap<u64, Box<[u8]>>>,
}

impl EventPayloadStore {
    /// Create an empty payload store (`resource_id >= 1_000_000` avoids colliding with Rayon IDs).
    const fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1_000_000),
            payloads: Mutex::new(BTreeMap::new()),
        }
    }

    /// Pin `bytes` at an immutable heap address and return `(resource_id, ptr, len)`.
    pub(crate) fn insert(&self, bytes: Vec<u8>) -> (u64, *const u8, u32) {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let len = u32::try_from(bytes.len()).unwrap_or(u32::MAX);
        let pinned = bytes.into_boxed_slice();
        let ptr = if pinned.is_empty() {
            core::ptr::null()
        } else {
            pinned.as_ptr()
        };
        self.payloads
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .insert(id, pinned);
        (id, ptr, len)
    }

    /// Release a pinned payload by `resource_id`, returning `true` if present.
    pub(crate) fn release(&self, resource_id: u64) -> bool {
        self.payloads
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(&resource_id)
            .is_some()
    }

    /// Release all remaining payloads on teardown.
    pub(crate) fn clear_all(&self) {
        self.payloads
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clear();
    }
}

/// One resolved slot inside a standalone DSD Suspense coordinator session.
pub struct SuspenseSlotEntry {
    pub(crate) slot_name: String,
    pub(crate) body_text: String,
}

/// Standalone DSD Suspense session tracking asynchronously resolved boundaries.
pub struct StandaloneSuspenseSession {
    pub(crate) expected_boundaries: u32,
    pub(crate) slots: BTreeMap<u32, SuspenseSlotEntry>,
}

/// Store for standalone `mandrill_html_suspense_*` sessions.
pub struct StandaloneSuspenseStore {
    next_id: AtomicU64,
    sessions: Mutex<BTreeMap<u64, StandaloneSuspenseSession>>,
}

impl StandaloneSuspenseStore {
    const fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            sessions: Mutex::new(BTreeMap::new()),
        }
    }

    pub(crate) fn begin(&self, boundary_count: u32) -> Result<u64, MandrillStatus> {
        if boundary_count == 0 {
            return Err(MandrillStatus::InvalidArg);
        }
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.sessions
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .insert(
                id,
                StandaloneSuspenseSession {
                    expected_boundaries: boundary_count,
                    slots: BTreeMap::new(),
                },
            );
        Ok(id)
    }

    pub(crate) fn record_slot(
        &self,
        stream_id: u64,
        slot_index: u32,
        slot_name: String,
        body_text: String,
    ) -> MandrillStatus {
        let mut guard = self
            .sessions
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let status = if let Some(session) = guard.get_mut(&stream_id) {
            session.slots.insert(
                slot_index,
                SuspenseSlotEntry {
                    slot_name,
                    body_text,
                },
            );
            MandrillStatus::Ok
        } else {
            MandrillStatus::NotFound
        };
        drop(guard);
        status
    }

    pub(crate) fn peek_slots(
        &self,
        stream_id: u64,
    ) -> Result<Vec<(String, String)>, MandrillStatus> {
        let guard = self
            .sessions
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let result = guard.get(&stream_id).map_or(
            Err(MandrillStatus::NotFound),
            |session| {
                Ok(session
                    .slots
                    .values()
                    .map(|entry| (entry.slot_name.clone(), entry.body_text.clone()))
                    .collect())
            },
        );
        drop(guard);
        result
    }

    pub(crate) fn take_session(
        &self,
        stream_id: u64,
    ) -> Result<StandaloneSuspenseSession, MandrillStatus> {
        self.sessions
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(&stream_id)
            .ok_or(MandrillStatus::NotFound)
    }

    pub(crate) fn clear_all(&self) {
        self.sessions
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clear();
    }
}

/// Core `Effect<A, E, R>` execution environment backing `MandrillRuntime`.
#[derive(EffectEnvironment)]
#[effect_environment(
    cancellation = cancellation,
    task_spawner(provider = TokioTasks, get = tasks),
    blocking_executor(provider = TokioBlocking, get = blocking),
    clock(provider = TokioClock, get = clock),
)]
pub struct MandrillRuntimeEnv {
    /// Root cooperative cancellation tree.
    pub(crate) cancellation: Cancellation,
    /// Multithreaded Tokio task provider backed by regional admission.
    pub(crate) tasks: TokioTasks,
    /// Tokio blocking offload provider backed by regional admission.
    pub(crate) blocking: TokioBlocking,
    /// Monotonic Tokio clock capability.
    pub(crate) clock: TokioClock,
    /// Prepared fixed-frame Tokio timer pool inside `REGION_TOKIO`.
    pub(crate) prepared_clock: PreparedTokioClock,
    /// Optional regional Rayon CPU pool inside `REGION_RAYON`.
    pub(crate) rayon_cpu: Option<RayonCpu>,
    /// Bounded diagnostic sink.
    pub(crate) diagnostics: Diagnostics,
    /// Regional `PreparedQueue<MandrillEvent>` ring transferring events/completions to SBCL.
    pub(crate) event_ring: EventRing,
    /// Shared task admission controller backing `tasks` so bridge-spawned async tasks drain
    /// deterministically before `RuntimeOwner` drops during teardown.
    pub(crate) task_admission: ProviderAdmission,
}

impl MandrillRuntimeEnv {
    /// Spawn a Tokio task tracked by `task_admission` so `MandrillRuntimeInner::destroy`
    /// awaits full completion (and drops all captured `Arc<MandrillRuntimeEnv>` / regional
    /// handles) BEFORE dropping `RuntimeOwner` on the caller thread.
    pub(crate) fn spawn_tracked<F>(&self, rt_owner: &RuntimeOwner, fut: F) -> MandrillStatus
    where
        F: core::future::Future<Output = ()> + Send + 'static,
    {
        let permit = match self.task_admission.admit() {
            Ok(permit) => permit,
            Err(AdmissionError::Closed) => return MandrillStatus::Closed,
            Err(AdmissionError::Full | AdmissionError::Overflow) => return MandrillStatus::NoSlot,
        };
        drop(rt_owner.spawn(async move {
            fut.await;
            drop(permit);
        }));
        MandrillStatus::Ok
    }
}

/// Owned runtime instance exposed opaquely across the C ABI as `*mut MandrillRuntime`.
pub struct MandrillRuntimeInner {
    /// Verified caller-supplied whole-program budget configuration retained inside `R`.
    pub(crate) budget: MandrillBudgetConfig,
    /// Sealed pure-Rust root memory retained last so teardown can audit 0-leak invariants.
    memory: Memory<'static>,
    /// Ordered list of active runtime partition IDs audited on report and shutdown.
    regions: Vec<RegionId>,
    /// Tokio runtime handle retained specifically to drive deterministic drain on shutdown.
    pub(crate) tokio_owner: Option<RuntimeOwner>,
    /// Live `Effect<A, E, R>` execution environment (dropped before final leak audit).
    pub(crate) env: Option<Arc<MandrillRuntimeEnv>>,
    /// Regional diagnostic error-detail buffer (dropped before final leak audit).
    last_error: Option<Mutex<ErrorDetailStore>>,
    /// Core `crates/effect` runtime ops (`JsonWriter`, `Cron`, TTL `Cache`, `Random`, HTTP client).
    pub(crate) effect_ops: Option<EffectOpsState>,
    /// `crates/effect_tokio` async timer & blocking ops state.
    pub(crate) tokio_ops: TokioOpsState,
    /// `crates/effect_rayon` regional CPU job state.
    pub(crate) rayon_ops: RayonOpsState,
    /// Optional `crates/effect_server_web` state (`None` when `web_bytes == 0`).
    pub(crate) web: Option<Arc<WebSubsystemState>>,
    /// Optional `crates/effect_server` HTTP/H2C/WS/Route/Pipeline state (`None` when `server_bytes == 0`).
    pub(crate) http: Option<Arc<HttpServerState>>,
    /// Optional `crates/effect_html` sink/stream/Suspense/Datastar state (`None` when `html_bytes == 0`).
    pub(crate) html: Option<Arc<HtmlEngineState>>,
    /// `crates/effect_sql` + `sqlx_turso` MVCC pool/tx/migrator state.
    pub(crate) sql: Arc<SqlSubsystemState>,
    /// `crates/effect_server_identity` + `identity_rs` auth/TOCTOU/CSRF/session state.
    pub(crate) identity: Arc<IdentitySubsystemState>,
    /// `maud`-free `crates/effect_cms` resource/sanitizer/SEO/capability bridge state.
    pub(crate) cms: Arc<CmsSubsystemState>,
    /// `crates/effect_otel` + `crates/effect_tracing` span/metric/log state.
    pub(crate) otel: Arc<OtelSubsystemState>,
    /// Pinned immutable event payload store released via `mandrill_event_release_payload`.
    pub(crate) event_payloads: Arc<EventPayloadStore>,
    /// Standalone DSD Suspense session coordinator.
    pub(crate) suspense_sessions: Arc<StandaloneSuspenseStore>,
}

impl MandrillRuntimeInner {
    /// Validate budgets, prepare ONE pure-Rust `PreparedMemory`, and boot all configured providers.
    #[allow(clippy::too_many_lines)]
    pub(crate) fn create(
        cfg: &MandrillBudgetConfig,
    ) -> Result<Box<Self>, (MandrillStatus, &'static str)> {
        let (prepared, regions) = prepare_runtime_memory(cfg)?;

        let tokio_workers = usize::try_from(cfg.tokio_workers)
            .map_err(|_| (MandrillStatus::InvalidConfig, "tokio_workers overflow"))?;
        let task_limit = NonZeroUsize::new(
            usize::try_from(cfg.tokio_task_admission)
                .map_err(|_| (MandrillStatus::InvalidConfig, "tokio_task_admission overflow"))?,
        )
        .ok_or((
            MandrillStatus::InvalidConfig,
            "tokio_task_admission must be >= 1",
        ))?;
        let blocking_limit = NonZeroUsize::new(
            usize::try_from(cfg.tokio_blocking_admission).map_err(|_| {
                (
                    MandrillStatus::InvalidConfig,
                    "tokio_blocking_admission overflow",
                )
            })?,
        )
        .ok_or((
            MandrillStatus::InvalidConfig,
            "tokio_blocking_admission must be >= 1",
        ))?;
        let timer_count = NonZeroUsize::new(
            usize::try_from(cfg.tokio_timers)
                .map_err(|_| (MandrillStatus::InvalidConfig, "tokio_timers overflow"))?,
        )
        .ok_or((MandrillStatus::InvalidConfig, "tokio_timers must be >= 1"))?;
        let diag_cap = NonZeroUsize::new(
            usize::try_from(cfg.diagnostic_capacity)
                .map_err(|_| (MandrillStatus::InvalidConfig, "diagnostic_capacity overflow"))?,
        )
        .ok_or((
            MandrillStatus::InvalidConfig,
            "diagnostic_capacity must be >= 1",
        ))?;
        let err_detail_bytes = usize::try_from(cfg.error_detail_bytes)
            .map_err(|_| (MandrillStatus::InvalidConfig, "error_detail_bytes overflow"))?;

        let tokio_runtime_frame = prepared
            .frames(REGION_TOKIO, 1, Layout::new::<tokio::runtime::Runtime>())
            .and_then(|frames| frames.reserve())
            .map_err(|_| {
                (
                    MandrillStatus::MemoryUnderbudget,
                    "tokio_bytes insufficient for TokioRuntime frame",
                )
            })?;
        let task_admission_res = ProviderAdmission::reserve(&prepared, REGION_TOKIO, 1)
            .map_err(|_| {
                (
                    MandrillStatus::MemoryUnderbudget,
                    "tokio_bytes insufficient for task ProviderAdmission",
                )
            })?;
        let blocking_admission_res = ProviderAdmission::reserve(&prepared, REGION_TOKIO, 1)
            .map_err(|_| {
                (
                    MandrillStatus::MemoryUnderbudget,
                    "tokio_bytes insufficient for blocking ProviderAdmission",
                )
            })?;

        let rayon_reserved = if cfg.rayon_workers > 0 {
            let pool_frame = prepared
                .frames(REGION_RAYON, 1, Layout::new::<rayon::ThreadPool>())
                .and_then(|frames| frames.reserve())
                .map_err(|_| {
                    (
                        MandrillStatus::MemoryUnderbudget,
                        "rayon_bytes insufficient for Rayon ThreadPool frame",
                    )
                })?;
            let adm_res = ProviderAdmission::reserve(&prepared, REGION_RAYON, 1).map_err(|_| {
                (
                    MandrillStatus::MemoryUnderbudget,
                    "rayon_bytes insufficient for Rayon ProviderAdmission",
                )
            })?;
            Some((pool_frame, adm_res))
        } else {
            None
        };

        let error_buffer = prepare_error_buffer(&prepared, err_detail_bytes).map_err(|_| {
            (
                MandrillStatus::MemoryUnderbudget,
                "event_ring_bytes insufficient for error_detail buffer",
            )
        })?;

        // Build multithreaded Tokio runtime (leaving POSIX SIGSEGV/SIGBUS untouched for SBCL GC!).
        let tokio_rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(tokio_workers)
            .thread_name("mandrill-tokio")
            .enable_all()
            .build()
            .map_err(|_| (MandrillStatus::IoError, "failed to build Tokio runtime"))?;
        let runtime_owner = RuntimeOwner::Regional(tokio_runtime_frame.initialize_shared(tokio_rt));

        let prepared_clock = TokioClock::prepare(
            runtime_owner.try_clone().map_err(|_| {
                (
                    MandrillStatus::InternalDefect,
                    "failed to retain Tokio runtime owner for PreparedTokioClock",
                )
            })?,
            &prepared,
            REGION_TOKIO,
            timer_count,
        )
        .map_err(|_| {
            (
                MandrillStatus::MemoryUnderbudget,
                "tokio_bytes insufficient for PreparedTokioClock timer frames",
            )
        })?;

        let event_ring = EventRing::prepare(
            &prepared,
            runtime_owner.try_clone().map_err(|_| {
                (
                    MandrillStatus::InternalDefect,
                    "failed to retain Tokio runtime owner for EventRing",
                )
            })?,
            cfg,
        )?;

        let diagnostics = Diagnostics::new(
            DiagnosticCapacity::Bounded(diag_cap),
            DiagnosticOverflow::DiscardNewest,
        );
        let task_admission = task_admission_res.initialize(AdmissionCapacity::Bounded(task_limit));
        let env_task_admission = task_admission.try_clone().map_err(|_| {
            (
                MandrillStatus::InternalDefect,
                "failed to retain task ProviderAdmission for MandrillRuntimeEnv",
            )
        })?;
        let blocking_admission =
            blocking_admission_res.initialize(AdmissionCapacity::Bounded(blocking_limit));

        let TokioProviders {
            tasks,
            blocking,
            clock,
        } = TokioProviders::with_admissions(
            runtime_owner.try_clone().map_err(|_| {
                (
                    MandrillStatus::InternalDefect,
                    "failed to retain Tokio runtime owner for TokioProviders",
                )
            })?,
            task_admission,
            blocking_admission,
            diagnostics.clone(),
        )
        .map_err(|_| (MandrillStatus::InternalDefect, "TokioProviders init failed"))?;

        let rayon_cpu = if let Some((pool_frame, adm_res)) = rayon_reserved {
            let rayon_workers = usize::try_from(cfg.rayon_workers)
                .map_err(|_| (MandrillStatus::InvalidConfig, "rayon_workers overflow"))?;
            let rayon_limit = NonZeroUsize::new(
                usize::try_from(cfg.rayon_admission)
                    .map_err(|_| (MandrillStatus::InvalidConfig, "rayon_admission overflow"))?,
            )
            .ok_or((
                MandrillStatus::InvalidConfig,
                "rayon_admission must be >= 1",
            ))?;
            let pool = rayon::ThreadPoolBuilder::new()
                .num_threads(rayon_workers)
                .thread_name(|idx| format!("mandrill-rayon-{idx}"))
                .build()
                .map_err(|_| (MandrillStatus::IoError, "failed to build Rayon pool"))?;
            let shared_pool = pool_frame.initialize_shared(pool);
            let adm = adm_res.initialize(AdmissionCapacity::Bounded(rayon_limit));
            Some(RayonCpu::with_prepared_pool(
                shared_pool,
                adm,
                diagnostics.clone(),
            ))
        } else {
            None
        };

        let cancellation = Cancellation::try_new().map_err(|_| {
            (
                MandrillStatus::InternalDefect,
                "failed to create root Cancellation",
            )
        })?;

        let memory = prepared.seal();

        // Wire Phase 2 subsystem states strictly for caller-budgeted partitions (0 bytes if disabled).
        let effect_ops_mem = memory.try_clone().map_err(|_| {
            (
                MandrillStatus::InternalDefect,
                "failed to retain root memory for EffectOpsState",
            )
        })?;
        let effect_ops = EffectOpsState::new(effect_ops_mem, MetricCapacity::Bounded(diag_cap));
        // Configure regional cache ceiling strictly from caller's `diagnostic_capacity` & `error_detail_bytes`.
        let _ = effect_ops.cache_configure(diag_cap.get(), err_detail_bytes);

        let web = if cfg.web_bytes > 0 {
            let web_mem = memory.try_clone().map_err(|_| {
                (
                    MandrillStatus::InternalDefect,
                    "failed to retain root memory for WebSubsystemState",
                )
            })?;
            Some(Arc::new(
                WebSubsystemState::new(web_mem)
                    .map_err(|st| (st, "failed to initialize WebSubsystemState"))?,
            ))
        } else {
            None
        };

        let event_payloads = Arc::new(EventPayloadStore::new());

        let http = if cfg.server_bytes > 0 {
            let http_mem = memory.try_clone().map_err(|_| {
                (
                    MandrillStatus::InternalDefect,
                    "failed to retain root memory for HttpServerState",
                )
            })?;
            Some(Arc::new(HttpServerState::new(
                http_mem,
                web.clone(),
                Arc::clone(&event_payloads),
            )))
        } else {
            None
        };

        let html = if cfg.html_bytes > 0 {
            let html_mem = memory.try_clone().map_err(|_| {
                (
                    MandrillStatus::InternalDefect,
                    "failed to retain root memory for HtmlEngineState",
                )
            })?;
            Some(Arc::new(HtmlEngineState::new(html_mem)))
        } else {
            None
        };

        let sql = Arc::new(SqlSubsystemState::new(cfg.sql_bytes > 0));
        let identity = Arc::new(IdentitySubsystemState::new(cfg.identity_bytes > 0));
        let cms = Arc::new(CmsSubsystemState::new(cfg.cms_bytes > 0));
        let otel = Arc::new(OtelSubsystemState::new(
            cfg.otel_bytes > 0 || cfg.tracing_bytes > 0,
            diag_cap.get(),
        ));

        let env = Arc::new(MandrillRuntimeEnv {
            cancellation,
            tasks,
            blocking,
            clock,
            prepared_clock,
            rayon_cpu,
            diagnostics,
            event_ring,
            task_admission: env_task_admission,
        });

        let error_store = ErrorDetailStore {
            subsystem: MandrillSubsystem::Runtime,
            status: MandrillStatus::Ok,
            trace_id_hi: 0,
            trace_id_lo: 0,
            span_id: 0,
            buffer: error_buffer,
        };

        Ok(Box::new(Self {
            budget: *cfg,
            memory,
            regions,
            tokio_owner: Some(runtime_owner),
            env: Some(env),
            last_error: Some(Mutex::new(error_store)),
            effect_ops: Some(effect_ops),
            tokio_ops: TokioOpsState::new(),
            rayon_ops: RayonOpsState::new(),
            web,
            http,
            html,
            sql,
            identity,
            cms,
            otel,
            event_payloads,
            suspense_sessions: Arc::new(StandaloneSuspenseStore::new()),
        }))
    }

    /// Derive a default per-slot regional byte ceiling from verified `region_bytes` inside `R`
    /// partitioned across configured `tokio_task_admission` slots (zero magic numbers).
    pub(crate) fn default_region_slot_cap(
        &self,
        region_bytes: u64,
    ) -> Result<usize, MandrillStatus> {
        if region_bytes == 0 {
            return Err(MandrillStatus::SubsystemDisabled);
        }
        let slots = u64::from(self.budget.tokio_task_admission.max(1));
        let cap = (region_bytes / slots).max(1);
        usize::try_from(cap).map_err(|_| MandrillStatus::InvalidConfig)
    }

    /// Record a structured diagnostic in the regional error-detail buffer.
    pub(crate) fn record_error(
        &self,
        subsystem: MandrillSubsystem,
        status: MandrillStatus,
        msg: &str,
    ) {
        if let Some(lock) = &self.last_error {
            let mut store = lock
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            store.record(subsystem, status, 0, 0, 0, msg);
        }
    }

    /// Read the most recent structured diagnostic detail.
    pub(crate) fn last_error_detail(&self) -> Option<MandrillErrorDetail> {
        let lock = self.last_error.as_ref()?;
        let store = lock
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        Some(store.as_detail())
    }

    /// Block the calling SBCL `sb-thread` worker until `1..=out.len()` events arrive or timeout.
    pub(crate) fn wait_batch(
        &self,
        out: &mut [MandrillEvent],
        timeout: Duration,
    ) -> (MandrillStatus, usize) {
        let Some(env) = &self.env else {
            return (MandrillStatus::Closed, 0);
        };
        env.event_ring.wait_batch(out, timeout)
    }

    /// Submit a round-trip diagnostic ping executed on Tokio as an `Effect<(), QueueError, R>`,
    /// completing on the regional `PreparedQueue` event ring (zero Tokio -> SBCL callbacks).
    pub(crate) fn submit_ping(&self, op_id: u64, aux_id: u64) -> MandrillStatus {
        let Some(env) = &self.env else {
            return MandrillStatus::Closed;
        };
        let Ok(queue) = env.event_ring.try_clone_queue() else {
            self.record_error(
                MandrillSubsystem::Runtime,
                MandrillStatus::NoSlot,
                "failed to retain event ring queue for ping",
            );
            return MandrillStatus::NoSlot;
        };
        let event = MandrillEvent {
            kind: MandrillEventKind::PingComplete as u32,
            status: MandrillStatus::Ok.as_i32(),
            op_id,
            resource_id: 0,
            aux_id,
            flags: 0,
            payload_len: 0,
            payload_ptr: core::ptr::null(),
            trace_id_hi: 0,
            trace_id_lo: 0,
        };
        let effect_prog = EventRing::push_effect::<MandrillRuntimeEnv>(queue, event);
        let env_clone = Arc::clone(env);
        let Some(rt) = &self.tokio_owner else {
            return MandrillStatus::Closed;
        };
        env.spawn_tracked(rt, async move {
            let outcome = effect! { run; program: effect_prog, environment: env_clone, }.await;
            let _ = matches!(outcome, Exit::Success(()));
        })
    }

    /// Enqueue a `LifespanShutdown` event and trigger cooperative cancellation.
    pub(crate) fn request_shutdown(&self) -> MandrillStatus {
        let Some(env) = &self.env else {
            return MandrillStatus::Closed;
        };
        let _ = env.cancellation.request();
        let Ok(queue) = env.event_ring.try_clone_queue() else {
            return MandrillStatus::Closed;
        };
        let event = MandrillEvent {
            kind: MandrillEventKind::LifespanShutdown as u32,
            status: MandrillStatus::Ok.as_i32(),
            op_id: 0,
            resource_id: 0,
            aux_id: 0,
            flags: 0,
            payload_len: 0,
            payload_ptr: core::ptr::null(),
            trace_id_hi: 0,
            trace_id_lo: 0,
        };
        if let Some(rt) = &self.tokio_owner {
            let _ = env.spawn_tracked(rt, async move {
                let _ = EventRing::push_async(queue, event).await;
            });
        }
        MandrillStatus::Ok
    }

    /// Capture a live regional memory accounting snapshot across all active partitions.
    #[must_use]
    pub(crate) fn memory_stats(&self) -> MandrillMemoryStats {
        let report = self.memory.report();
        let mut active_payload: u64 = 0;
        let mut active_backing: u64 = 0;
        let mut active_allocations: u64 = 0;
        let mut rejected_allocations: u64 = 0;
        for &region in &self.regions {
            if let Ok(usage) = self.memory.usage(region) {
                active_payload = active_payload
                    .saturating_add(u64::try_from(usage.active_payload.get()).unwrap_or(u64::MAX));
                active_backing = active_backing
                    .saturating_add(u64::try_from(usage.active_backing.get()).unwrap_or(u64::MAX));
                active_allocations = active_allocations
                    .saturating_add(u64::try_from(usage.active_allocations).unwrap_or(u64::MAX));
                rejected_allocations = rejected_allocations
                    .saturating_add(u64::try_from(usage.rejected_allocations).unwrap_or(u64::MAX));
            }
        }
        let (program_live_payload_bytes, aws_lc_allocation_calls) = program_allocator_counters();
        MandrillMemoryStats {
            root_committed_bytes: u64::try_from(report.committed.get()).unwrap_or(u64::MAX),
            active_payload_bytes: active_payload,
            active_backing_bytes: active_backing,
            active_allocations,
            rejected_allocations,
            program_live_payload_bytes,
            aws_lc_allocation_calls,
        }
    }

    /// Deterministic reverse-order teardown auditing 0 leaked bytes / 0 unsettled handles.
    pub(crate) fn destroy(mut self) -> MandrillShutdownReport {
        // 1. Stop inbound HTTP/WS traffic and clear higher-level subsystem state in reverse order.
        if let Some(http) = self.http.take() {
            http.shutdown();
            drop(http);
        }
        self.cms.clear_all();
        self.identity.clear_all();
        self.otel.clear_all();
        self.suspense_sessions.clear_all();
        if let Some(html) = self.html.take() {
            html.clear_all();
            drop(html);
        }
        if let Some(web) = self.web.take() {
            web.clear_all();
            drop(web);
        }

        // 2. Roll back lingering SQL transactions and close SQL pools on Tokio.
        if let Some(rt) = self.tokio_owner.as_ref() {
            let sql = Arc::clone(&self.sql);
            rt.block_on(async move {
                sql.shutdown_async().await;
            });
        }

        // 3. Cancel root tree, close event ring, and drain Tokio/Blocking/Rayon providers.
        if let Some(env) = self.env.take() {
            let _ = env.cancellation.request();
            env.event_ring.shutdown();

            let task_drain = env.tasks.stop().ok();
            let blocking_drain = env.blocking.stop().ok();
            let rayon_drain = env.rayon_cpu.as_ref().and_then(|cpu| cpu.stop().ok());

            if let Some(rt) = self.tokio_owner.as_ref() {
                rt.block_on(async move {
                    if let Some(drain) = task_drain {
                        let _ = drain.wait().await;
                    }
                    if let Some(drain) = blocking_drain {
                        let _ = drain.wait().await;
                    }
                    if let Some(drain) = rayon_drain {
                        let _ = drain.wait().await;
                    }
                });
            }
            let instrumentation_defects = env.diagnostics.drain();
            let discarded_defects = env.diagnostics.discarded();
            if !instrumentation_defects.is_empty() || discarded_defects > 0 {
                tracing::warn!(
                    target: "mandrill.runtime.shutdown",
                    defect_count = instrumentation_defects.len(),
                    discarded_defects,
                    "drained runtime instrumentation diagnostics during shutdown"
                );
            }
            drop(env);
        }

        // 4. Release core ops, payloads, error-detail buffer, and Tokio runtime handle.
        if let Some(ops) = self.effect_ops.take() {
            ops.clear_all();
            drop(ops);
        }
        self.tokio_ops.clear_all();
        self.rayon_ops.clear_all();
        self.event_payloads.clear_all();
        drop(self.last_error.take());
        drop(self.tokio_owner.take());

        // 5. Close root Memory admission and audit EVERY partition for 0 leaks / 0 unsettled handles.
        self.memory.close();
        let mut leaked_bytes: u64 = 0;
        let mut unsettled_handles: u64 = 0;
        for &region in &self.regions {
            if let Ok(usage) = self.memory.usage(region) {
                leaked_bytes = leaked_bytes
                    .saturating_add(u64::try_from(usage.active_payload.get()).unwrap_or(u64::MAX));
                unsettled_handles = unsettled_handles
                    .saturating_add(u64::try_from(usage.active_allocations).unwrap_or(u64::MAX));
            }
        }
        let audited_partitions = u32::try_from(self.regions.len()).unwrap_or(u32::MAX);
        let status = if leaked_bytes == 0 && unsettled_handles == 0 {
            MandrillStatus::Ok
        } else {
            MandrillStatus::InternalDefect
        };

        MandrillShutdownReport {
            leaked_bytes,
            unsettled_handles,
            audited_partitions,
            status: status.as_i32(),
        }
    }
}
