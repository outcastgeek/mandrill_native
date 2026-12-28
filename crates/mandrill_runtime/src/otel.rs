//! Thin C-ABI bridge over `crates/effect_otel` + `crates/effect_tracing` + `Effect<A, E, R>`:
//! - Delegates hot-swappable dispatch, `::`-boundary filtering, and console/JSON log sink directly
//!   to `effect_tracing::{SharedDispatch, TargetFilter, FilterLogSink}` + `effect_otel::FilterSinkLayer`
//! - Delegates spans, attributes, events, status, links, correlated logs, and W3C `traceparent`
//!   propagation directly to `effect_otel::{OtelBackend, Propagation, OtelMetricRecorder}`
//! - Owns only regional handle mapping (`FixedIndex<u64, (SpanId, OtelContext)>`), C-ABI config
//!   validation, `PreparedExport` batch encoding, and framed `otel! { start; ... }` / `otel! { close; ... }`.

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillStatus};
use crate::effect_transport::EffectTransportState;
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::{REGION_OTEL, REGION_TRACING};
use crate::runtime::{MandrillRuntimeEnv, SubsystemLogEmitter};
use effect::memory::{
    Bytes, FixedIndex, FramePool, MemoryError, MetadataLock, PreparedMemory, RegionId, RunFrames,
};
use effect::{
    Console, ConsoleChannel, Defect, Diagnostics, Effect, Exit, JsonWriter, JsonWriterPolicy,
    LogLevel, Logger, MetricDescriptor, MetricDomain, MetricKind, MetricLabels, MetricName,
    MetricRecorder, MetricSample, MetricValue, PreparedTraceAnnotations, PreparedTraceCapacity,
    PreparedTraceContext, PreparedTracePool, SpanId, SpanOutcome, StandardConsole, Tracer, effect,
    effect_future, effect_map, effect_map_error, effect_on_interrupt, effect_recover,
    effect_sandbox, effect_sync, memory_write,
};
use effect_otel::native::{
    BaggagePropagator, InstrumentationScope, OTelSdkError, OTelSdkResult, Resource, Sampler,
    SpanLimits, Temporality, TextMapCompositePropagator, TraceContextPropagator,
    metrics::data::ScopeMetrics,
};
use effect_otel::{
    BorrowedProviders, ExportBuffer, FilterSinkLayer, KeyValue, LatencyUnit, Level, Link,
    LogRouting, MetricDefinition, MetricPolicy, NativeError, NativeInstrument,
    NativeInstrumentKind, OtelBackend, OtelBackendStorage, OtelContext, OtelMetricError,
    OtelMetricRecorder, OwnedProviders, PreparedBatchLimits, PreparedExport, PreparedExportBatch,
    PreparedExportCapacity, PreparedProviderLimits, Propagation, ProviderFactories, Redaction,
    ShutdownPolicy, Signal, SpanKind, Status, TracingStorage, Value, otel,
    parse_w3c_traceparent_ids, validate_w3c_traceparent,
};
use effect_server::partition_demand::layout_envelope;
use effect_tracing::native::{Dispatch, rebuild_interest_cache};
use effect_tracing::{
    FilterLogSink, PreparedSpanAnnotations, PreparedTracingCapacity, SharedDispatch, TargetFilter,
    TracingBackend,
};
use std::collections::BTreeMap;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::time::Duration;

/// Exact control-frame count per `TracingFoundation`: `TracingStorage::prepare` +
/// `TracingBackend::prepare` + `logger_prepared` + `tracer_prepared` + `Propagation` +
/// `OtelBackend` server/tracer hooks with atomic reconfiguration headroom.
const FOUNDATION_CONTROL_FRAMES: usize = 12;

/// Bounded per-span regional metadata sizes for prepared `TracingBackend` + `PreparedTracePool`.
const PREPARED_SPAN_NAME_BYTES: usize = 128;
const PREPARED_SPAN_ANNOTATIONS: usize = 8;
const PREPARED_SPAN_ANNOTATION_BYTES: usize = 256;

/// Fixed UTF-8 stack buffer capacity for `service_name` metadata (zero heap `String`).
const MAX_SERVICE_NAME_BYTES: usize = 256;

/// Fixed-capacity UTF-8 stack slot for `service_name` (zero global-heap `String`).
#[derive(Clone, Copy)]
struct ServiceNameSlot {
    buf: [u8; MAX_SERVICE_NAME_BYTES],
    len: usize,
}

impl ServiceNameSlot {
    fn new(raw: &str) -> Self {
        let mut buf = [0_u8; MAX_SERVICE_NAME_BYTES];
        let mut end = raw.len().min(MAX_SERVICE_NAME_BYTES);
        while end > 0 && !raw.is_char_boundary(end) {
            end -= 1;
        }
        if let (Some(dst), Some(src)) = (buf.get_mut(..end), raw.as_bytes().get(..end)) {
            dst.copy_from_slice(src);
        }
        Self { buf, len: end }
    }

    fn as_str(&self) -> &str {
        self.buf
            .get(..self.len)
            .and_then(|bytes| core::str::from_utf8(bytes).ok())
            .unwrap_or(DEFAULT_SERVICE_NAME)
    }
}

/// Standard OpenTelemetry defaults when `OtelRuntimeConfig::default()` is initialized on boot.
const DEFAULT_SERVICE_NAME: &str = "mandrill-runtime";
const DEFAULT_SHUTDOWN_BUDGET_MS: u64 = 5_000;
const DEFAULT_BATCH_QUEUE: u32 = 256;
const DEFAULT_BATCH_SIZE: u32 = 64;

const SECRET_TELEMETRY_KEYS: &[&str] = &[
    "authorization",
    "cookie",
    "set-cookie",
    "password",
    "passwd",
    "secret",
    "api_key",
    "apikey",
    "token",
    "access_token",
    "refresh_token",
    "x-api-key",
    "credential",
    "private_key",
];

fn is_forbidden_telemetry_key(key: &str) -> bool {
    SECRET_TELEMETRY_KEYS
        .iter()
        .any(|forbidden| key.eq_ignore_ascii_case(forbidden))
}

/// Exporter transport mode configured via `mandrill_otel_configure_runtime`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ExporterKind {
    RingOnly = 0,
    Console = 1,
    Json = 2,
    Otlp = 3,
}

impl ExporterKind {
    const fn parse(raw: u32) -> Result<Self, MandrillStatus> {
        match raw {
            0 => Ok(Self::RingOnly),
            1 => Ok(Self::Console),
            2 => Ok(Self::Json),
            3 => Ok(Self::Otlp),
            _ => Err(MandrillStatus::InvalidConfig),
        }
    }

    const fn as_str(self) -> &'static str {
        match self {
            Self::RingOnly => "ring_only",
            Self::Console => "console",
            Self::Json => "json",
            Self::Otlp => "otlp",
        }
    }
}

const fn parse_log_routing(raw: u32) -> Result<LogRouting, MandrillStatus> {
    match raw {
        0 => Ok(LogRouting::NativeEventsAsLogs),
        1 => Ok(LogRouting::EffectLogsOnly),
        _ => Err(MandrillStatus::InvalidConfig),
    }
}

const fn log_routing_str(routing: LogRouting) -> &'static str {
    match routing {
        LogRouting::NativeEventsAsLogs => "native_events_as_logs",
        LogRouting::EffectLogsOnly => "effect_logs_only",
    }
}

/// Runtime telemetry configuration supplied by `mandrill_otel_configure_runtime`.
#[derive(Clone)]
pub struct OtelRuntimeConfig {
    pub service_name: String,
    pub filter_directives: String,
    pub otlp_endpoint: String,
    pub log_routing: u32,
    pub exporter_kind: u32,
    pub shutdown_budget_ms: u64,
    pub batch_queue: u32,
    pub batch_size: u32,
    pub flags: u32,
}

impl Default for OtelRuntimeConfig {
    fn default() -> Self {
        Self {
            service_name: String::from(DEFAULT_SERVICE_NAME),
            filter_directives: String::from("info"),
            otlp_endpoint: String::new(),
            log_routing: 0,
            exporter_kind: 0,
            shutdown_budget_ms: DEFAULT_SHUTDOWN_BUDGET_MS,
            batch_queue: DEFAULT_BATCH_QUEUE,
            batch_size: DEFAULT_BATCH_SIZE,
            flags: 0x08, // flush_before_shutdown = true
        }
    }
}

struct ValidatedRuntimeConfig {
    service_name: String,
    otlp_endpoint: String,
    log_routing: LogRouting,
    exporter_kind: ExporterKind,
    shutdown_policy: ShutdownPolicy,
    otlp_timeout: Duration,
    batch_queue: NonZeroUsize,
    batch_size: NonZeroUsize,
    trace_event_ring: bool,
    console_output: bool,
    json_format: bool,
    parsed_filter: TargetFilter,
}

/// Validate OTLP/HTTP endpoint matching ACL2 Domain 14 `tp-otlp-endpoint-valid-p` 1:1:
/// trimmed string begins with `http://` or `https://`, has non-empty authority (char after
/// scheme is not `/`), and contains strictly printable non-whitespace ASCII (`33..=126`).
fn is_valid_otlp_endpoint(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.is_empty() || !trimmed.bytes().all(|b| (33..=126).contains(&b)) {
        return false;
    }
    trimmed
        .strip_prefix("http://")
        .or_else(|| trimmed.strip_prefix("https://"))
        .is_some_and(|rest| !rest.is_empty() && !rest.starts_with('/'))
}

/// Validate `(exporter_kind, endpoint)` matching ACL2 `validate-otlp-exporter-endpoint` 1:1.
fn validate_otlp_endpoint(kind: ExporterKind, raw: &str) -> BridgeResult<String> {
    let trimmed = raw.trim();
    if kind == ExporterKind::Otlp {
        if !is_valid_otlp_endpoint(raw) {
            return Err((
                MandrillStatus::InvalidConfig,
                "OTLP endpoint must be a printable http:// or https:// URL with authority",
            ));
        }
        return Ok(trimmed.trim_end_matches('/').to_owned());
    }
    if trimmed.is_empty() {
        return Ok(String::new());
    }
    if !is_valid_otlp_endpoint(raw) {
        return Err((
            MandrillStatus::InvalidConfig,
            "otlp_endpoint must be empty or a valid http:// or https:// URL",
        ));
    }
    Ok(trimmed.trim_end_matches('/').to_owned())
}

/// Resolve canonical OTLP/HTTP signal URL matching ACL2 `tp-otlp-signal-path` 1:1.
fn otlp_signal_url(base: &str, signal: Signal) -> String {
    let suffix = match signal {
        Signal::Traces => "/v1/traces",
        Signal::Logs => "/v1/logs",
        Signal::Metrics => "/v1/metrics",
    };
    let clean = base.trim().trim_end_matches('/');
    if clean.ends_with(suffix) {
        clean.to_owned()
    } else {
        let mut url = String::with_capacity(clean.len() + suffix.len());
        url.push_str(clean);
        url.push_str(suffix);
        url
    }
}

impl ValidatedRuntimeConfig {
    fn validate(cfg: &OtelRuntimeConfig) -> BridgeResult<Self> {
        let service_name = cfg.service_name.trim();
        if service_name.is_empty() {
            return Err((MandrillStatus::InvalidConfig, "otel service_name must not be empty"));
        }
        let log_routing = parse_log_routing(cfg.log_routing)
            .map_err(|st| (st, "invalid otel log_routing (expected 0 or 1)"))?;
        let exporter_kind = ExporterKind::parse(cfg.exporter_kind)
            .map_err(|st| (st, "invalid otel exporter_kind (expected 0..=3)"))?;
        let otlp_endpoint = validate_otlp_endpoint(exporter_kind, &cfg.otlp_endpoint)?;
        if cfg.shutdown_budget_ms == 0 {
            return Err((MandrillStatus::InvalidConfig, "otel shutdown_budget_ms must be > 0"));
        }
        let shutdown_policy = ShutdownPolicy::new(
            Duration::from_millis(cfg.shutdown_budget_ms),
            (cfg.flags & 8) != 0,
        )
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid otel ShutdownPolicy"))?;
        let otlp_timeout = Duration::from_millis(cfg.shutdown_budget_ms.min(5_000));
        let batch_queue = usize::try_from(cfg.batch_queue)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, "otel batch_queue must be > 0"))?;
        let batch_size = usize::try_from(cfg.batch_size)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, "otel batch_size must be > 0"))?;
        if batch_size > batch_queue {
            return Err((MandrillStatus::InvalidConfig, "otel batch_size exceeds batch_queue"));
        }
        let parsed_filter = TargetFilter::parse(&cfg.filter_directives)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid otel tracing filter directives"))?;
        Ok(Self {
            service_name: service_name.to_owned(),
            otlp_endpoint,
            log_routing,
            exporter_kind,
            shutdown_policy,
            otlp_timeout,
            batch_queue,
            batch_size,
            trace_event_ring: (cfg.flags & 1) != 0,
            console_output: (cfg.flags & 2) != 0 || exporter_kind == ExporterKind::Console,
            json_format: (cfg.flags & 4) != 0 || exporter_kind == ExporterKind::Json,
            parsed_filter,
        })
    }
}

/// Lock-free atomic export counters paired with `PreparedExport::discarded_{batches,records}`.
#[derive(Default)]
struct ExportCounters {
    batches: [AtomicU64; 3],
    records: [AtomicU64; 3],
    final_disc_batches: [AtomicUsize; 3],
    final_disc_records: [AtomicUsize; 3],
    shutdown_completed: AtomicBool,
}

impl ExportCounters {
    const fn idx(signal: Signal) -> usize {
        match signal {
            Signal::Traces => 0,
            Signal::Logs => 1,
            Signal::Metrics => 2,
        }
    }

    fn note_encoded(&self, signal: Signal, count: usize) {
        if let Some(slot) = self.records.get(Self::idx(signal)) {
            slot.fetch_add(u64::try_from(count).unwrap_or(u64::MAX), Ordering::Relaxed);
        }
    }

    fn note_sent(&self, signal: Signal) {
        if let Some(slot) = self.batches.get(Self::idx(signal)) {
            slot.fetch_add(1, Ordering::Relaxed);
        }
    }

    fn record_final_discards(&self, export: &PreparedExport) {
        for sig in [Signal::Traces, Signal::Logs, Signal::Metrics] {
            let i = Self::idx(sig);
            if let Some(b) = self.final_disc_batches.get(i) {
                b.store(export.discarded_batches(sig), Ordering::Release);
            }
            if let Some(r) = self.final_disc_records.get(i) {
                r.store(export.discarded_records(sig), Ordering::Release);
            }
        }
        self.shutdown_completed.store(true, Ordering::Release);
    }
}

/// Regional foundation prepared before `Arc<MandrillRuntimeEnv>` for `HasLogger` and `HasTracer`.
pub struct TracingFoundation {
    controls: FramePool<'static>,
    storage: TracingStorage,
    _tracing_backend: TracingBackend,
    otel_region: RegionId,
    span_cap: NonZeroUsize,
}

/// Prepare `TracingStorage`, regional prepared `TracingBackend`, `Logger`, and `Tracer`
/// in `REGION_TRACING`/`REGION_OTEL` with quiet `LogLevel::Info` SRE default.
pub fn prepare_tracing_foundation(
    memory: &PreparedMemory<'static>,
    otel_bytes: u64,
    tracing_bytes: u64,
    task_admission: u32,
    diagnostics: &Diagnostics,
    dispatch_slot: &SharedDispatch,
) -> BridgeResult<(Logger, Tracer, Option<TracingFoundation>)> {
    if otel_bytes == 0 && tracing_bytes == 0 {
        return Ok((
            Logger::new(LogLevel::Error, diagnostics.clone(), |a| Ok(a.clone()), |_| Ok(())),
            Tracer::new(diagnostics.clone(), |a| Ok(a.clone()), |_| Ok(None), |_| Ok(())),
            None,
        ));
    }
    let map_mem = |e: MemoryError| (map_memory_status(e), "otel/tracing regional preparation failed");
    let tracing_region = if tracing_bytes > 0 { REGION_TRACING } else { REGION_OTEL };
    let otel_region = if otel_bytes > 0 { REGION_OTEL } else { REGION_TRACING };
    let span_cap = usize::try_from(task_admission)
        .ok()
        .and_then(NonZeroUsize::new)
        .unwrap_or(NonZeroUsize::MIN);
    let ctrl_layout = layout_envelope(&[
        TracingStorage::control_frame_layout(),
        TracingBackend::logger_prepared_control_frame_layout(&redact_prepared_trace_annotations),
        TracingBackend::tracer_prepared_control_frame_layout(&redact_prepared_span_annotations),
        OtelBackend::control_frame_layout(),
        Propagation::control_frame_layout::<TextMapCompositePropagator>(),
    ])
    .map_err(map_mem)?;
    let controls = memory
        .frames(tracing_region, FOUNDATION_CONTROL_FRAMES, ctrl_layout)
        .map_err(map_mem)?;
    let storage =
        TracingStorage::prepare(&controls, memory, tracing_region, span_cap).map_err(map_mem)?;
    let prepared_cap = PreparedTracingCapacity {
        spans: span_cap,
        name_bytes: Bytes::new(PREPARED_SPAN_NAME_BYTES),
        annotations: PREPARED_SPAN_ANNOTATIONS,
        annotation_bytes: Bytes::new(PREPARED_SPAN_ANNOTATION_BYTES),
    };
    let trace_snapshots = span_cap
        .get()
        .checked_mul(2)
        .ok_or((MandrillStatus::InvalidConfig, "tracing snapshot count overflow"))?;
    let trace_pool_cap = PreparedTraceCapacity {
        snapshots: trace_snapshots,
        annotations: PREPARED_SPAN_ANNOTATIONS,
        bytes_per_snapshot: Bytes::new(PREPARED_SPAN_NAME_BYTES + PREPARED_SPAN_ANNOTATION_BYTES),
    };
    let prepared_backend = TracingBackend::prepare(
        dispatch_slot.as_dispatch(),
        &controls,
        memory,
        tracing_region,
        prepared_cap,
        diagnostics.clone(),
        Level::INFO,
    )
    .map_err(map_mem)?;
    let trace_pool =
        PreparedTracePool::prepare(memory, tracing_region, trace_pool_cap).map_err(map_mem)?;
    let logger = prepared_backend
        .logger_prepared(LogLevel::Info, trace_pool, redact_prepared_trace_annotations)
        .map_err(map_mem)?;
    let tracer = prepared_backend
        .tracer_prepared(redact_prepared_span_annotations)
        .map_err(map_mem)?;
    Ok((
        logger,
        tracer,
        Some(TracingFoundation {
            controls,
            storage,
            _tracing_backend: prepared_backend,
            otel_region,
            span_cap,
        }),
    ))
}

struct ActiveOtelRuntime {
    owned: OwnedProviders,
    borrowed: BorrowedProviders,
    export: Arc<PreparedExport>,
    backend: OtelBackend,
    metrics: OtelMetricRecorder,
    propagation: Propagation,
    service_name: ServiceNameSlot,
    exporter_kind: ExporterKind,
    log_routing: LogRouting,
}

/// Thin C-ABI state bridging `effect_otel` + `effect_tracing` for `MandrillRuntimeInner`.
pub struct OtelState {
    env: Arc<MandrillRuntimeEnv>,
    effect_transport: Arc<EffectTransportState>,
    enabled: bool,
    metric_cap: NonZeroUsize,
    sink: Arc<FilterLogSink>,
    dispatch_slot: SharedDispatch,
    foundation: MetadataLock<Option<TracingFoundation>>,
    live: Arc<MetadataLock<Option<ActiveOtelRuntime>>>,
    counters: Arc<ExportCounters>,
    spans: MetadataLock<Option<FixedIndex<'static, u64, (SpanId, OtelContext)>>>,
    last_config_meta: MetadataLock<(ServiceNameSlot, ExporterKind, LogRouting)>,
    next_handle: AtomicU64,
    spans_ended: AtomicU64,
    logs_emitted: AtomicU64,
}

/// Parameters for preparing `OtelState`.
pub struct OtelPrepareArgs {
    pub env: Arc<MandrillRuntimeEnv>,
    pub effect_transport: Arc<EffectTransportState>,
    pub otel_bytes: u64,
    pub tracing_bytes: u64,
    pub diagnostic_capacity: u32,
    pub foundation: Option<TracingFoundation>,
    pub dispatch_slot: SharedDispatch,
}

impl OtelState {
    /// Prepare `OtelState` and regional span handle slab, then boot default `OwnedProviders`.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        args: OtelPrepareArgs,
    ) -> BridgeResult<Self> {
        let OtelPrepareArgs {
            env,
            effect_transport,
            otel_bytes,
            tracing_bytes,
            diagnostic_capacity,
            foundation,
            dispatch_slot,
        } = args;
        let enabled = otel_bytes > 0 || tracing_bytes > 0;
        let max_logs = usize::try_from(diagnostic_capacity).unwrap_or(1).max(1);
        let metric_cap = NonZeroUsize::new(max_logs).unwrap_or(NonZeroUsize::MIN);
        let spans = if let Some(ref f) = foundation {
            let alloc = memory
                .allocator(f.otel_region)
                .map_err(|e| (map_memory_status(e), "otel span index allocator failed"))?;
            Some(
                FixedIndex::prepare(alloc, f.span_cap.get())
                    .map_err(|e| (map_memory_status(e), "otel regional span FixedIndex refused"))?,
            )
        } else {
            None
        };
        let state = Self {
            env,
            effect_transport,
            enabled,
            metric_cap,
            sink: Arc::new(FilterLogSink::new(max_logs, is_forbidden_telemetry_key)),
            dispatch_slot,
            foundation: MetadataLock::new(foundation),
            live: Arc::new(MetadataLock::new(None)),
            counters: Arc::new(ExportCounters::default()),
            spans: MetadataLock::new(spans),
            last_config_meta: MetadataLock::new((
                ServiceNameSlot::new(DEFAULT_SERVICE_NAME),
                ExporterKind::RingOnly,
                LogRouting::NativeEventsAsLogs,
            )),
            next_handle: AtomicU64::new(1),
            spans_ended: AtomicU64::new(0),
            logs_emitted: AtomicU64::new(0),
        };
        if enabled {
            state.configure_runtime(memory, &OtelRuntimeConfig::default())?;
        }
        Ok(state)
    }

    fn build_subsystem_log_emitter(&self) -> SubsystemLogEmitter {
        let sink = Arc::clone(&self.sink);
        let live = Arc::clone(&self.live);
        let env_weak = Arc::downgrade(&self.env);
        Arc::new(move |level: Level, target: &str, message: &str| {
            if !sink.allows(target, level) {
                return;
            }
            let ctx = env_weak.upgrade().and_then(|env| {
                let (hi, lo, sid) = env.current_trace_ids();
                (hi != 0 || lo != 0)
                    .then(|| OtelContext::from_trace_ids(hi, lo, sid.max(1), 0x01))
            });
            live.with(|slot| {
                if let Some(active) = slot.as_ref() {
                    let _ = active
                        .backend
                        .emit_correlated_log(level, target, message, ctx.as_ref());
                }
            });
        })
    }

    /// Clone the live `OtelBackend` and `Propagation` when `OTel` providers are active
    /// so HTTP/server and span-link workflows can compose `effect_otel` directly.
    #[must_use]
    pub(crate) fn active_backend_and_propagation(&self) -> Option<(OtelBackend, Propagation)> {
        if !self.enabled {
            return None;
        }
        self.live.with(|slot| {
            let active = slot.as_ref()?;
            let backend = active.backend.try_clone().ok()?;
            let propagation = active.propagation.try_clone().ok()?;
            Some((backend, propagation))
        })
    }

    const fn require_enabled(&self) -> BridgeResult<()> {
        if self.enabled {
            Ok(())
        } else {
            Err((MandrillStatus::SubsystemDisabled, "otel/tracing subsystem disabled"))
        }
    }

    fn refresh_active_trace_ids(&self) {
        let latest = self.spans.with(|opt| {
            opt.as_ref()
                .and_then(|idx| idx.entries().last())
                .and_then(|(_, (_, ctx))| ctx.trace_ids())
                .map_or((0, 0, 0), |(hi, lo, sid, _)| (hi, lo, sid))
        });
        self.env.set_active_trace_ids(latest.0, latest.1, latest.2);
    }

    fn with_active<R>(&self, f: impl FnOnce(&ActiveOtelRuntime) -> BridgeResult<R>) -> BridgeResult<R> {
        self.require_enabled()?;
        self.live.with(|slot| {
            let active = slot
                .as_ref()
                .ok_or((MandrillStatus::Closed, "otel providers shut down"))?;
            f(active)
        })
    }

    /// Reconfigure live `OwnedProviders`, `PreparedExport`, `OtelBackend`, and `FilterLogSink`.
    pub fn configure_runtime(
        &self,
        memory: &PreparedMemory<'static>,
        cfg: &OtelRuntimeConfig,
    ) -> BridgeResult<()> {
        self.require_enabled()?;
        let valid = ValidatedRuntimeConfig::validate(cfg)?;
        if self.live.with(|slot| slot.is_some()) {
            self.shutdown_providers()?;
        }
        let (controls, storage, otel_region, span_cap) = self.foundation.with(|slot| {
            let f = slot
                .as_ref()
                .ok_or((MandrillStatus::Closed, "otel foundation shut down"))?;
            Ok((
                f.controls
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "otel control frame clone refused"))?,
                f.storage
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "TracingStorage clone refused"))?,
                f.otel_region,
                f.span_cap,
            ))
        })?;
        let (export, bytes_per_batch) = self.build_prepared_export(memory, otel_region, &valid)?;
        let factories = build_provider_factories(
            &valid,
            span_cap,
            self.metric_cap,
            Bytes::new(bytes_per_batch),
            Arc::clone(&export),
        )?;
        let start_prog = otel! { start; factories: factories, shutdown: valid.shutdown_policy, };
        let owned = match self
            .env
            .block_on_framed(&start_prog)
            .map_err(|e| (map_memory_status(e), "OwnedProviders::start frame refused"))?
        {
            Exit::Success(o) => o,
            Exit::Interrupted => return Err((MandrillStatus::Cancelled, "OTel startup interrupted")),
            Exit::Fail(_) | Exit::Die(_) | Exit::FinalizationFailed(_) => {
                return Err((MandrillStatus::InternalDefect, "OTel startup failed"));
            }
        };
        let (active, dispatch) =
            self.assemble_active_runtime(owned, export, &controls, &storage, &valid)?;
        self.sink
            .apply_filter(valid.parsed_filter, valid.console_output, valid.json_format);
        self.env.event_ring.set_trace_enabled(valid.trace_event_ring);
        self.counters.shutdown_completed.store(false, Ordering::Release);
        self.last_config_meta.with(|m| {
            *m = (
                ServiceNameSlot::new(&valid.service_name),
                valid.exporter_kind,
                valid.log_routing,
            );
        });
        self.live.with(|slot| *slot = Some(active));
        self.dispatch_slot.swap(dispatch);
        self.env
            .set_subsystem_log_emitter(Some(self.build_subsystem_log_emitter()));
        Ok(())
    }

    fn build_prepared_export(
        &self,
        memory: &PreparedMemory<'static>,
        otel_region: RegionId,
        valid: &ValidatedRuntimeConfig,
    ) -> BridgeResult<(Arc<PreparedExport>, usize)> {
        let usage = memory
            .usage(otel_region)
            .map_err(|e| (map_memory_status(e), "otel region usage query failed"))?;
        let avail = usage.committed.get().saturating_sub(usage.active_backing.get());
        let batch_slots = NonZeroUsize::MIN.saturating_add(2);
        // Reserve 75% of REGION_OTEL headroom when OTLP is active so `effect::HttpTransport`
        // sub-regions carve cleanly inside REGION_OTEL alongside staged export batches.
        let divisor = if valid.exporter_kind == ExporterKind::Otlp {
            batch_slots.get() * 4
        } else {
            batch_slots.get() * 2
        };
        let bytes_per_batch = avail / divisor;
        if bytes_per_batch == 0 {
            return Err((MandrillStatus::MemoryUnderbudget, "otel region underbudget for export"));
        }
        let (c_enc, c_send) = (Arc::clone(&self.counters), Arc::clone(&self.counters));
        let (svc, kind) = (valid.service_name.clone(), valid.exporter_kind);
        let otlp_base = valid.otlp_endpoint.clone();
        let otlp_timeout = valid.otlp_timeout;
        let transport = Arc::clone(&self.effect_transport);
        PreparedExport::prepare(
            memory,
            otel_region,
            PreparedExportCapacity {
                batches: batch_slots,
                bytes_per_batch: Bytes::new(bytes_per_batch),
            },
            move |batch, writer| {
                encode_prepared_batch(batch, writer, &svc, kind, bytes_per_batch, &c_enc)
            },
            move |signal, payload| {
                if kind == ExporterKind::Otlp {
                    let url = otlp_signal_url(&otlp_base, signal);
                    let sig_code = match signal {
                        Signal::Traces => 0,
                        Signal::Logs => 1,
                        Signal::Metrics => 2,
                    };
                    match transport.dispatch_otlp_batch(sig_code, &url, payload, otlp_timeout) {
                        Ok(status) if (200..=299).contains(&status) => {
                            c_send.note_sent(signal);
                            Ok(())
                        }
                        Ok(status) => Err(OTelSdkError::InternalFailure(format!(
                            "OTLP collector returned HTTP {status}"
                        ))),
                        Err(st) => Err(OTelSdkError::InternalFailure(format!(
                            "OTLP HttpTransport failed with status {}",
                            st.as_i32()
                        ))),
                    }
                } else {
                    c_send.note_sent(signal);
                    if matches!(kind, ExporterKind::Console | ExporterKind::Json)
                        && let Ok(text) = core::str::from_utf8(payload)
                    {
                        let _ = StandardConsole.write(ConsoleChannel::Error, text);
                    }
                    Ok(())
                }
            },
        )
        .map(|exp| (Arc::new(exp), bytes_per_batch))
        .map_err(|e| (map_memory_status(e), "otel region underbudget for PreparedExport"))
    }

    fn assemble_active_runtime(
        &self,
        owned: OwnedProviders,
        export: Arc<PreparedExport>,
        controls: &FramePool<'static>,
        storage: &TracingStorage,
        valid: &ValidatedRuntimeConfig,
    ) -> BridgeResult<(ActiveOtelRuntime, Dispatch)> {
        let map_mem = |e: MemoryError| (map_memory_status(e), "otel regional retention refused");
        let borrowed = owned.borrowed().map_err(map_mem)?;
        let scope = InstrumentationScope::builder(valid.service_name.clone()).build();
        let dispatch = OtelBackend::dispatch_with_layer(
            &borrowed,
            scope.clone(),
            valid.log_routing,
            FilterSinkLayer::new(Arc::clone(&self.sink)),
        )
        .map_err(|e| map_native_error(&e))?;
        let metric_policy = MetricPolicy::new(
            self.metric_cap,
            self.metric_cap,
            |d| Ok(default_metric_definition(d)),
            redact_metric_labels,
        );
        let metrics_for_backend =
            OtelMetricRecorder::new(borrowed.try_clone().map_err(map_mem)?, scope, metric_policy)
                .map_err(|e| map_metric_error(&e))?;
        let metrics = metrics_for_backend.try_clone().map_err(map_mem)?;
        let propagation = Propagation::new(
            controls,
            TextMapCompositePropagator::new(vec![
                Box::new(TraceContextPropagator::new()),
                Box::new(BaggagePropagator::new()),
            ]),
        )
        .map_err(map_mem)?;
        let redaction = Redaction::new(
            |a| Ok(redact_annotations(a)),
            |attrs| Ok(redact_key_values(attrs)),
            |msg| Ok(Arc::from(msg)),
        );
        let backend = OtelBackend::new(
            dispatch.clone(),
            &OtelBackendStorage {
                tracing: storage,
                controls,
            },
            self.env.diagnostics.clone(),
            borrowed.try_clone().map_err(map_mem)?,
            OtelContext::default(),
            redaction,
            metrics_for_backend,
            Level::INFO,
        )
        .map_err(map_mem)?;
        Ok((
            ActiveOtelRuntime {
                owned,
                borrowed,
                export,
                backend,
                metrics,
                propagation,
                service_name: ServiceNameSlot::new(&valid.service_name),
                exporter_kind: valid.exporter_kind,
                log_routing: valid.log_routing,
            },
            dispatch,
        ))
    }

    /// Ordered `Logs -> Traces -> Metrics` teardown of active `OwnedProviders`.
    pub fn shutdown_providers(&self) -> BridgeResult<()> {
        self.require_enabled()?;
        self.env.set_active_trace_ids(0, 0, 0);
        self.dispatch_slot.clear();
        let active = self.live.with(Option::take);
        loop {
            let next_id = self.spans.with(|opt| {
                let idx = opt.as_mut()?;
                let key = idx.entries().first().map(|(k, _)| *k)?;
                idx.remove(&key).map(|(_, (id, _))| id)
            });
            let Some(id) = next_id else {
                break;
            };
            if let Some(ref rt) = active {
                let _ = rt.backend.end_span(id, SpanOutcome::Failed);
            }
        }
        let Some(active) = active else {
            return Ok(());
        };
        let ActiveOtelRuntime {
            owned,
            borrowed,
            export,
            backend,
            metrics,
            propagation,
            ..
        } = active;
        drop((propagation, metrics, backend, borrowed));
        let close_prog = otel! { close; source: owned, };
        let close_res = self.env.block_on_framed(&close_prog);
        self.counters.record_final_discards(&export);
        drop((owned, export));
        match close_res {
            Ok(Exit::Success(())) => Ok(()),
            Ok(Exit::Fail(_)) => Err((MandrillStatus::IoError, "OTel provider shutdown failed")),
            Ok(Exit::Interrupted) => Err((MandrillStatus::Cancelled, "OTel shutdown interrupted")),
            Ok(Exit::Die(_) | Exit::FinalizationFailed(_)) => {
                Err((MandrillStatus::InternalDefect, "OTel shutdown defect"))
            }
            Err(e) => Err((map_memory_status(e), "OTel shutdown frame refused")),
        }
    }

    /// Full teardown invoked by `MandrillRuntimeInner::destroy` prior to `PreparedMemory::seal()`.
    pub fn shutdown(&self) {
        self.env.set_subsystem_log_emitter(None);
        if self.enabled {
            let _ = self.shutdown_providers();
        } else {
            self.dispatch_slot.clear();
        }
        self.spans.with(|opt| *opt = None);
        self.foundation.with(|slot| *slot = None);
        self.sink.clear_logs();
    }

    /// Start a real SDK span tracked in `OtelBackend`'s regional `TracingStorage`.
    pub fn span_start(
        &self,
        name: &str,
        parent_traceparent: &str,
        span_kind: u32,
        log_level: u32,
    ) -> BridgeResult<(u64, u64, u64, u64)> {
        if name.trim().is_empty() {
            return Err((MandrillStatus::InvalidArg, "span name must not be empty"));
        }
        let (local_id, ctx) = self.with_active(|active| {
            let parent = if parent_traceparent.trim().is_empty() {
                None
            } else {
                Some(
                    active
                        .propagation
                        .extract_traceparent(parent_traceparent)
                        .map_err(|e| map_native_error(&e))?,
                )
            };
            active
                .backend
                .start_span(name, &map_span_kind(span_kind), parent.as_ref(), map_otel_level(log_level))
                .map_err(|e| map_native_error(&e))
        })?;
        let (hi, lo, sid, _) = ctx
            .trace_ids()
            .ok_or((MandrillStatus::InternalDefect, "SDK produced invalid SpanContext"))?;
        let handle = self.next_handle.fetch_add(1, Ordering::Relaxed);
        let inserted = self.spans.with(|opt| {
            let Some(idx) = opt.as_mut() else {
                return Err((MandrillStatus::Closed, "otel span index closed", local_id));
            };
            idx.insert(handle, (local_id, ctx)).map_or_else(
                |(_, (id, _))| Err((MandrillStatus::NoSlot, "otel span slab capacity reached", id)),
                |_| Ok(()),
            )
        });
        if let Err((st, msg, leaked_id)) = inserted {
            let _ = self.with_active(|a| {
                a.backend
                    .end_span(leaked_id, SpanOutcome::Failed)
                    .map_err(|e| map_native_error(&e))
            });
            return Err((st, msg));
        }
        self.env.set_active_trace_ids(hi, lo, sid);
        Ok((handle, hi, lo, sid))
    }

    fn lookup_span_id(&self, handle: u64) -> BridgeResult<SpanId> {
        self.spans.with(|opt| {
            opt.as_ref()
                .and_then(|idx| idx.get(&handle))
                .map(|(id, _)| id.clone())
                .ok_or((MandrillStatus::NotFound, "unknown otel span handle"))
        })
    }

    pub fn span_set_attr(&self, handle: u64, key: &str, value: &str) -> BridgeResult<()> {
        self.span_set_attr_typed(handle, key, 0, 0, 0.0, value)
    }

    pub fn span_set_attr_typed(
        &self,
        handle: u64,
        key: &str,
        kind: u32,
        i64_val: i64,
        f64_val: f64,
        str_val: &str,
    ) -> BridgeResult<()> {
        if key.trim().is_empty() {
            return Err((MandrillStatus::InvalidArg, "span attribute key must not be empty"));
        }
        let value = match kind {
            0 => Value::String(str_val.to_owned().into()),
            1 => Value::Bool(i64_val != 0),
            2 => Value::I64(i64_val),
            3 if f64_val.is_finite() => Value::F64(f64_val),
            3 => return Err((MandrillStatus::InvalidArg, "f64 span attribute must be finite")),
            _ => return Err((MandrillStatus::InvalidArg, "invalid span attribute kind")),
        };
        let id = self.lookup_span_id(handle)?;
        self.with_active(|a| {
            a.backend
                .set_span_attribute(&id, &KeyValue::new(key.to_owned(), value))
                .map_err(|e| map_native_error(&e))
        })
    }

    pub fn span_set_status(&self, handle: u64, is_error: u32, msg: &str) -> BridgeResult<()> {
        let status = if is_error == 0 { Status::Ok } else { Status::error(msg.to_owned()) };
        let id = self.lookup_span_id(handle)?;
        self.with_active(|a| a.backend.set_span_status(&id, &status).map_err(|e| map_native_error(&e)))
    }

    pub fn span_add_event(&self, handle: u64, name: &str) -> BridgeResult<()> {
        if name.trim().is_empty() {
            return Err((MandrillStatus::InvalidArg, "span event name must not be empty"));
        }
        let id = self.lookup_span_id(handle)?;
        self.with_active(|a| a.backend.add_span_event(&id, name, &[]).map_err(|e| map_native_error(&e)))
    }

    pub fn span_add_link(&self, handle: u64, linked_tp: &str) -> BridgeResult<()> {
        let id = self.lookup_span_id(handle)?;
        self.require_enabled()?;
        let (backend, propagation) = self
            .active_backend_and_propagation()
            .ok_or((MandrillStatus::Closed, "otel providers shut down"))?;
        let linked = propagation
            .extract_traceparent(linked_tp)
            .map_err(|e| map_native_error(&e))?;
        backend
            .add_span_link(&id, &Link::new(linked.span_context(), Vec::new(), 0))
            .map_err(|e| map_native_error(&e))
    }

    pub fn span_traceparent(&self, handle: u64) -> BridgeResult<String> {
        let ctx = self.spans.with(|opt| {
            opt.as_ref()
                .and_then(|idx| idx.get(&handle))
                .map(|(_, ctx)| ctx.clone())
                .ok_or((MandrillStatus::NotFound, "unknown otel span handle"))
        })?;
        self.with_active(|a| a.propagation.inject_traceparent(&ctx).map_err(|e| map_native_error(&e)))
    }

    pub fn span_end(&self, handle: u64, status_code: i32) -> BridgeResult<()> {
        self.require_enabled()?;
        let (_, (local_id, _)) = self
            .spans
            .with(|opt| opt.as_mut().and_then(|idx| idx.remove(&handle)))
            .ok_or((MandrillStatus::NotFound, "unknown otel span handle"))?;
        let outcome = if status_code == MandrillStatus::Ok.as_i32() {
            SpanOutcome::Succeeded
        } else {
            SpanOutcome::Failed
        };
        let res = self.with_active(|a| a.backend.end_span(local_id, outcome).map_err(|e| map_native_error(&e)));
        self.spans_ended.fetch_add(1, Ordering::Relaxed);
        self.refresh_active_trace_ids();
        res
    }

    pub fn log_emit(
        &self,
        level_code: u32,
        target: &str,
        message: &str,
        trace_id_hi: u64,
        trace_id_lo: u64,
    ) -> BridgeResult<()> {
        let ctx = (trace_id_hi != 0 || trace_id_lo != 0).then(|| {
            let sid = self.spans.with(|opt| {
                opt.as_ref()
                    .and_then(|idx| {
                        idx.entries()
                            .iter()
                            .filter_map(|(_, (_, c))| c.trace_ids())
                            .find(|&(hi, lo, _, _)| hi == trace_id_hi && lo == trace_id_lo)
                            .map(|(_, _, sid, _)| sid)
                    })
                    .unwrap_or(1)
            });
            OtelContext::from_trace_ids(trace_id_hi, trace_id_lo, sid, 0x01)
        });
        self.with_active(|a| {
            a.backend
                .emit_correlated_log(map_otel_level(level_code), target, message, ctx.as_ref())
                .map_err(|e| map_native_error(&e))
        })?;
        self.logs_emitted.fetch_add(1, Ordering::Relaxed);
        Ok(())
    }

    pub fn record_counter(&self, name: &str, delta: u64) -> BridgeResult<()> {
        let v = i64::try_from(delta)
            .map_err(|_| (MandrillStatus::InvalidArg, "counter delta exceeds i64::MAX"))?;
        self.record_metric_labeled(name, 0, 0, v, 0.0, &[])
    }

    pub fn record_latency_ms(&self, name: &str, duration_ms: f64) -> BridgeResult<()> {
        self.record_metric_labeled(name, 5, 0, 0, duration_ms, &[])
    }

    fn record_latency_metric(
        &self,
        recorder: &OtelMetricRecorder,
        name: &str,
        latency_unit: u32,
        f64_val: f64,
        labels: &MetricLabels,
    ) -> BridgeResult<()> {
        let unit = map_latency_unit(latency_unit)?;
        let dur = millis_to_duration(f64_val)?;
        let scaled = unit.exact(dur).map_err(|e| map_metric_error(&e))?;
        let def = MetricDefinition {
            kind: NativeInstrumentKind::HistogramU64,
            unit: Arc::from(unit.unit()),
            latency_unit: Some(unit),
        };
        let kvs = redacted_kvs(labels)?;
        recorder
            .use_native(name, def, |inst| match inst {
                NativeInstrument::HistogramU64(h) => {
                    h.record(scaled, &kvs);
                    Ok(())
                }
                NativeInstrument::CounterU64(_)
                | NativeInstrument::CounterF64(_)
                | NativeInstrument::UpDownI64(_)
                | NativeInstrument::UpDownF64(_)
                | NativeInstrument::GaugeI64(_)
                | NativeInstrument::GaugeU64(_)
                | NativeInstrument::GaugeF64(_)
                | NativeInstrument::HistogramF64(_) => Err(OtelMetricError::WrongKind),
            })
            .map_err(|e| map_metric_error(&e))?;
        if let Ok(s) = make_sample(name, MetricKind::Latency, MetricLabels::default(), MetricValue::Latency(dur)) {
            let _ = self.env.metrics.record(&s);
        }
        Ok(())
    }

    /// Record typed, labeled metrics strictly through `effect_otel::OtelMetricRecorder`.
    pub fn record_metric_labeled(
        &self,
        name: &str,
        kind: u32,
        latency_unit: u32,
        i64_val: i64,
        f64_val: f64,
        labels_raw: &[u8],
    ) -> BridgeResult<()> {
        let labels = MetricLabels::new(decode_metric_labels(labels_raw)?)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid metric labels"))?;
        let recorder = self.with_active(|a| {
            a.metrics
                .try_clone()
                .map_err(|e| (map_memory_status(e), "OtelMetricRecorder clone refused"))
        })?;
        match kind {
            0 => {
                let v = u64::try_from(i64_val)
                    .map_err(|_| (MandrillStatus::InvalidArg, "CounterU64 value must be >= 0"))?;
                let sample = make_sample(name, MetricKind::Counter, labels, MetricValue::Counter(v))?;
                recorder.record(&sample).map_err(|e| map_metric_error(&e))?;
                let _ = self.env.metrics.record(&sample);
                Ok(())
            }
            2 => {
                let sample = make_sample(
                    name,
                    MetricKind::Gauge,
                    labels,
                    MetricValue::Gauge(effect::GaugeValue::Integer(i128::from(i64_val))),
                )?;
                recorder.record(&sample).map_err(|e| map_metric_error(&e))
            }
            5 => self.record_latency_metric(&recorder, name, latency_unit, f64_val, &labels),
            1 => record_native_metric(&recorder, name, NativeInstrumentKind::UpDownI64, &labels, |inst, kvs| match inst {
                NativeInstrument::UpDownI64(c) => { c.add(i64_val, kvs); Ok(()) }
                NativeInstrument::CounterU64(_)
                | NativeInstrument::CounterF64(_)
                | NativeInstrument::UpDownF64(_)
                | NativeInstrument::GaugeI64(_)
                | NativeInstrument::GaugeU64(_)
                | NativeInstrument::GaugeF64(_)
                | NativeInstrument::HistogramU64(_)
                | NativeInstrument::HistogramF64(_) => Err(OtelMetricError::WrongKind),
            }),
            3 if f64_val.is_finite() => record_native_metric(&recorder, name, NativeInstrumentKind::GaugeF64, &labels, |inst, kvs| match inst {
                NativeInstrument::GaugeF64(g) => { g.record(f64_val, kvs); Ok(()) }
                NativeInstrument::CounterU64(_)
                | NativeInstrument::CounterF64(_)
                | NativeInstrument::UpDownI64(_)
                | NativeInstrument::UpDownF64(_)
                | NativeInstrument::GaugeI64(_)
                | NativeInstrument::GaugeU64(_)
                | NativeInstrument::HistogramU64(_)
                | NativeInstrument::HistogramF64(_) => Err(OtelMetricError::WrongKind),
            }),
            4 if f64_val.is_finite() && f64_val >= 0.0 => record_native_metric(&recorder, name, NativeInstrumentKind::HistogramF64, &labels, |inst, kvs| match inst {
                NativeInstrument::HistogramF64(h) => { h.record(f64_val, kvs); Ok(()) }
                NativeInstrument::CounterU64(_)
                | NativeInstrument::CounterF64(_)
                | NativeInstrument::UpDownI64(_)
                | NativeInstrument::UpDownF64(_)
                | NativeInstrument::GaugeI64(_)
                | NativeInstrument::GaugeU64(_)
                | NativeInstrument::GaugeF64(_)
                | NativeInstrument::HistogramU64(_) => Err(OtelMetricError::WrongKind),
            }),
            _ => Err((MandrillStatus::InvalidArg, "invalid metric kind or non-finite/negative value")),
        }
    }

    #[must_use]
    pub fn read_recent_logs(&self) -> String {
        self.sink.read_recent_logs()
    }

    pub fn configure_tracing(&self, directives: &str, flags: u32) -> BridgeResult<()> {
        self.sink
            .set_directives_atomic(directives, (flags & 2) != 0, (flags & 4) != 0)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid tracing filter directives"))?;
        self.env.event_ring.set_trace_enabled((flags & 1) != 0);
        rebuild_interest_cache();
        Ok(())
    }

    /// Emit an internal debug trace event through `OtelBackend::emit_correlated_log`
    /// when `target` is permitted by the active `FilterLogSink`, carrying active W3C trace context.
    pub fn emit_internal_debug_with_trace(
        &self,
        target: &str,
        message: &str,
        trace_id_hi: u64,
        trace_id_lo: u64,
        span_id: u64,
    ) {
        if !self.enabled || !self.sink.allows(target, Level::DEBUG) {
            return;
        }
        let (hi, lo, sid) = if trace_id_hi != 0 || trace_id_lo != 0 {
            (trace_id_hi, trace_id_lo, span_id)
        } else {
            self.env.current_trace_ids()
        };
        let ctx = (hi != 0 || lo != 0)
            .then(|| OtelContext::from_trace_ids(hi, lo, if sid != 0 { sid } else { 1 }, 0x01));
        let _ = self.with_active(|a| {
            a.backend
                .emit_correlated_log(Level::DEBUG, target, message, ctx.as_ref())
                .map_err(|e| map_native_error(&e))
        });
    }

    /// Snapshot live export counters, discards, and provider status via `effect::JsonWriter`.
    pub fn export_snapshot(&self) -> BridgeResult<String> {
        self.require_enabled()?;
        let active_spans = u64::try_from(self.spans.with(|o| o.as_ref().map_or(0, FixedIndex::len)))
            .unwrap_or(u64::MAX);
        let (status, svc, exp, route, disc_b, disc_r) = self.live.with(|slot| {
            slot.as_ref().map_or_else(
                || {
                    let (svc, exp, route) = self.last_config_meta.with(|m| *m);
                    (
                        "shutdown",
                        svc,
                        exp,
                        route,
                        self.counters
                            .final_disc_batches
                            .each_ref()
                            .map(|a| a.load(Ordering::Acquire)),
                        self.counters
                            .final_disc_records
                            .each_ref()
                            .map(|a| a.load(Ordering::Acquire)),
                    )
                },
                |a| {
                    (
                        "active",
                        a.service_name,
                        a.exporter_kind,
                        a.log_routing,
                        [
                            a.export.discarded_batches(Signal::Traces),
                            a.export.discarded_batches(Signal::Logs),
                            a.export.discarded_batches(Signal::Metrics),
                        ],
                        [
                            a.export.discarded_records(Signal::Traces),
                            a.export.discarded_records(Signal::Logs),
                            a.export.discarded_records(Signal::Metrics),
                        ],
                    )
                },
            )
        });
        let mut w = JsonWriter::new(JsonWriterPolicy {
            bytes: NonZeroUsize::MIN.saturating_add(4095),
            depth: NonZeroUsize::MIN.saturating_add(7),
        });
        let map_j = |_| (MandrillStatus::InternalDefect, "export snapshot JSON write failed");
        w.begin_object().map_err(map_j)?;
        for (k, v) in [
            ("provider_status", status),
            ("service_name", svc.as_str()),
            ("exporter_kind", exp.as_str()),
            ("log_routing", log_routing_str(route)),
        ] {
            w.property(k).and_then(|()| w.string(v)).map_err(map_j)?;
        }
        let [tb, lb, mb] = self.counters.batches.each_ref().map(|a| a.load(Ordering::Relaxed));
        let [tr, lr, mr] = self.counters.records.each_ref().map(|a| a.load(Ordering::Relaxed));
        let [dtb, dlb, dmb] = disc_b.map(|v| u64::try_from(v).unwrap_or(u64::MAX));
        let [dtr, dlr, dmr] = disc_r.map(|v| u64::try_from(v).unwrap_or(u64::MAX));
        for (k, v) in [
            ("active_spans", active_spans),
            ("spans_ended", self.spans_ended.load(Ordering::Acquire)),
            ("logs_emitted", self.logs_emitted.load(Ordering::Acquire)),
            ("exported_trace_batches", tb),
            ("exported_log_batches", lb),
            ("exported_metric_batches", mb),
            ("exported_spans", tr),
            ("exported_logs", lr),
            ("exported_metrics", mr),
            ("discarded_trace_batches", dtb),
            ("discarded_log_batches", dlb),
            ("discarded_metric_batches", dmb),
            ("discarded_trace_records", dtr),
            ("discarded_log_records", dlr),
            ("discarded_metric_records", dmr),
        ] {
            w.property(k)
                .and_then(|()| w.u64(v))
                .map_err(map_j)?;
        }
        w.property("shutdown_completed")
            .and_then(|()| w.boolean(self.counters.shutdown_completed.load(Ordering::Acquire)))
            .map_err(map_j)?;
        w.end_object().map_err(map_j)?;
        String::from_utf8(w.finish().map_err(map_j)?)
            .map_err(|_| (MandrillStatus::InternalDefect, "export snapshot UTF-8 error"))
    }

    /// Submit a real framed `BorrowedProviders::flush` on shared `MandrillRuntimeEnv.run_frames`.
    pub fn submit_flush(self: &Arc<Self>, op_id: u64) -> BridgeResult<()> {
        let borrowed = self.with_active(|a| {
            a.borrowed
                .try_clone()
                .map_err(|e| (map_memory_status(e), "BorrowedProviders clone refused"))
        })?;
        let frames = self
            .env
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "OTel flush RunFrames clone refused"))?;
        let (trace_hi, trace_lo, span_id) = self.env.current_trace_ids();
        let meta = FlushMeta {
            op_id,
            trace_hi,
            trace_lo,
        };
        let state = Arc::clone(self);
        let program = build_flush_effect(&borrowed, Arc::clone(&state), meta);
        let env = Arc::clone(&self.env);
        self.env.spawn_tracked_async_op_with_trace(
            crate::event_ring::InFlightMeta {
                op_id,
                subsystem: "otel",
                label: "flush",
                resource_id: 0,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id,
            },
            drive_framed_flush(env, state, frames, program, meta),
        )
    }
    /// Construct the opt-in `RingTraceEmitter` strictly for `"mandrill_runtime::event_ring"`
    /// diagnostics when `:trace-event-ring` is enabled, routing through `OtelBackend`.
    #[must_use]
    pub fn ring_trace_emitter(self: &Arc<Self>) -> crate::event_ring::RingTraceEmitter {
        let state = Arc::clone(self);
        Arc::new(move |message, trace_id_hi, trace_id_lo, span_id| {
            state.emit_internal_debug_with_trace(
                "mandrill_runtime::event_ring",
                message,
                trace_id_hi,
                trace_id_lo,
                span_id,
            );
        })
    }
}

/// Validate a W3C Trace Context Level 1 §3.2 `traceparent` via `effect_otel`.
pub fn validate_traceparent(raw: &str) -> Result<String, MandrillStatus> {
    validate_w3c_traceparent(raw).map_err(|_| MandrillStatus::InvalidArg)
}

/// Strict W3C Trace Context Level 1 §3.2 `traceparent` parser via `effect_otel`.
#[must_use]
pub fn parse_traceparent_ids(raw: &str) -> Option<(u64, u64, u64, u8)> {
    parse_w3c_traceparent_ids(raw)
}

fn build_provider_factories(
    valid: &ValidatedRuntimeConfig,
    span_cap: NonZeroUsize,
    metric_cap: NonZeroUsize,
    record_bytes: Bytes,
    export: Arc<PreparedExport>,
) -> BridgeResult<ProviderFactories> {
    let batch = PreparedBatchLimits {
        queue: valid.batch_queue,
        batch: valid.batch_size,
        record_bytes,
        interval: Duration::from_secs(5),
        max_export_timeout: Duration::from_secs(5),
        max_concurrent_exports: NonZeroUsize::MIN,
    };
    let limits = PreparedProviderLimits {
        native_access: span_cap,
        spans: SpanLimits::default(),
        traces: batch,
        logs: batch,
        log_nesting: 8,
        metric_series: metric_cap,
        metrics_per_export: metric_cap,
        metric_interval: Duration::from_secs(60),
        temporality: Temporality::Cumulative,
    };
    let resource = Resource::builder()
        .with_service_name(valid.service_name.clone())
        .build();
    ProviderFactories::prepared_export(limits, resource, Sampler::AlwaysOn, export)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid OTel provider batch/metric limits"))
}

fn write_otlp_resource(jw: &mut JsonWriter, service_name: &str) -> OTelSdkResult {
    let map_err = |e: effect::SchemaIssue| OTelSdkError::InternalFailure(e.to_string());
    jw.property("resource").and_then(|()| jw.begin_object()).map_err(map_err)?;
    jw.property("attributes").and_then(|()| jw.begin_array()).map_err(map_err)?;
    jw.begin_object().map_err(map_err)?;
    jw.property("key").and_then(|()| jw.string("service.name")).map_err(map_err)?;
    jw.property("value").and_then(|()| jw.begin_object()).map_err(map_err)?;
    jw.property("stringValue").and_then(|()| jw.string(service_name)).map_err(map_err)?;
    jw.end_object().map_err(map_err)?;
    jw.end_object().map_err(map_err)?;
    jw.end_array().map_err(map_err)?;
    jw.end_object().map_err(map_err)
}

fn encode_otlp_json_batch(
    batch: PreparedExportBatch<'_>,
    jw: &mut JsonWriter,
    service_name: &str,
) -> OTelSdkResult {
    let map_err = |e: effect::SchemaIssue| OTelSdkError::InternalFailure(e.to_string());
    jw.begin_object().map_err(map_err)?;
    match batch {
        PreparedExportBatch::Traces { records, .. } => {
            jw.property("resourceSpans").and_then(|()| jw.begin_array()).map_err(map_err)?;
            jw.begin_object().map_err(map_err)?;
            write_otlp_resource(jw, service_name)?;
            jw.property("scopeSpans").and_then(|()| jw.begin_array()).map_err(map_err)?;
            jw.begin_object().map_err(map_err)?;
            jw.property("spans").and_then(|()| jw.begin_array()).map_err(map_err)?;
            for span in records {
                let mut trace_buf = StackFmt::<40>::new();
                let _ = memory_write! {
                    into: trace_buf,
                    format: format_args!("{}", span.span_context.trace_id()),
                };
                let mut span_buf = StackFmt::<24>::new();
                let _ = memory_write! {
                    into: span_buf,
                    format: format_args!("{}", span.span_context.span_id()),
                };
                jw.begin_object().map_err(map_err)?;
                jw.property("traceId")
                    .and_then(|()| jw.string(trace_buf.as_str()))
                    .map_err(map_err)?;
                jw.property("spanId")
                    .and_then(|()| jw.string(span_buf.as_str()))
                    .map_err(map_err)?;
                jw.property("name")
                    .and_then(|()| jw.string(span.name.as_ref()))
                    .map_err(map_err)?;
                jw.end_object().map_err(map_err)?;
            }
            jw.end_array().map_err(map_err)?;
            jw.end_object().map_err(map_err)?;
            jw.end_array().map_err(map_err)?;
            jw.end_object().map_err(map_err)?;
            jw.end_array().map_err(map_err)?;
        }
        PreparedExportBatch::Logs { records, .. } => {
            jw.property("resourceLogs").and_then(|()| jw.begin_array()).map_err(map_err)?;
            jw.begin_object().map_err(map_err)?;
            write_otlp_resource(jw, service_name)?;
            jw.property("scopeLogs").and_then(|()| jw.begin_array()).map_err(map_err)?;
            jw.begin_object().map_err(map_err)?;
            jw.property("logRecords").and_then(|()| jw.begin_array()).map_err(map_err)?;
            for (rec, _) in records.iter() {
                jw.begin_object().map_err(map_err)?;
                if let Some(sev) = rec.severity_text() {
                    jw.property("severityText").and_then(|()| jw.string(sev)).map_err(map_err)?;
                }
                if let Some(tgt) = rec.target() {
                    jw.property("target").and_then(|()| jw.string(tgt)).map_err(map_err)?;
                }
                if let Some(tc) = rec.trace_context() {
                    let mut trace_buf = StackFmt::<40>::new();
                    let _ = memory_write! {
                        into: trace_buf,
                        format: format_args!("{}", tc.trace_id),
                    };
                    let mut span_buf = StackFmt::<24>::new();
                    let _ = memory_write! {
                        into: span_buf,
                        format: format_args!("{}", tc.span_id),
                    };
                    jw.property("traceId")
                        .and_then(|()| jw.string(trace_buf.as_str()))
                        .map_err(map_err)?;
                    jw.property("spanId")
                        .and_then(|()| jw.string(span_buf.as_str()))
                        .map_err(map_err)?;
                }
                jw.end_object().map_err(map_err)?;
            }
            jw.end_array().map_err(map_err)?;
            jw.end_object().map_err(map_err)?;
            jw.end_array().map_err(map_err)?;
            jw.end_object().map_err(map_err)?;
            jw.end_array().map_err(map_err)?;
        }
        PreparedExportBatch::Metrics(m) => {
            jw.property("resourceMetrics").and_then(|()| jw.begin_array()).map_err(map_err)?;
            jw.begin_object().map_err(map_err)?;
            write_otlp_resource(jw, service_name)?;
            jw.property("scopeMetrics").and_then(|()| jw.begin_array()).map_err(map_err)?;
            for sm in m.scope_metrics() {
                jw.begin_object().map_err(map_err)?;
                jw.property("metrics").and_then(|()| jw.begin_array()).map_err(map_err)?;
                for metric in sm.metrics() {
                    jw.begin_object().map_err(map_err)?;
                    jw.property("name")
                        .and_then(|()| jw.string(metric.name()))
                        .map_err(map_err)?;
                    jw.property("unit")
                        .and_then(|()| jw.string(metric.unit()))
                        .map_err(map_err)?;
                    jw.end_object().map_err(map_err)?;
                }
                jw.end_array().map_err(map_err)?;
                jw.end_object().map_err(map_err)?;
            }
            jw.end_array().map_err(map_err)?;
            jw.end_object().map_err(map_err)?;
            jw.end_array().map_err(map_err)?;
        }
    }
    jw.end_object().map_err(map_err)
}

fn encode_prepared_batch(
    batch: PreparedExportBatch<'_>,
    writer: &mut ExportBuffer<'_>,
    service_name: &str,
    exporter_kind: ExporterKind,
    max_bytes: usize,
    counters: &ExportCounters,
) -> OTelSdkResult {
    let (signal, label, count) = match &batch {
        PreparedExportBatch::Traces { records, .. } => (Signal::Traces, "traces", records.len()),
        PreparedExportBatch::Logs { records, .. } => (Signal::Logs, "logs", records.iter().count()),
        PreparedExportBatch::Metrics(m) => (
            Signal::Metrics,
            "metrics",
            m.scope_metrics().flat_map(ScopeMetrics::metrics).count(),
        ),
    };
    counters.note_encoded(signal, count);
    let mut jw = JsonWriter::new(JsonWriterPolicy {
        bytes: NonZeroUsize::new(max_bytes).unwrap_or(NonZeroUsize::MIN),
        depth: NonZeroUsize::MIN.saturating_add(15),
    });
    let map_err = |e: effect::SchemaIssue| OTelSdkError::InternalFailure(e.to_string());
    if exporter_kind == ExporterKind::Otlp {
        encode_otlp_json_batch(batch, &mut jw, service_name)?;
    } else {
        jw.begin_object().map_err(map_err)?;
        jw.property("service_name").and_then(|()| jw.string(service_name)).map_err(map_err)?;
        jw.property("signal").and_then(|()| jw.string(label)).map_err(map_err)?;
        jw.property("count")
            .and_then(|()| jw.u64(u64::try_from(count).unwrap_or(u64::MAX)))
            .map_err(map_err)?;
        jw.end_object().map_err(map_err)?;
    }
    writer
        .extend(&jw.finish().map_err(map_err)?)
        .map_err(|e| OTelSdkError::InternalFailure(e.to_string()))
}

#[derive(Clone, Copy)]
struct FlushMeta {
    op_id: u64,
    trace_hi: u64,
    trace_lo: u64,
}

fn classify_flush_lifecycle_error(err: &effect_otel::LifecycleError) -> MandrillStatus {
    if err.failures().iter().any(|f| {
        matches!(
            f.cause,
            effect_otel::LifecycleCause::Native(NativeError::ProviderClosed)
        )
    }) {
        MandrillStatus::Closed
    } else {
        MandrillStatus::IoError
    }
}

fn push_flush_event_effect(
    state: Arc<OtelState>,
    status: MandrillStatus,
    meta: FlushMeta,
) -> Effect<(), MandrillStatus, MandrillRuntimeEnv> {
    effect_future! {
        exit_with_context;
        body: move |env: Arc<MandrillRuntimeEnv>, _ctx| {
            let state = Arc::clone(&state);
            async move {
                let _ = env
                    .event_ring
                    .push_async(MandrillEvent {
                        kind: MandrillEventKind::OtelFlushComplete as u32,
                        status: status.as_i32(),
                        op_id: meta.op_id,
                        resource_id: state.spans_ended.load(Ordering::Acquire),
                        aux_id: state.logs_emitted.load(Ordering::Acquire),
                        trace_id_hi: meta.trace_hi,
                        trace_id_lo: meta.trace_lo,
                        ..MandrillEvent::empty()
                    })
                    .await;
                Exit::Success(())
            }
        },
    }
}

fn build_flush_effect(
    borrowed: &BorrowedProviders,
    state: Arc<OtelState>,
    meta: FlushMeta,
) -> Effect<(), MandrillStatus, MandrillRuntimeEnv> {
    let flush_status = effect_recover! {
        program: effect_sandbox! {
            program: effect_map! {
                program: effect_map_error! {
                    program: borrowed.flush::<MandrillRuntimeEnv>(),
                    map: |err: effect_otel::LifecycleError| classify_flush_lifecycle_error(&err),
                },
                map: |()| MandrillStatus::Ok,
            },
            defect: |defect: Defect| {
                defect
                    .memory_error()
                    .map_or(MandrillStatus::InternalDefect, map_memory_status)
            },
        },
        recover: |status: MandrillStatus| effect_sync! { body: move || status, },
    };
    let on_interrupt = push_flush_event_effect(Arc::clone(&state), MandrillStatus::Cancelled, meta);
    effect_on_interrupt! {
        program: effect! {
            bind;
            program: flush_status,
            body: move |status| push_flush_event_effect(Arc::clone(&state), status, meta),
        },
        finalizer: on_interrupt,
    }
}

async fn drive_framed_flush(
    env: Arc<MandrillRuntimeEnv>,
    state: Arc<OtelState>,
    frames: RunFrames,
    program: Effect<(), MandrillStatus, MandrillRuntimeEnv>,
    meta: FlushMeta,
) {
    let exit = effect! {
        run_with_frames;
        program: program,
        environment: Arc::clone(&env),
        frames: frames,
    }
    .await;
    let status = match exit {
        Exit::Success(()) | Exit::Fail(_) | Exit::Interrupted => return,
        Exit::Die(defect) => defect
            .memory_error()
            .map_or(MandrillStatus::InternalDefect, map_memory_status),
        Exit::FinalizationFailed(_) => MandrillStatus::InternalDefect,
    };
    let _ = env
        .event_ring
        .push_async(MandrillEvent {
            kind: MandrillEventKind::OtelFlushComplete as u32,
            status: status.as_i32(),
            op_id: meta.op_id,
            resource_id: state.spans_ended.load(Ordering::Acquire),
            aux_id: state.logs_emitted.load(Ordering::Acquire),
            trace_id_hi: meta.trace_hi,
            trace_id_lo: meta.trace_lo,
            ..MandrillEvent::empty()
        })
        .await;
}

fn redact_annotations(annotations: &effect::Annotations) -> effect::Annotations {
    annotations
        .iter()
        .filter(|(k, _)| !is_forbidden_telemetry_key(k))
        .map(|(k, v)| (Arc::clone(k), Arc::clone(v)))
        .collect()
}

fn redact_prepared_trace_annotations(
    source: &PreparedTraceContext,
    output: &mut PreparedTraceAnnotations<'_>,
) -> Result<(), Defect> {
    for (k, v) in source.annotations() {
        if !is_forbidden_telemetry_key(k) {
            output.push(k, v).map_err(Defect::from)?;
        }
    }
    Ok(())
}

fn redact_prepared_span_annotations(
    annotations: &effect::Annotations,
    output: &mut PreparedSpanAnnotations<'_>,
) -> Result<(), Defect> {
    for (k, v) in annotations {
        if !is_forbidden_telemetry_key(k.as_ref()) {
            output.push(k.as_ref(), v.as_ref()).map_err(Defect::from)?;
        }
    }
    Ok(())
}

fn redact_key_values(attrs: &[KeyValue]) -> Vec<KeyValue> {
    attrs
        .iter()
        .filter(|kv| !is_forbidden_telemetry_key(kv.key.as_str()))
        .cloned()
        .collect()
}

fn redact_metric_labels(labels: &MetricLabels) -> Result<MetricLabels, OtelMetricError> {
    let filtered: BTreeMap<Arc<str>, Arc<str>> = labels
        .as_map()
        .iter()
        .filter(|(k, _)| !is_forbidden_telemetry_key(k))
        .map(|(k, v)| (Arc::clone(k), Arc::clone(v)))
        .collect();
    MetricLabels::new(filtered).map_err(|_| OtelMetricError::InvalidDefinition)
}

fn redacted_kvs(labels: &MetricLabels) -> BridgeResult<Vec<KeyValue>> {
    Ok(redact_metric_labels(labels)
        .map_err(|e| map_metric_error(&e))?
        .as_map()
        .iter()
        .map(|(k, v)| KeyValue::new(k.as_ref().to_owned(), v.as_ref().to_owned()))
        .collect())
}

fn make_sample(
    name: &str,
    kind: MetricKind,
    labels: MetricLabels,
    value: MetricValue,
) -> BridgeResult<MetricSample> {
    let mname = MetricName::new(name).map_err(|_| (MandrillStatus::InvalidArg, "invalid metric name"))?;
    MetricSample::new(MetricDescriptor::new(mname, kind, MetricDomain::General), labels, value)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid metric sample"))
}

fn record_native_metric(
    recorder: &OtelMetricRecorder,
    name: &str,
    kind: NativeInstrumentKind,
    labels: &MetricLabels,
    observe: impl FnOnce(&NativeInstrument, &[KeyValue]) -> Result<(), OtelMetricError>,
) -> BridgeResult<()> {
    let kvs = redacted_kvs(labels)?;
    let def = MetricDefinition {
        kind,
        unit: Arc::from(""),
        latency_unit: None,
    };
    recorder
        .use_native(name, def, |inst| observe(inst, &kvs))
        .map_err(|e| map_metric_error(&e))
}

fn millis_to_duration(ms: f64) -> BridgeResult<Duration> {
    if !ms.is_finite() || ms < 0.0 || ms > 18_446_744_073_709.0 {
        return Err((MandrillStatus::InvalidArg, "LatencyMs value out of range"));
    }
    Duration::try_from_secs_f64(ms / 1_000.0)
        .map_err(|_| (MandrillStatus::InvalidArg, "LatencyMs conversion overflow"))
}

const fn map_latency_unit(raw: u32) -> BridgeResult<LatencyUnit> {
    match raw {
        0 => Ok(LatencyUnit::Nanoseconds),
        1 => Ok(LatencyUnit::Microseconds),
        2 => Ok(LatencyUnit::Milliseconds),
        3 => Ok(LatencyUnit::Seconds),
        _ => Err((MandrillStatus::InvalidArg, "invalid latency_unit (0..=3)")),
    }
}

fn default_metric_definition(desc: &MetricDescriptor) -> MetricDefinition {
    let (kind, unit, latency_unit) = match desc.kind() {
        MetricKind::Counter => (NativeInstrumentKind::CounterU64, "", None),
        MetricKind::Gauge => (NativeInstrumentKind::GaugeI64, "", None),
        MetricKind::Latency => (
            NativeInstrumentKind::HistogramU64,
            LatencyUnit::Nanoseconds.unit(),
            Some(LatencyUnit::Nanoseconds),
        ),
    };
    MetricDefinition {
        kind,
        unit: Arc::from(unit),
        latency_unit,
    }
}

fn decode_metric_labels(bytes: &[u8]) -> BridgeResult<BTreeMap<Arc<str>, Arc<str>>> {
    if bytes.is_empty() {
        return Ok(BTreeMap::new());
    }
    let mut pos = 0_usize;
    let take_u32 = |p: &mut usize| -> BridgeResult<usize> {
        let end = p.checked_add(4).ok_or((MandrillStatus::InvalidArg, "label offset overflow"))?;
        let raw = u32::from_le_bytes(
            *bytes
                .get(*p..end)
                .and_then(|s| s.first_chunk::<4>())
                .ok_or((MandrillStatus::InvalidArg, "truncated metric labels"))?,
        );
        *p = end;
        usize::try_from(raw).map_err(|_| (MandrillStatus::InvalidArg, "label len overflow"))
    };
    let take_str = |p: &mut usize, non_empty: bool| -> BridgeResult<&str> {
        let len = take_u32(p)?;
        let end = p.checked_add(len).ok_or((MandrillStatus::InvalidArg, "label slice overflow"))?;
        let s = bytes
            .get(*p..end)
            .and_then(|b| core::str::from_utf8(b).ok())
            .ok_or((MandrillStatus::InvalidArg, "invalid UTF-8 metric label"))?;
        if non_empty && s.is_empty() {
            return Err((MandrillStatus::InvalidArg, "metric label key must not be empty"));
        }
        *p = end;
        Ok(s)
    };
    let count = take_u32(&mut pos)?;
    let mut out = BTreeMap::new();
    for _ in 0..count {
        let k = take_str(&mut pos, true)?;
        let v = take_str(&mut pos, false)?;
        let _ = out.insert(Arc::from(k), Arc::from(v));
    }
    if pos != bytes.len() {
        return Err((MandrillStatus::InvalidArg, "trailing bytes in metric labels"));
    }
    Ok(out)
}

const fn map_native_error(err: &NativeError) -> (MandrillStatus, &'static str) {
    match err {
        NativeError::Memory(m) => (map_memory_status(*m), "otel regional memory refusal"),
        NativeError::NoActiveSpan => (MandrillStatus::NotFound, "no active otel span"),
        NativeError::Parent(_) => (MandrillStatus::InvalidArg, "invalid otel parent context"),
        NativeError::ProviderClosed => (MandrillStatus::Closed, "otel providers shut down"),
        NativeError::Native(_) => (MandrillStatus::InternalDefect, "native otel error"),
    }
}

const fn map_metric_error(err: &OtelMetricError) -> (MandrillStatus, &'static str) {
    match err {
        OtelMetricError::ProviderClosed => (MandrillStatus::Closed, "otel providers shut down"),
        OtelMetricError::InvalidDefinition | OtelMetricError::WrongKind | OtelMetricError::PrecisionLoss => {
            (MandrillStatus::InvalidArg, "invalid metric definition, kind, or precision")
        }
        OtelMetricError::ConflictingDefinition => (MandrillStatus::Conflict, "conflicting metric kind/unit"),
        OtelMetricError::CapacityReached => (MandrillStatus::NoSlot, "metric cardinality reached"),
        OtelMetricError::Memory(m) => (map_memory_status(*m), "metric regional memory refusal"),
        OtelMetricError::Native(_) => (MandrillStatus::InternalDefect, "native otel metric error"),
    }
}

const fn map_span_kind(code: u32) -> SpanKind {
    match code {
        1 => SpanKind::Server,
        2 => SpanKind::Client,
        3 => SpanKind::Producer,
        4 => SpanKind::Consumer,
        _ => SpanKind::Internal,
    }
}

const fn map_otel_level(code: u32) -> Level {
    match code {
        0 => Level::TRACE,
        1 => Level::DEBUG,
        3 => Level::WARN,
        4 => Level::ERROR,
        _ => Level::INFO,
    }
}
