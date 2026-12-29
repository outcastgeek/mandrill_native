//! Thin C-ABI bridge over `crates/effect_otel` + `crates/effect_tracing` + `Effect<A, E, R>`:
//! - Delegates hot-swappable dispatch, `::`-boundary filtering, and console/JSON log sink directly
//!   to `effect_tracing::{SharedDispatch, TargetFilter, FilterLogSink}` + `effect_otel::FilterSinkLayer`
//! - Delegates spans, attributes, events, status, links, correlated logs, and W3C `traceparent`
//!   propagation directly to `effect_otel::{OtelBackend, Propagation, OtelMetricRecorder}`
//! - Owns only regional handle mapping (`FixedIndex<u64, (SpanId, OtelContext)>`), C-ABI config
//!   validation, `PreparedExport` batch encoding, and framed `otel! { start_prepared; ... }` /
//!   `otel! { close; ... }`.

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillStatus};
use crate::effect_transport::EffectTransportState;
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::{
    OTEL_METRIC_SERIES_PER_DESCRIPTOR, REGION_OTEL, REGION_TRACING, filter_log_sink_capacity,
    otel_metric_capacity,
};
use crate::runtime::{MandrillRuntimeEnv, OtelOpEnv, u64_to_i64_sat, usize_to_i64_sat};
use effect::memory::{
    Bytes, FixedIndex, FramePool, MemoryError, MetadataLock, PreparedMemory, RegionId,
};
use effect::prepared_provider::{
    PreparedDiagnosticLease, ProviderBudget, ProviderDiagnostic, ProviderDiagnosticSinkLease,
    ProviderNativeEnvelope, ProviderRefusal, ProviderStartupError, ProviderWorkingSet,
};
use effect::{
    Defect, Diagnostics, Effect, EffectConstruction, Exit, GaugeValue, JsonWriter,
    JsonWriterPolicy, LogLevel, Logger, MetricDescriptor, MetricDomain, MetricKind, MetricLabels,
    MetricName, MetricRecorder, MetricSample, MetricValue, PreparedDiagnosticCapacity,
    PreparedDiagnostics, PreparedPanicConfig, PreparedPanicPool, PreparedTraceAnnotations,
    PreparedTraceCapacity, PreparedTraceContext, PreparedTracePool, SpanId, SpanOutcome,
    StandardConsole, Tracer, effect, memory_write,
};
use effect_otel::native::{
    BaggagePropagator, InstrumentationScope, OTelSdkError, OTelSdkResult, Resource, Sampler,
    SpanLimits, Temporality, TextMapCompositePropagator, TraceContextPropagator,
    metrics::data::ScopeMetrics,
};
use effect_otel::{
    BorrowedProviders, ExportBuffer, FilterSinkLayer, KeyValue, LatencyUnit, Level, Link,
    LogRouting, MetricDefinition, MetricPolicy, NativeError, NativeInstrument,
    NativeInstrumentKind, OtelBackend, OtelContext, OtelMetricError, OtelMetricRecorder,
    PreparedAttributeWriter, PreparedBatchLimits, PreparedExport, PreparedExportBatch,
    PreparedExportCapacity, PreparedOtelBackendConfig, PreparedOtelRedaction,
    PreparedOtelSignalCapacity, PreparedOwnedProviders, PreparedProviderLifecycle,
    PreparedProviderLifecycleError, PreparedProviderLimits, PreparedShutdown,
    PreparedShutdownRefusal, PreparedShutdownWorkers, Propagation, ProviderFactories, Redaction,
    ShutdownPolicy, Signal, SpanKind, Status, Value, otel, parse_w3c_traceparent_ids,
    validate_w3c_traceparent,
};
use effect_server::partition_demand::layout_envelope;
use effect_tracing::native::{Dispatch, rebuild_interest_cache};
use effect_tracing::{
    FilterLogSink, PreparedSpanAnnotations, PreparedTracingCapacity, SharedDispatch,
    SinkFieldValue, TargetFilter, TracingBackend,
};
use std::alloc::Layout;
use std::collections::BTreeMap;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

/// Exact control-frame count per `TracingFoundation`: `TracingBackend::prepare` +
/// `logger_prepared` + `tracer_prepared` + `Propagation` + `OtelBackend::new_prepared` +
/// cached `OtelBackend::tracer` + `start_prepared` / `close` recipe storage headroom.
const FOUNDATION_CONTROL_FRAMES: usize = 16;

/// Bounded per-span regional metadata sizes for prepared `TracingBackend` + `PreparedTracePool`.
const PREPARED_SPAN_NAME_BYTES: usize = 128;
const PREPARED_SPAN_ANNOTATIONS: usize = 8;
const PREPARED_SPAN_ANNOTATION_BYTES: usize = 256;

/// Bounded per-signal regional capacities for `OtelBackend::new_prepared`
/// and `PreparedDiagnostics` in `REGION_TRACING`.
const PREPARED_SIGNAL_RECORD_BYTES: usize = 2048;
const PREPARED_SIGNAL_MAX_ATTRS: usize = 32;
const PREPARED_SIGNAL_MAX_LINKS: usize = 8;
const PREPARED_DIAG_MESSAGE_BYTES: usize = 256;

/// Frame size reserving recipe storage for `PreparedOwnedProviders::{start, close}` on `controls`.
const LIFECYCLE_RECIPE_FRAME_BYTES: usize = 2048;

/// Exact worst-case JSON bytes per in-flight operation row derived directly from the 14
/// `EventRing::write_inflight_json_into` columns:
/// `op_id` (29) + `subsystem` (31) + `label` (43) + `op_kind` (45) + `resource_id` (35) +
/// `trace_id` (46) + `span_id` (29) + `parent_span_id` (36) + `state` (30) + `age_ms` (30) +
/// `queue_wait_ms` (37) + `exec_ms` (31) + `pickup_wait_ms` (38) + `cancel_requested` (24) +
/// object delimiters & array separator (3).
const MAX_INFLIGHT_ROW_BYTES: usize =
    29 + 31 + 43 + 45 + 35 + 46 + 29 + 36 + 30 + 30 + 37 + 31 + 38 + 24 + 3;

/// Exact worst-case outer JSON envelope bytes for `OtelState::export_snapshot` excluding
/// the `inflight.ops` entries: 4 string fields (with 2x JSON-escape headroom for
/// `service_name`), 16 `u64` counter fields, 1 `bool` field, and `inflight` wrapper keys.
const EXPORT_SNAPSHOT_HEADER_BYTES: usize =
    28 + 17 + (MAX_SERVICE_NAME_BYTES * 2) + 28 + 40 + (51 * 16) + 26 + 100;

/// Zero-sized working set for `PreparedShutdownWorkers<OtelShutdownWork>` in `REGION_OTEL`.
pub struct OtelShutdownWork;

// SAFETY: Zero-sized working set carrying zero native heap allocations.
unsafe impl ProviderWorkingSet for OtelShutdownWork {
    const CONTRACT: &'static str = "mandrill regional otel shutdown worker";
}

struct OtelShutdownDiagSink(Arc<ExportCounters>);

// SAFETY: Regional diagnostic sink lease carrying per-runtime `Arc<ExportCounters>` with
// non-empty contract identity and zero external allocations on `deliver`.
unsafe impl ProviderDiagnosticSinkLease for OtelShutdownDiagSink {
    const CONTRACT: &'static str = "mandrill regional otel shutdown diagnostic sink";

    fn deliver(self, event: ProviderDiagnostic) {
        self.0.shutdown_diagnostics.fetch_add(1, Ordering::Release);
        drop(event.payload);
    }
}

/// Convert `effect::LogLevel` to `tracing::Level` for `OtelBackend` filtering and emission.
#[must_use]
pub const fn log_level_to_otel_level(level: LogLevel) -> Level {
    match level {
        LogLevel::Debug => Level::DEBUG,
        LogLevel::Info => Level::INFO,
        LogLevel::Warn => Level::WARN,
        LogLevel::Error => Level::ERROR,
    }
}

/// Construct the active thread-local W3C `OtelContext` when a non-zero trace is active.
#[must_use]
pub fn active_call_otel_context() -> Option<OtelContext> {
    let (hi, lo, sid, parent_sid) = call_trace_quad();
    if hi == 0 && lo == 0 {
        return None;
    }
    let eff_sid = if sid != 0 { sid } else { 1 };
    Some(OtelContext::from_trace_ids_with_parent(
        hi,
        lo,
        eff_sid,
        parent_sid,
        0x01,
    ))
}

/// Emit a zero-allocation borrowed structured log record directly on `backend`, attaching
/// the calling thread's active W3C trace/span context when present.
pub fn emit_structured_borrowed_on_backend(
    backend: &OtelBackend,
    level: LogLevel,
    target: &'static str,
    event: &'static str,
    fields: &[(&'static str, SinkFieldValue<'_>)],
) {
    let otel_level = log_level_to_otel_level(level);
    if !backend.allows(target, otel_level) {
        return;
    }
    let ctx = active_call_otel_context();
    backend.emit_structured_log_borrowed(otel_level, target, event, fields, ctx.as_ref());
}

fn with_redacted_metric_kvs<R>(
    labels: &[(&'static str, &str)],
    on_kvs: impl FnOnce(&[KeyValue]) -> R,
) -> R {
    let mut filtered: [(&'static str, &str); 8] = [("", ""); 8];
    let mut count = 0_usize;
    for &(k, v) in labels {
        if !k.is_empty()
            && !is_forbidden_telemetry_key(k)
            && let Some(slot) = filtered.get_mut(count)
        {
            *slot = (k, v);
            count += 1;
        }
    }
    let mk = |(key, val): (&'static str, &str)| KeyValue::new(key, val.to_owned());
    match filtered.get(..count).unwrap_or(&[]) {
        [] => on_kvs(&[]),
        [kv0] => on_kvs(&[mk(*kv0)]),
        [kv0, kv1] => on_kvs(&[mk(*kv0), mk(*kv1)]),
        [kv0, kv1, kv2] => on_kvs(&[mk(*kv0), mk(*kv1), mk(*kv2)]),
        [kv0, kv1, kv2, kv3] => on_kvs(&[mk(*kv0), mk(*kv1), mk(*kv2), mk(*kv3)]),
        rest => {
            let owned: Vec<KeyValue> = rest.iter().copied().map(mk).collect();
            on_kvs(&owned)
        }
    }
}

fn apply_native_measurement(
    inst: &NativeInstrument,
    value: MetricValue,
    kvs: &[KeyValue],
) -> Result<(), OtelMetricError> {
    match (inst, value) {
        (NativeInstrument::CounterU64(c), MetricValue::Counter(v)) => c.add(v, kvs),
        (NativeInstrument::GaugeI64(g), MetricValue::Gauge(GaugeValue::Integer(v))) => {
            g.record(i64::try_from(v).map_err(|_| OtelMetricError::PrecisionLoss)?, kvs);
        }
        (NativeInstrument::GaugeF64(g), MetricValue::Gauge(GaugeValue::Float(v)))
            if v.is_finite() =>
        {
            g.record(v, kvs);
        }
        (NativeInstrument::HistogramU64(h), MetricValue::Latency(dur)) => {
            h.record(LatencyUnit::Nanoseconds.exact(dur)?, kvs);
        }
        (
            NativeInstrument::CounterU64(_)
            | NativeInstrument::CounterF64(_)
            | NativeInstrument::UpDownI64(_)
            | NativeInstrument::UpDownF64(_)
            | NativeInstrument::GaugeI64(_)
            | NativeInstrument::GaugeU64(_)
            | NativeInstrument::GaugeF64(_)
            | NativeInstrument::HistogramU64(_)
            | NativeInstrument::HistogramF64(_),
            MetricValue::Counter(_)
            | MetricValue::Gauge(GaugeValue::Integer(_) | GaugeValue::Float(_))
            | MetricValue::Latency(_),
        ) => return Err(OtelMetricError::WrongKind),
    }
    Ok(())
}

/// Record a single runtime metric observation ONCE directly on `recorder` without `BTreeMap`
/// allocation or `SyncWake` side-runners.
pub fn record_metric_on_recorder(
    recorder: &OtelMetricRecorder,
    name: &'static str,
    kind: MetricKind,
    labels: &[(&'static str, &str)],
    value: MetricValue,
) {
    let def = match (kind, value) {
        (MetricKind::Counter, MetricValue::Counter(_)) => MetricDefinition {
            kind: NativeInstrumentKind::CounterU64,
            unit: Arc::from(""),
            latency_unit: None,
        },
        (MetricKind::Gauge, MetricValue::Gauge(GaugeValue::Integer(_))) => MetricDefinition {
            kind: NativeInstrumentKind::GaugeI64,
            unit: Arc::from(""),
            latency_unit: None,
        },
        (MetricKind::Gauge, MetricValue::Gauge(GaugeValue::Float(v))) if v.is_finite() => {
            MetricDefinition {
                kind: NativeInstrumentKind::GaugeF64,
                unit: Arc::from(""),
                latency_unit: None,
            }
        }
        (MetricKind::Latency, MetricValue::Latency(_)) => MetricDefinition {
            kind: NativeInstrumentKind::HistogramU64,
            unit: Arc::from(LatencyUnit::Nanoseconds.unit()),
            latency_unit: Some(LatencyUnit::Nanoseconds),
        },
        (
            MetricKind::Counter | MetricKind::Gauge | MetricKind::Latency,
            MetricValue::Counter(_)
            | MetricValue::Gauge(GaugeValue::Integer(_) | GaugeValue::Float(_))
            | MetricValue::Latency(_),
        ) => return,
    };
    with_redacted_metric_kvs(labels, |kvs| {
        let _ = recorder.use_native(name, def, |inst| apply_native_measurement(inst, value, kvs));
    });
}

/// Construct the canonical `MetricPolicy` shared by `memory::compute_otel_demand` and
/// `OtelMetricRecorder::new_prepared`.
#[must_use]
pub fn build_otel_metric_policy(metric_cap: NonZeroUsize) -> MetricPolicy {
    let series_per_desc = metric_cap.min(OTEL_METRIC_SERIES_PER_DESCRIPTOR);
    MetricPolicy::new(
        metric_cap,
        series_per_desc,
        |d| Ok(default_metric_definition(d)),
        redact_metric_labels,
    )
}

thread_local! {
    static CALL_TRACE_CTX: core::cell::Cell<(u64, u64, u64, u64)> =
        const { core::cell::Cell::new((0, 0, 0, 0)) };
}

/// Read the calling thread's zero-lock per-call W3C trace context
/// `(trace_id_hi, trace_id_lo, span_id)`.
#[must_use]
pub fn call_trace_triplet() -> (u64, u64, u64) {
    let (hi, lo, sid, _) = CALL_TRACE_CTX.with(core::cell::Cell::get);
    (hi, lo, sid)
}

/// Read the calling thread's zero-lock per-call W3C trace context including parent span ID:
/// `(trace_id_hi, trace_id_lo, span_id, parent_span_id)`.
#[must_use]
pub fn call_trace_quad() -> (u64, u64, u64, u64) {
    CALL_TRACE_CTX.with(core::cell::Cell::get)
}

/// Execute `f` with a scoped thread-local W3C trace context, unconditionally restoring
/// the prior context on return or unwind via `effect::effect_drop_guard!`.
pub fn with_call_trace<T>(
    hi: u64,
    lo: u64,
    sid: u64,
    parent_sid: u64,
    f: impl FnOnce() -> T,
) -> T {
    let prev = CALL_TRACE_CTX.with(|cell| cell.replace((hi, lo, sid, parent_sid)));
    let _guard = effect::effect_drop_guard! {
        value: prev,
        cleanup: (|saved: (u64, u64, u64, u64)| {
            CALL_TRACE_CTX.with(|cell| cell.set(saved));
        }) as fn((u64, u64, u64, u64)),
    };
    f()
}

/// Fixed UTF-8 stack buffer capacity for `service_name` / `span_name` metadata (zero heap `String`).
const MAX_SERVICE_NAME_BYTES: usize = 256;

/// Fixed-capacity UTF-8 stack slot for service/span names (zero global-heap `String`).
#[derive(Clone, Copy)]
pub struct ServiceNameSlot {
    buf: [u8; MAX_SERVICE_NAME_BYTES],
    len: usize,
}

impl ServiceNameSlot {
    #[must_use]
    pub const fn empty() -> Self {
        Self {
            buf: [0_u8; MAX_SERVICE_NAME_BYTES],
            len: 0,
        }
    }

    #[must_use]
    pub fn new(raw: &str) -> Self {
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

    #[must_use]
    pub fn as_str(&self) -> &str {
        self.buf
            .get(..self.len)
            .and_then(|bytes| core::str::from_utf8(bytes).ok())
            .unwrap_or("")
    }
}

impl core::ops::Deref for ServiceNameSlot {
    type Target = str;

    fn deref(&self) -> &Self::Target {
        self.as_str()
    }
}

/// Standard OpenTelemetry defaults when `OtelRuntimeConfig::default()` is initialized on boot.
const DEFAULT_SERVICE_NAME: &str = "mandrill-runtime";
const DEFAULT_SHUTDOWN_BUDGET_MS: u64 = 5_000;
const DEFAULT_BATCH_QUEUE: u32 = 256;
const DEFAULT_BATCH_SIZE: u32 = 64;

/// Canonical 21 lowercase substring stems matching ACL2 Domain 25
/// `obs-sensitive-key-stems` 1:1 (plus exact ASCII case-insensitive `"param"`).
const SECRET_TELEMETRY_STEMS: &[&str] = &[
    "password",
    "passwd",
    "token",
    "secret",
    "cookie",
    "set-cookie",
    "authorization",
    "csrf",
    "mfa",
    "totp",
    "sql_param",
    "bind_param",
    "pii",
    "email",
    "ssn",
    "credit_card",
    "session_id_raw",
    "api_key",
    "apikey",
    "credential",
    "private_key",
];

/// Zero-allocation ASCII case-insensitive substring matcher (`needle` is ASCII lowercase).
fn contains_ascii_icase(hay: &str, needle: &str) -> bool {
    let h = hay.as_bytes();
    let n = needle.as_bytes();
    if n.is_empty() {
        return true;
    }
    if h.len() < n.len() {
        return false;
    }
    h.windows(n.len()).any(|win| win.eq_ignore_ascii_case(n))
}

fn is_forbidden_telemetry_key(key: &str) -> bool {
    SECRET_TELEMETRY_STEMS
        .iter()
        .any(|stem| contains_ascii_icase(key, stem))
        || key.eq_ignore_ascii_case("param")
}

fn scan_kv_value_end(bytes: &[u8], start: usize) -> usize {
    if bytes.get(start) == Some(&b'"') {
        let mut pos = start.saturating_add(1);
        while let Some(&b) = bytes.get(pos) {
            pos = pos.saturating_add(1);
            if b == b'\\' && pos < bytes.len() {
                pos = pos.saturating_add(1);
                while bytes.get(pos).is_some_and(|c| (c & 0xC0) == 0x80) {
                    pos = pos.saturating_add(1);
                }
            } else if b == b'"' {
                break;
            }
        }
        return pos;
    }
    let mut pos = start;
    while bytes.get(pos).is_some_and(|b| !b.is_ascii_whitespace()) {
        pos = pos.saturating_add(1);
    }
    pos
}

/// Redact sensitive `key=value` tokens in structured log messages matching ACL2 Domain 25 1:1.
fn message_has_sensitive_key(msg: &str) -> bool {
    let bytes = msg.as_bytes();
    let mut pos = 0_usize;
    while pos < bytes.len() {
        while bytes.get(pos).is_some_and(u8::is_ascii_whitespace) {
            pos = pos.saturating_add(1);
        }
        if pos >= bytes.len() {
            break;
        }
        let tok_start = pos;
        while bytes
            .get(pos)
            .is_some_and(|b| *b != b'=' && !b.is_ascii_whitespace())
        {
            pos = pos.saturating_add(1);
        }
        if bytes.get(pos) != Some(&b'=') {
            continue;
        }
        let key = msg.get(tok_start..pos).unwrap_or("");
        if !key.is_empty() && is_forbidden_telemetry_key(key) {
            return true;
        }
        pos = scan_kv_value_end(bytes, pos.saturating_add(1));
    }
    false
}

fn redact_log_message(msg: &str) -> Arc<str> {
    if !msg.contains('=') || !message_has_sensitive_key(msg) {
        return Arc::from(msg);
    }
    let bytes = msg.as_bytes();
    let mut out = String::with_capacity(msg.len());
    let mut pos = 0_usize;
    while pos < bytes.len() {
        let ws_start = pos;
        while bytes.get(pos).is_some_and(u8::is_ascii_whitespace) {
            pos = pos.saturating_add(1);
        }
        out.push_str(msg.get(ws_start..pos).unwrap_or(""));
        if pos >= bytes.len() {
            break;
        }
        let tok_start = pos;
        while bytes
            .get(pos)
            .is_some_and(|b| *b != b'=' && !b.is_ascii_whitespace())
        {
            pos = pos.saturating_add(1);
        }
        if bytes.get(pos) != Some(&b'=') {
            out.push_str(msg.get(tok_start..pos).unwrap_or(""));
            continue;
        }
        let key = msg.get(tok_start..pos).unwrap_or("");
        let val_end = scan_kv_value_end(bytes, pos.saturating_add(1));
        if !key.is_empty() && is_forbidden_telemetry_key(key) {
            out.push_str(key);
            out.push_str("=[REDACTED]");
        } else {
            out.push_str(msg.get(tok_start..val_end).unwrap_or(""));
        }
        pos = val_end;
    }
    Arc::from(out)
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
        let otlp_timeout = Duration::from_millis(cfg.shutdown_budget_ms);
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
    shutdown_diagnostics: AtomicU64,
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

    fn reset(&self) {
        for slot in &self.batches {
            slot.store(0, Ordering::Release);
        }
        for slot in &self.records {
            slot.store(0, Ordering::Release);
        }
        for slot in &self.final_disc_batches {
            slot.store(0, Ordering::Release);
        }
        for slot in &self.final_disc_records {
            slot.store(0, Ordering::Release);
        }
        self.shutdown_completed.store(false, Ordering::Release);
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
    _tracing_backend: TracingBackend,
    tracing_region: RegionId,
    otel_region: RegionId,
    span_cap: NonZeroUsize,
}

/// Prepare regional prepared `TracingBackend`, `Logger`, and `Tracer`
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
        .ok_or((MandrillStatus::InvalidConfig, "tokio_task_admission must be > 0"))?;
    let lifecycle_storage_layout = Layout::from_size_align(LIFECYCLE_RECIPE_FRAME_BYTES, 64)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid otel control frame layout"))?;
    let ctrl_layout = layout_envelope(&[
        TracingBackend::logger_prepared_control_frame_layout(&redact_prepared_trace_annotations),
        TracingBackend::tracer_prepared_control_frame_layout(&redact_prepared_span_annotations),
        OtelBackend::control_frame_layout(),
        OtelBackend::prepared_signals_control_frame_layout(),
        Propagation::control_frame_layout::<TextMapCompositePropagator>(),
        PreparedOwnedProviders::<OtelShutdownWork>::close_work_frame_layout(),
        lifecycle_storage_layout,
    ])
    .map_err(map_mem)?;
    let controls = memory
        .frames(tracing_region, FOUNDATION_CONTROL_FRAMES, ctrl_layout)
        .map_err(map_mem)?;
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
            _tracing_backend: prepared_backend,
            tracing_region,
            otel_region,
            span_cap,
        }),
    ))
}

struct PreparedShutdownLane {
    workers: PreparedShutdownWorkers<OtelShutdownWork>,
    diag_pool: FramePool<'static>,
    panics: PreparedPanicPool,
    command: PreparedShutdown<OtelShutdownWork>,
}

fn retire_shutdown_lane(
    mut workers: PreparedShutdownWorkers<OtelShutdownWork>,
    diag_pool: FramePool<'static>,
    panics: PreparedPanicPool,
) {
    workers.join();
    drop(workers);
    drop(diag_pool);
    drop(panics);
}

fn reserve_shutdown_budget(
    pool: &FramePool<'static>,
    counters: &Arc<ExportCounters>,
) -> Result<ProviderBudget<OtelShutdownWork>, MemoryError> {
    let mk = || -> Result<PreparedDiagnosticLease, MemoryError> {
        let res = pool.reserve::<OtelShutdownDiagSink>()?;
        PreparedDiagnosticLease::new(res, OtelShutdownDiagSink(Arc::clone(counters)))
            .map_err(|_| MemoryError::NoSlot)
    };
    Ok(ProviderBudget {
        working_set: OtelShutdownWork,
        notification: mk()?,
        worker_retirement: mk()?,
        execution_retirement: mk()?,
    })
}

const fn map_shutdown_refusal(err: ProviderRefusal) -> (MandrillStatus, &'static str) {
    match err {
        ProviderRefusal::Closed => (MandrillStatus::Closed, "otel shutdown provider closed"),
        ProviderRefusal::Memory(m) => (map_memory_status(m), "otel shutdown provider memory refused"),
        ProviderRefusal::InvalidEnvelope => {
            (MandrillStatus::InvalidConfig, "invalid otel shutdown provider envelope")
        }
        ProviderRefusal::InsufficientWorkers => (
            MandrillStatus::InvalidConfig,
            "otel shutdown provider insufficient workers",
        ),
    }
}

const fn map_shutdown_startup_err(err: &ProviderStartupError) -> (MandrillStatus, &'static str) {
    match err {
        ProviderStartupError::Reservation(r) | ProviderStartupError::DuringStartup(r, _) => {
            map_shutdown_refusal(*r)
        }
        ProviderStartupError::Thread(_, _) => (
            MandrillStatus::InternalDefect,
            "otel shutdown worker thread spawn failed",
        ),
        ProviderStartupError::Context(_, _) => (
            MandrillStatus::InternalDefect,
            "otel shutdown worker context panicked",
        ),
        ProviderStartupError::WorkerStartupLost(_) => (
            MandrillStatus::InternalDefect,
            "otel shutdown worker exited before startup completed",
        ),
    }
}

struct ActiveOtelRuntime {
    owned: PreparedOwnedProviders<OtelShutdownWork>,
    borrowed: BorrowedProviders,
    export: Arc<PreparedExport>,
    backend: OtelBackend,
    tracer: Tracer,
    metrics: OtelMetricRecorder,
    propagation: Propagation,
    shutdown_workers: PreparedShutdownWorkers<OtelShutdownWork>,
    shutdown_diag_pool: FramePool<'static>,
    shutdown_panics: PreparedPanicPool,
    service_name: ServiceNameSlot,
    exporter_kind: ExporterKind,
    log_routing: LogRouting,
}

struct PreparedStartArgs<'a> {
    memory: &'a PreparedMemory<'static>,
    otel_region: RegionId,
    controls: &'a FramePool<'static>,
    span_cap: NonZeroUsize,
    factories: ProviderFactories,
    command: PreparedShutdown<OtelShutdownWork>,
    shutdown_policy: ShutdownPolicy,
}

struct PreparedRuntimeHandles {
    borrowed: BorrowedProviders,
    backend: OtelBackend,
    tracer: Tracer,
    metrics: OtelMetricRecorder,
    propagation: Propagation,
    dispatch: Dispatch,
}

struct ActiveRuntimeAssembleArgs<'a> {
    memory: &'a PreparedMemory<'static>,
    owned: PreparedOwnedProviders<OtelShutdownWork>,
    export: Arc<PreparedExport>,
    controls: &'a FramePool<'static>,
    tracing_region: RegionId,
    otel_region: RegionId,
    span_cap: NonZeroUsize,
    metric_policy: MetricPolicy,
    shutdown_workers: PreparedShutdownWorkers<OtelShutdownWork>,
    shutdown_diag_pool: FramePool<'static>,
    shutdown_panics: PreparedPanicPool,
    sink: &'a Arc<FilterLogSink>,
    valid: &'a ValidatedRuntimeConfig,
}

/// Borrowed parameters for `OtelState::log_structured`.
pub struct StructuredLogInput<'a> {
    pub level_code: u32,
    pub target: &'a str,
    pub event: &'a str,
    pub message: &'a str,
    pub trace_id_hi: u64,
    pub trace_id_lo: u64,
    pub span_id: u64,
    pub parent_span_id: u64,
}

/// Thin C-ABI state bridging `effect_otel` + `effect_tracing` for `MandrillRuntimeInner`.
pub struct OtelState {
    env: Arc<MandrillRuntimeEnv>,
    effect_transport: Arc<EffectTransportState>,
    enabled: bool,
    metric_cap: NonZeroUsize,
    sink: MetadataLock<Option<Arc<FilterLogSink>>>,
    dispatch_slot: SharedDispatch,
    foundation: MetadataLock<Option<TracingFoundation>>,
    live: Arc<MetadataLock<Option<ActiveOtelRuntime>>>,
    counters: Arc<ExportCounters>,
    spans: MetadataLock<Option<FixedIndex<'static, u64, (SpanId, OtelContext)>>>,
    last_config_meta: MetadataLock<(ServiceNameSlot, ExporterKind, LogRouting)>,
    next_handle: AtomicU64,
    spans_ended: AtomicU64,
    logs_emitted: AtomicU64,
    filter_gen: AtomicU64,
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
    /// Prepare `OtelState`, regional `FilterLogSink::prepare_in`, and regional span handle slab,
    /// then boot default `OwnedProviders`.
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
        let metric_cap = usize::try_from(diagnostic_capacity)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, "diagnostic_capacity must be > 0"))?;
        let (spans, sink) = if let Some(ref f) = foundation {
            let alloc = memory
                .allocator(f.otel_region)
                .map_err(|e| (map_memory_status(e), "otel span index allocator failed"))?;
            let spans_idx = FixedIndex::prepare(alloc, f.span_cap.get())
                .map_err(|e| (map_memory_status(e), "otel regional span FixedIndex refused"))?;
            let sink_cap = filter_log_sink_capacity(diagnostic_capacity)?;
            let _ = sink_cap
                .partition_demand()
                .map_err(|e| (map_memory_status(e), "FilterLogSink regional demand invalid"))?;
            let prepared_sink = FilterLogSink::prepare_in(
                memory,
                f.tracing_region,
                sink_cap,
                is_forbidden_telemetry_key,
            )
            .map_err(|e| (map_memory_status(e), "FilterLogSink regional preparation refused"))?
            .with_console(Arc::new(StandardConsole));
            (Some(spans_idx), Some(Arc::new(prepared_sink)))
        } else {
            (None, None)
        };
        let state = Self {
            env,
            effect_transport,
            enabled,
            metric_cap,
            sink: MetadataLock::new(sink),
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
            filter_gen: AtomicU64::new(1),
        };
        if enabled {
            state.configure_runtime(memory, &OtelRuntimeConfig::default())?;
        }
        Ok(state)
    }

    fn active_sink(&self) -> Option<Arc<FilterLogSink>> {
        self.sink.with(|slot| slot.as_ref().map(Arc::clone))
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

    /// Clone the live `OtelBackend`, cached `Tracer`, and `Propagation` without allocating a
    /// new control frame per server host start.
    #[must_use]
    pub(crate) fn active_backend_tracer_and_propagation(
        &self,
    ) -> Option<(OtelBackend, Tracer, Propagation)> {
        if !self.enabled {
            return None;
        }
        self.live.with(|slot| {
            let active = slot.as_ref()?;
            let backend = active.backend.try_clone().ok()?;
            let tracer = active.tracer.try_clone().ok()?;
            let propagation = active.propagation.try_clone().ok()?;
            Some((backend, tracer, propagation))
        })
    }

    const fn require_enabled(&self) -> BridgeResult<()> {
        if self.enabled {
            Ok(())
        } else {
            Err((MandrillStatus::SubsystemDisabled, "otel/tracing subsystem disabled"))
        }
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

    fn prepare_shutdown_lane(
        &self,
        memory: &PreparedMemory<'static>,
        otel_region: RegionId,
    ) -> BridgeResult<PreparedShutdownLane> {
        let map_mem = |e: MemoryError| (map_memory_status(e), "otel shutdown lane memory refused");
        let panics = PreparedPanicPool::prepare(
            memory,
            otel_region,
            PreparedPanicConfig {
                slots: PreparedShutdownWorkers::<OtelShutdownWork>::PARKED_SHUTDOWN_PANICS,
                bytes_per_message: Bytes::new(PREPARED_DIAG_MESSAGE_BYTES),
                overflow: self.env.policy.panic_message_overflow,
            },
        )
        .map_err(map_mem)?;
        let diag_pool = memory
            .frames(otel_region, 3, Layout::new::<OtelShutdownDiagSink>())
            .map_err(map_mem)?;
        let workers = PreparedShutdownWorkers::<OtelShutdownWork>::prepare(
            memory,
            otel_region,
            NonZeroUsize::MIN,
            ProviderNativeEnvelope {
                workers: 1,
                stack_bytes: 512 * 1024,
                contract: OtelShutdownWork::CONTRACT,
            },
            &panics,
        )
        .map_err(|err| map_shutdown_startup_err(&err))?;
        let budget = match reserve_shutdown_budget(&diag_pool, &self.counters) {
            Ok(b) => b,
            Err(e) => {
                retire_shutdown_lane(workers, diag_pool, panics);
                return Err(map_mem(e));
            }
        };
        let command = match workers.reserve(budget) {
            Ok(cmd) => cmd,
            Err(PreparedShutdownRefusal::Memory(m)) => {
                retire_shutdown_lane(workers, diag_pool, panics);
                return Err(map_mem(m));
            }
            Err(PreparedShutdownRefusal::Provider(r)) => {
                retire_shutdown_lane(workers, diag_pool, panics);
                return Err(map_shutdown_refusal(r));
            }
        };
        Ok(PreparedShutdownLane {
            workers,
            diag_pool,
            panics,
            command,
        })
    }

    fn start_prepared_providers(
        &self,
        args: PreparedStartArgs<'_>,
    ) -> BridgeResult<PreparedOwnedProviders<OtelShutdownWork>> {
        let PreparedStartArgs {
            memory,
            otel_region,
            controls,
            span_cap,
            factories,
            command,
            shutdown_policy,
        } = args;
        let map_mem = |e: MemoryError| (map_memory_status(e), "otel prepared startup refused");
        let lifecycle = PreparedProviderLifecycle::prepare(
            memory,
            otel_region,
            factories,
            span_cap,
            1,
            command,
        )
        .map_err(map_mem)?;
        let start_storage: EffectConstruction<MandrillRuntimeEnv, PreparedProviderLifecycleError> =
            effect! {
                construction;
                pool: controls,
                on_capacity: PreparedProviderLifecycleError::Observe,
            }
            .map_err(map_mem)?;
        let start_prog = otel! {
            start_prepared;
            storage: &start_storage,
            prepared: lifecycle,
            shutdown: shutdown_policy,
        };
        let exit = self
            .env
            .block_on_framed(&start_prog)
            .map_err(|e| (map_memory_status(e), "PreparedOwnedProviders::start frame refused"))?;
        drop(start_prog);
        match exit {
            Exit::Success(o) => Ok(o),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "OTel startup interrupted")),
            Exit::Fail(PreparedProviderLifecycleError::Observe(m)) => Err(map_mem(m)),
            Exit::Fail(_) | Exit::Die(_) | Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "OTel startup failed"))
            }
        }
    }

    fn close_prepared_owned(
        &self,
        owned: &PreparedOwnedProviders<OtelShutdownWork>,
    ) -> Result<Exit<(), PreparedProviderLifecycleError>, MemoryError> {
        let controls = self.foundation.with(|slot| {
            slot.as_ref()
                .ok_or(MemoryError::Closed)
                .and_then(|f| f.controls.try_clone())
        })?;
        let close_storage: EffectConstruction<MandrillRuntimeEnv, PreparedProviderLifecycleError> =
            effect! {
                construction;
                pool: &controls,
                on_capacity: PreparedProviderLifecycleError::Observe,
            }?;
        let close_prog = otel! {
            close;
            storage: &close_storage,
            source: owned,
        };
        self.env.block_on_framed(&close_prog)
    }

    /// Reconfigure live `PreparedOwnedProviders`, `PreparedExport`, `OtelBackend`, and `FilterLogSink`.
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
        let sink = self
            .active_sink()
            .ok_or((MandrillStatus::Closed, "otel FilterLogSink shut down"))?;
        let (controls, tracing_region, otel_region, span_cap) = self.foundation.with(|slot| {
            let f = slot
                .as_ref()
                .ok_or((MandrillStatus::Closed, "otel foundation shut down"))?;
            Ok((
                f.controls
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "otel control frame clone refused"))?,
                f.tracing_region,
                f.otel_region,
                f.span_cap,
            ))
        })?;
        let metric_policy = build_otel_metric_policy(self.metric_cap);
        let reserved_after_export = Self::reserved_otel_bytes_after_export(&metric_policy)?;
        let PreparedShutdownLane {
            workers,
            diag_pool,
            panics,
            command,
        } = self.prepare_shutdown_lane(memory, otel_region)?;
        let started = (|| -> BridgeResult<(PreparedOwnedProviders<OtelShutdownWork>, Arc<PreparedExport>)> {
            let (export, bytes_per_batch) =
                self.build_prepared_export(memory, otel_region, &valid, reserved_after_export)?;
            let factories = build_provider_factories(
                &valid,
                span_cap,
                self.metric_cap,
                Bytes::new(bytes_per_batch),
                Arc::clone(&export),
            )?;
            let owned = self.start_prepared_providers(PreparedStartArgs {
                memory,
                otel_region,
                controls: &controls,
                span_cap,
                factories,
                command,
                shutdown_policy: valid.shutdown_policy,
            })?;
            Ok((owned, export))
        })();
        let (owned, export) = match started {
            Ok(pair) => pair,
            Err(err) => {
                retire_shutdown_lane(workers, diag_pool, panics);
                return Err(err);
            }
        };
        let (active, dispatch) = self.assemble_active_runtime(ActiveRuntimeAssembleArgs {
            memory,
            owned,
            export,
            controls: &controls,
            tracing_region,
            otel_region,
            span_cap,
            metric_policy,
            shutdown_workers: workers,
            shutdown_diag_pool: diag_pool,
            shutdown_panics: panics,
            sink: &sink,
            valid: &valid,
        })?;
        self.install_active_runtime(&sink, &valid, active, dispatch)
    }

    fn reserved_otel_bytes_after_export(metric_policy: &MetricPolicy) -> BridgeResult<usize> {
        let map_mem = |e: MemoryError| (map_memory_status(e), "otel metric/lifecycle demand invalid");
        let metric_bytes = otel_metric_capacity()
            .partition_demand(metric_policy)
            .map_err(map_mem)?
            .partition_bytes
            .get();
        let lifecycle_bytes = PreparedProviderLifecycle::<OtelShutdownWork>::partition_demand(1)
            .map_err(map_mem)?
            .partition_bytes
            .get();
        Ok(metric_bytes.saturating_add(lifecycle_bytes))
    }

    fn install_active_runtime(
        &self,
        sink: &Arc<FilterLogSink>,
        valid: &ValidatedRuntimeConfig,
        active: ActiveOtelRuntime,
        dispatch: Dispatch,
    ) -> BridgeResult<()> {
        let map_mem = |e: MemoryError| (map_memory_status(e), "otel runtime handle clone refused");
        let env_backend = active.backend.try_clone().map_err(map_mem)?;
        let env_tracer = active.tracer.try_clone().map_err(map_mem)?;
        let env_metrics = active.metrics.try_clone().map_err(map_mem)?;
        sink.try_apply_filter(valid.parsed_filter.clone(), valid.console_output, valid.json_format)
            .map_err(|_| {
                (
                    MandrillStatus::InvalidConfig,
                    "tracing filter exceeds regional rule capacity",
                )
            })?;
        self.env.event_ring.set_trace_enabled(valid.trace_event_ring);
        self.counters.reset();
        self.last_config_meta.with(|m| {
            *m = (
                ServiceNameSlot::new(&valid.service_name),
                valid.exporter_kind,
                valid.log_routing,
            );
        });
        self.env
            .set_otel_backend(Some(env_backend), Some(env_tracer), Some(env_metrics));
        self.live.with(|slot| *slot = Some(active));
        self.dispatch_slot.swap(dispatch);
        Ok(())
    }

    fn build_prepared_export(
        &self,
        memory: &PreparedMemory<'static>,
        otel_region: RegionId,
        valid: &ValidatedRuntimeConfig,
        reserved_after_export: usize,
    ) -> BridgeResult<(Arc<PreparedExport>, usize)> {
        let usage = memory
            .usage(otel_region)
            .map_err(|e| (map_memory_status(e), "otel region usage query failed"))?;
        let avail = usage
            .committed
            .get()
            .saturating_sub(usage.active_backing.get())
            .saturating_sub(reserved_after_export);
        let batch_slots = NonZeroUsize::MIN.saturating_add(2);
        // Reserve 75% of remaining REGION_OTEL headroom when OTLP is active so
        // `effect::HttpTransport` sub-regions carve cleanly alongside staged export batches.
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
                    Ok(())
                }
            },
        )
        .map(|exp| (Arc::new(exp), bytes_per_batch))
        .map_err(|e| (map_memory_status(e), "otel region underbudget for PreparedExport"))
    }

    fn prepare_otel_signals_and_diagnostics(
        &self,
        memory: &PreparedMemory<'static>,
        tracing_region: RegionId,
        span_cap: NonZeroUsize,
    ) -> BridgeResult<(
        PreparedOtelSignalCapacity,
        PreparedOtelRedaction,
        PreparedDiagnostics,
    )> {
        let map_mem = |e: MemoryError| (map_memory_status(e), "otel prepared signals refused");
        let signal_cap = PreparedOtelSignalCapacity {
            tracing: PreparedTracingCapacity {
                spans: span_cap,
                name_bytes: Bytes::new(PREPARED_SPAN_NAME_BYTES),
                annotations: PREPARED_SPAN_ANNOTATIONS,
                annotation_bytes: Bytes::new(PREPARED_SPAN_ANNOTATION_BYTES),
            },
            records: span_cap,
            record_bytes: Bytes::new(PREPARED_SIGNAL_RECORD_BYTES),
            event_name_bytes: Bytes::new(PREPARED_SPAN_NAME_BYTES),
            attributes: PREPARED_SIGNAL_MAX_ATTRS,
            links: PREPARED_SIGNAL_MAX_LINKS,
        };
        let _ = signal_cap.partition_demand().map_err(map_mem)?;
        let diag_cap = PreparedDiagnosticCapacity {
            entries: self.metric_cap,
            messages: self.metric_cap,
            bytes_per_message: Bytes::new(PREPARED_DIAG_MESSAGE_BYTES),
            snapshots: NonZeroUsize::MIN,
        };
        let prepared_diagnostics = PreparedDiagnostics::prepare(
            memory,
            tracing_region,
            diag_cap,
            self.env.policy.diagnostic_overflow,
        )
        .map_err(map_mem)?;
        let prepared_redaction = PreparedOtelRedaction::from_functions(
            redact_prepared_span_annotations,
            redact_prepared_otel_attributes,
        );
        Ok((signal_cap, prepared_redaction, prepared_diagnostics))
    }

    fn build_prepared_runtime_handles(
        &self,
        args: &ActiveRuntimeAssembleArgs<'_>,
        metric_policy: MetricPolicy,
    ) -> BridgeResult<PreparedRuntimeHandles> {
        let map_mem = |e: MemoryError| (map_memory_status(e), "otel regional retention refused");
        let borrowed = args.owned.borrowed().map_err(map_mem)?;
        let scope = InstrumentationScope::builder(args.valid.service_name.clone()).build();
        let dispatch = OtelBackend::dispatch_with_layer(
            &borrowed,
            scope.clone(),
            args.valid.log_routing,
            FilterSinkLayer::new(Arc::clone(args.sink)),
        )
        .map_err(|e| map_native_error(&e))?;
        let metrics_for_backend = OtelMetricRecorder::new_prepared(
            borrowed.try_clone().map_err(map_mem)?,
            scope,
            metric_policy,
            args.memory,
            args.otel_region,
            otel_metric_capacity(),
        )
        .map_err(|e| map_metric_error(&e))?;
        let metrics = metrics_for_backend.try_clone().map_err(map_mem)?;
        let propagation = Propagation::new(
            args.controls,
            TextMapCompositePropagator::new(vec![
                Box::new(TraceContextPropagator::new()),
                Box::new(BaggagePropagator::new()),
            ]),
        )
        .map_err(map_mem)?;
        let redaction = Redaction::new(
            |a| Ok(redact_annotations(a)),
            |attrs| Ok(redact_key_values(attrs)),
            |msg| Ok(redact_log_message(msg)),
        );
        let (signal_cap, prepared_redaction, prepared_diagnostics) =
            self.prepare_otel_signals_and_diagnostics(args.memory, args.tracing_region, args.span_cap)?;
        let backend = OtelBackend::new_prepared(PreparedOtelBackendConfig {
            dispatch: dispatch.clone(),
            memory: args.memory,
            region: args.tracing_region,
            controls: args.controls,
            capacity: signal_cap,
            prepared_redaction,
            redaction,
            diagnostics: self.env.diagnostics.clone(),
            prepared_diagnostics,
            providers: borrowed.try_clone().map_err(map_mem)?,
            context: OtelContext::default(),
            metrics: metrics_for_backend,
            span_level: Level::INFO,
            filter_sink: Some(Arc::clone(args.sink)),
        })
        .map_err(map_mem)?;
        let tracer = backend.tracer().map_err(map_mem)?;
        Ok(PreparedRuntimeHandles {
            borrowed,
            backend,
            tracer,
            metrics,
            propagation,
            dispatch,
        })
    }

    fn assemble_active_runtime(
        &self,
        mut args: ActiveRuntimeAssembleArgs<'_>,
    ) -> BridgeResult<(ActiveOtelRuntime, Dispatch)> {
        let metric_policy = core::mem::replace(
            &mut args.metric_policy,
            build_otel_metric_policy(NonZeroUsize::MIN),
        );
        let assembled = self.build_prepared_runtime_handles(&args, metric_policy);
        let ActiveRuntimeAssembleArgs {
            owned,
            export,
            shutdown_workers,
            shutdown_diag_pool,
            shutdown_panics,
            valid,
            ..
        } = args;
        let PreparedRuntimeHandles {
            borrowed,
            backend,
            tracer,
            metrics,
            propagation,
            dispatch,
        } = match assembled {
            Ok(parts) => parts,
            Err(err) => {
                let _ = self.close_prepared_owned(&owned);
                drop(owned);
                retire_shutdown_lane(shutdown_workers, shutdown_diag_pool, shutdown_panics);
                drop(export);
                return Err(err);
            }
        };
        Ok((
            ActiveOtelRuntime {
                owned,
                borrowed,
                export,
                backend,
                tracer,
                metrics,
                propagation,
                shutdown_workers,
                shutdown_diag_pool,
                shutdown_panics,
                service_name: ServiceNameSlot::new(&valid.service_name),
                exporter_kind: valid.exporter_kind,
                log_routing: valid.log_routing,
            },
            dispatch,
        ))
    }

    fn observe_export_discards(&self, export: &PreparedExport) {
        for (sig, label) in [
            (Signal::Traces, "traces"),
            (Signal::Logs, "logs"),
            (Signal::Metrics, "metrics"),
        ] {
            let disc_b = export.discarded_batches(sig);
            let disc_r = export.discarded_records(sig);
            if disc_b > 0 || disc_r > 0 {
                self.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect_otel::exporter",
                    "otel.export.dropped",
                    &[
                        ("signal", SinkFieldValue::Str(label)),
                        ("discarded_batches", SinkFieldValue::I64(usize_to_i64_sat(disc_b))),
                        ("discarded_records", SinkFieldValue::I64(usize_to_i64_sat(disc_r))),
                    ],
                );
            }
        }
    }

    /// Ordered `Logs -> Traces -> Metrics` teardown of active `PreparedOwnedProviders`.
    pub fn shutdown_providers(&self) -> BridgeResult<()> {
        self.require_enabled()?;
        let started = Instant::now();
        let active_export = self
            .live
            .with(|slot| slot.as_ref().map(|a| Arc::clone(&a.export)));
        if let Some(ref exp) = active_export {
            self.observe_export_discards(exp);
        }
        let pre_dur_ms = u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX);
        self.env.otel_emit_borrowed(
            LogLevel::Info,
            "effect_otel::shutdown",
            "otel.shutdown.completed",
            &[
                ("order", SinkFieldValue::Str("logs->traces->metrics")),
                ("dur_ms", SinkFieldValue::I64(u64_to_i64_sat(pre_dur_ms))),
            ],
        );
        CALL_TRACE_CTX.with(|cell| cell.set((0, 0, 0, 0)));
        self.dispatch_slot.clear();
        self.env.clear_otel_backend();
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
            tracer,
            metrics,
            propagation,
            shutdown_workers,
            shutdown_diag_pool,
            shutdown_panics,
            ..
        } = active;
        drop((propagation, metrics, tracer, backend, borrowed));
        let close_res = self.close_prepared_owned(&owned);
        self.counters.record_final_discards(&export);
        drop(owned);
        retire_shutdown_lane(shutdown_workers, shutdown_diag_pool, shutdown_panics);
        drop(export);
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
        if self.enabled {
            let _ = self.shutdown_providers();
        } else {
            self.dispatch_slot.clear();
            self.env.clear_otel_backend();
        }
        self.spans.with(|opt| *opt = None);
        self.foundation.with(|slot| *slot = None);
        self.sink.with(|slot| {
            if let Some(sink) = slot.as_ref() {
                sink.clear_logs();
                sink.clear_spans();
            }
            *slot = None;
        });
    }

    /// Start a real SDK span tracked in `OtelBackend`'s regional `TracingStorage`.
    pub fn span_start(
        &self,
        name: &str,
        parent_traceparent: &str,
        span_kind: u32,
        log_level: u32,
    ) -> BridgeResult<(u64, u64, u64, u64)> {
        self.span_start_with_parent(name, parent_traceparent, 0, span_kind, log_level)
    }

    /// Start a real SDK span with an optional explicit 64-bit `parent_span_id` (and/or W3C `traceparent`).
    pub fn span_start_with_parent(
        &self,
        name: &str,
        parent_traceparent: &str,
        parent_span_id: u64,
        span_kind: u32,
        log_level: u32,
    ) -> BridgeResult<(u64, u64, u64, u64)> {
        if name.trim().is_empty() {
            return Err((MandrillStatus::InvalidArg, "span name must not be empty"));
        }
        let resolved_live_parent = if parent_traceparent.trim().is_empty() && parent_span_id != 0 {
            self.lookup_trace_for_span_id(parent_span_id).or_else(|| {
                let (hi, lo, _, _) = call_trace_quad();
                (hi != 0 || lo != 0).then_some((hi, lo, 0x01))
            })
        } else {
            None
        };
        let (local_id, ctx) = self.with_active(|active| {
            let parent = if !parent_traceparent.trim().is_empty() {
                let extracted = active
                    .propagation
                    .extract_traceparent(parent_traceparent)
                    .map_err(|e| {
                        self.env.otel_emit_borrowed(
                            LogLevel::Warn,
                            "effect_otel::context",
                            "otel.traceparent.malformed",
                            &[("site", SinkFieldValue::Str("span_start"))],
                        );
                        map_native_error(&e)
                    })?;
                if parent_span_id != 0 {
                    let (hi, lo, _, flags) = extracted.trace_ids().ok_or((
                        MandrillStatus::InvalidArg,
                        "traceparent missing valid SpanContext",
                    ))?;
                    Some(OtelContext::from_trace_ids(hi, lo, parent_span_id, flags))
                } else {
                    Some(extracted)
                }
            } else if parent_span_id != 0 {
                let (hi, lo, flags) = resolved_live_parent.ok_or((
                    MandrillStatus::InvalidArg,
                    "parent_span_id requires traceparent or active trace context",
                ))?;
                Some(OtelContext::from_trace_ids(hi, lo, parent_span_id, flags))
            } else {
                None
            };
            active
                .backend
                .start_span(
                    name,
                    &map_span_kind(span_kind),
                    parent.as_ref(),
                    map_otel_level(log_level),
                )
                .map_err(|e| map_native_error(&e))
        })?;
        let (hi, lo, sid, actual_parent_sid, _) = ctx
            .trace_ids_with_parent()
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
        let (prev_hi, prev_lo, prev_sid, _) = CALL_TRACE_CTX.with(core::cell::Cell::get);
        let eff_parent = if actual_parent_sid != 0 {
            actual_parent_sid
        } else if parent_span_id != 0 {
            parent_span_id
        } else if prev_hi == hi && prev_lo == lo && prev_sid != 0 && prev_sid != sid {
            prev_sid
        } else {
            0
        };
        CALL_TRACE_CTX.with(|cell| cell.set((hi, lo, sid, eff_parent)));
        Ok((handle, hi, lo, sid))
    }

    fn lookup_live_span_parent(
        &self,
        target_hi: u64,
        target_lo: u64,
        target_span_id: u64,
    ) -> Option<u64> {
        self.spans.with(|opt| {
            opt.as_ref().and_then(|idx| {
                idx.entries()
                    .iter()
                    .filter_map(|(_, (_, c))| c.trace_ids_with_parent())
                    .find(|&(hi, lo, sid, _, _)| {
                        hi == target_hi && lo == target_lo && sid == target_span_id
                    })
                    .map(|(_, _, _, parent_sid, _)| parent_sid)
            })
        })
    }

    fn lookup_trace_for_span_id(&self, target_span_id: u64) -> Option<(u64, u64, u8)> {
        self.spans.with(|opt| {
            opt.as_ref().and_then(|idx| {
                idx.entries()
                    .iter()
                    .filter_map(|(_, (_, c))| c.trace_ids())
                    .find(|&(_, _, sid, _)| sid == target_span_id)
                    .map(|(hi, lo, _, flags)| (hi, lo, flags))
            })
        })
    }

    fn lookup_span_id_for_trace(&self, trace_id_hi: u64, trace_id_lo: u64) -> Option<u64> {
        self.spans.with(|opt| {
            opt.as_ref().and_then(|idx| {
                idx.entries()
                    .iter()
                    .filter_map(|(_, (_, c))| c.trace_ids())
                    .find(|&(hi, lo, _, _)| hi == trace_id_hi && lo == trace_id_lo)
                    .map(|(_, _, sid, _)| sid)
            })
        })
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
            .map_err(|e| {
                self.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect_otel::context",
                    "otel.traceparent.malformed",
                    &[("site", SinkFieldValue::Str("span_add_link"))],
                );
                map_native_error(&e)
            })?;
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
        let (_, (local_id, ctx)) = self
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
        if let Some((ended_hi, ended_lo, ended_sid, ended_parent_sid, _)) =
            ctx.trace_ids_with_parent()
        {
            let (cur_hi, cur_lo, cur_sid, parent_sid) =
                CALL_TRACE_CTX.with(core::cell::Cell::get);
            if cur_hi == ended_hi && cur_lo == ended_lo && cur_sid == ended_sid {
                let next_ctx = if parent_sid != 0 {
                    self.lookup_live_span_parent(cur_hi, cur_lo, parent_sid)
                        .map_or((0, 0, 0, 0), |grandparent_sid| {
                            let live_grandparent = if grandparent_sid != 0
                                && self
                                    .lookup_live_span_parent(cur_hi, cur_lo, grandparent_sid)
                                    .is_some()
                            {
                                grandparent_sid
                            } else {
                                0
                            };
                            (cur_hi, cur_lo, parent_sid, live_grandparent)
                        })
                } else {
                    (0, 0, 0, 0)
                };
                CALL_TRACE_CTX.with(|cell| cell.set(next_ctx));
            } else if cur_hi == ended_hi && cur_lo == ended_lo && parent_sid == ended_sid {
                let next_parent = if ended_parent_sid != 0
                    && self
                        .lookup_live_span_parent(cur_hi, cur_lo, ended_parent_sid)
                        .is_some()
                {
                    ended_parent_sid
                } else {
                    0
                };
                CALL_TRACE_CTX.with(|cell| cell.set((cur_hi, cur_lo, cur_sid, next_parent)));
            }
        }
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
            let sid = self
                .lookup_span_id_for_trace(trace_id_hi, trace_id_lo)
                .unwrap_or(1);
            OtelContext::from_trace_ids(trace_id_hi, trace_id_lo, sid, 0x01)
        });
        let emit_fn = || {
            self.with_active(|a| {
                a.backend
                    .emit_correlated_log(map_otel_level(level_code), target, message, ctx.as_ref())
                    .map_err(|e| map_native_error(&e))
            })
        };
        if let Some((hi, lo, sid, _)) = ctx.as_ref().and_then(OtelContext::trace_ids) {
            with_call_trace(hi, lo, sid, 0, emit_fn)?;
        } else {
            emit_fn()?;
        }
        self.logs_emitted.fetch_add(1, Ordering::Relaxed);
        Ok(())
    }

    /// Emit a structured, redacted, trace-correlated log record with explicit `event` name,
    /// `span_id`, and `parent_span_id` through `OtelBackend::emit_correlated_log_with_fields`.
    pub fn log_structured(&self, input: &StructuredLogInput<'_>) -> BridgeResult<()> {
        let ctx = (input.trace_id_hi != 0 || input.trace_id_lo != 0).then(|| {
            let eff_sid = if input.span_id != 0 {
                input.span_id
            } else {
                self.lookup_span_id_for_trace(input.trace_id_hi, input.trace_id_lo)
                    .unwrap_or(1)
            };
            OtelContext::from_trace_ids_with_parent(
                input.trace_id_hi,
                input.trace_id_lo,
                eff_sid,
                input.parent_span_id,
                0x01,
            )
        });
        let event_field = (!input.event.is_empty())
            .then(|| [KeyValue::new("event", input.event.to_owned())]);
        let fields: &[KeyValue] = event_field.as_ref().map_or(&[], |arr| arr.as_slice());
        let level = map_otel_level(input.level_code);
        let emit_fn = || {
            self.with_active(|a| {
                a.backend
                    .emit_correlated_log_with_fields(
                        level,
                        input.target,
                        input.message,
                        fields,
                        ctx.as_ref(),
                    )
                    .map_err(|e| map_native_error(&e))
            })
        };
        if let Some((hi, lo, sid, parent_sid, _)) =
            ctx.as_ref().and_then(OtelContext::trace_ids_with_parent)
        {
            with_call_trace(hi, lo, sid, parent_sid, emit_fn)?;
        } else {
            emit_fn()?;
        }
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
            .map_err(|e| map_metric_error(&e))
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
                recorder.record(&sample).map_err(|e| map_metric_error(&e))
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
            5 => Self::record_latency_metric(&recorder, name, latency_unit, f64_val, &labels),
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

    /// Lock-free fast-check whether `target` at `level_code` passes the active `FilterLogSink`.
    #[must_use]
    pub fn filter_allows(&self, target: &str, level_code: u32) -> bool {
        self.active_sink()
            .is_some_and(|sink| sink.allows(target, map_otel_level(level_code)))
    }

    /// Copy retained recent log lines directly into `dst` without heap allocation.
    ///
    /// # Errors
    /// Returns `Err(required_bytes)` if `dst` is smaller than the merged UTF-8 payload.
    pub fn read_recent_logs_into(&self, dst: &mut [u8]) -> Result<usize, usize> {
        self.active_sink()
            .map_or(Ok(0), |sink| sink.read_recent_logs_into(dst))
    }

    /// Copy retained recent span waterfall lines directly into `dst` without heap allocation.
    ///
    /// # Errors
    /// Returns `Err(required_bytes)` if `dst` is smaller than the merged UTF-8 payload.
    pub fn read_recent_spans_into(&self, dst: &mut [u8]) -> Result<usize, usize> {
        self.active_sink()
            .map_or(Ok(0), |sink| sink.read_recent_spans_into(dst))
    }

    pub fn configure_tracing(&self, directives: &str, flags: u32) -> BridgeResult<()> {
        let sink = self.active_sink().ok_or((
            MandrillStatus::SubsystemDisabled,
            "otel/tracing subsystem disabled",
        ))?;
        if sink
            .set_directives_atomic(directives, (flags & 2) != 0, (flags & 4) != 0)
            .is_err()
        {
            let kept_gen = self.filter_gen.load(Ordering::Acquire);
            self.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_tracing::filter",
                "tracing.filter.reload_rejected",
                &[
                    ("err", SinkFieldValue::Str("invalid_directives")),
                    ("kept_gen", SinkFieldValue::I64(u64_to_i64_sat(kept_gen))),
                ],
            );
            return Err((MandrillStatus::InvalidArg, "invalid tracing filter directives"));
        }
        self.env.event_ring.set_trace_enabled((flags & 1) != 0);
        rebuild_interest_cache();
        let next_gen = self.filter_gen.fetch_add(1, Ordering::AcqRel).saturating_add(1);
        self.env.otel_emit_borrowed(
            LogLevel::Info,
            "effect_tracing::filter",
            "tracing.filter.reloaded",
            &[("gen", SinkFieldValue::I64(u64_to_i64_sat(next_gen)))],
        );
        Ok(())
    }

    fn snapshot_provider_meta(
        &self,
    ) -> (&'static str, ServiceNameSlot, ExporterKind, LogRouting, [usize; 3], [usize; 3]) {
        self.live.with(|slot| {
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
        })
    }

    /// Snapshot live export counters, discards, provider status, `last_error_parent_span_id`,
    /// and 3-leg `EventRing` in-flight op state via `effect::JsonWriter`.
    pub fn export_snapshot(&self, last_error_parent_span_id: u64) -> BridgeResult<String> {
        self.require_enabled()?;
        let active_spans = u64::try_from(self.spans.with(|o| o.as_ref().map_or(0, FixedIndex::len)))
            .unwrap_or(u64::MAX);
        let (status, svc, exp, route, disc_b, disc_r) = self.snapshot_provider_meta();
        let inflight_budget = self
            .env
            .event_ring
            .inflight_len()
            .saturating_mul(MAX_INFLIGHT_ROW_BYTES)
            .saturating_add(EXPORT_SNAPSHOT_HEADER_BYTES);
        let mut w = JsonWriter::new(JsonWriterPolicy {
            bytes: NonZeroUsize::new(inflight_budget).unwrap_or(NonZeroUsize::MIN),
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
            ("last_error_parent_span_id", last_error_parent_span_id),
        ] {
            w.property(k)
                .and_then(|()| w.u64(v))
                .map_err(map_j)?;
        }
        w.property("shutdown_completed")
            .and_then(|()| w.boolean(self.counters.shutdown_completed.load(Ordering::Acquire)))
            .map_err(map_j)?;
        w.property("inflight")
            .and_then(|()| self.env.event_ring.write_inflight_json_into(&mut w))
            .map_err(map_j)?;
        w.end_object().map_err(map_j)?;
        String::from_utf8(w.finish().map_err(map_j)?)
            .map_err(|_| (MandrillStatus::InternalDefect, "export snapshot UTF-8 error"))
    }

    /// Submit a real framed `BorrowedProviders::flush` executed on `OtelOpEnv` (`HasOtel`).
    pub fn submit_flush(self: &Arc<Self>, op_id: u64) -> BridgeResult<()> {
        let borrowed = self.with_active(|a| {
            a.borrowed
                .try_clone()
                .map_err(|e| (map_memory_status(e), "BorrowedProviders clone refused"))
        })?;
        let (trace_hi, trace_lo, span_id) = call_trace_triplet();
        let meta = FlushMeta {
            op_id,
            trace_hi,
            trace_lo,
        };
        let state = Arc::clone(self);
        let program = borrowed.flush::<OtelOpEnv>();
        let op_cancel = if op_id != 0 {
            Some(self.env.register_op_cancellation(op_id)?)
        } else {
            None
        };
        let env = Arc::clone(&self.env);
        let res = self.env.spawn_tracked_async_op_with_trace(
            crate::event_ring::InFlightMeta {
                op_id,
                subsystem: "otel",
                label: "flush",
                resource_id: 0,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id,
            },
            drive_framed_flush(env, state, op_cancel, program, meta),
        );
        if res.is_err() && op_id != 0 {
            self.env.unregister_op_cancellation(op_id);
        }
        res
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

fn write_otlp_trace_span_ids(
    jw: &mut JsonWriter,
    trace_id: &impl core::fmt::Display,
    span_id: &impl core::fmt::Display,
) -> OTelSdkResult {
    let map_err = |e: effect::SchemaIssue| OTelSdkError::InternalFailure(e.to_string());
    let mut trace_buf = StackFmt::<40>::new();
    let _ = memory_write! {
        into: trace_buf,
        format: format_args!("{trace_id}"),
    };
    let mut span_buf = StackFmt::<24>::new();
    let _ = memory_write! {
        into: span_buf,
        format: format_args!("{span_id}"),
    };
    jw.property("traceId")
        .and_then(|()| jw.string(trace_buf.as_str()))
        .map_err(map_err)?;
    jw.property("spanId")
        .and_then(|()| jw.string(span_buf.as_str()))
        .map_err(map_err)
}

fn encode_otlp_metrics_batch(
    jw: &mut JsonWriter,
    service_name: &str,
    metrics: &effect_otel::native::metrics::data::ResourceMetrics,
) -> OTelSdkResult {
    let map_err = |e: effect::SchemaIssue| OTelSdkError::InternalFailure(e.to_string());
    jw.property("resourceMetrics").and_then(|()| jw.begin_array()).map_err(map_err)?;
    jw.begin_object().map_err(map_err)?;
    write_otlp_resource(jw, service_name)?;
    jw.property("scopeMetrics").and_then(|()| jw.begin_array()).map_err(map_err)?;
    for sm in metrics.scope_metrics() {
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
    jw.end_array().map_err(map_err)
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
                jw.begin_object().map_err(map_err)?;
                write_otlp_trace_span_ids(
                    jw,
                    &span.span_context.trace_id(),
                    &span.span_context.span_id(),
                )?;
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
                    write_otlp_trace_span_ids(jw, &tc.trace_id, &tc.span_id)?;
                }
                jw.end_object().map_err(map_err)?;
            }
            jw.end_array().map_err(map_err)?;
            jw.end_object().map_err(map_err)?;
            jw.end_array().map_err(map_err)?;
            jw.end_object().map_err(map_err)?;
            jw.end_array().map_err(map_err)?;
        }
        PreparedExportBatch::Metrics(m) => encode_otlp_metrics_batch(jw, service_name, m)?,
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

async fn drive_framed_flush(
    env: Arc<MandrillRuntimeEnv>,
    state: Arc<OtelState>,
    op_cancel: Option<effect::Cancellation>,
    program: Effect<(), effect_otel::LifecycleError, OtelOpEnv>,
    meta: FlushMeta,
) {
    let run_res = match op_cancel {
        Some(cancel) => env.run_otel_cancellable_framed(cancel, program).await,
        None => env.run_otel_framed(program).await,
    };
    let status = match run_res {
        Ok(Exit::Success(())) => MandrillStatus::Ok,
        Ok(Exit::Fail(err)) => classify_flush_lifecycle_error(&err),
        Ok(Exit::Interrupted) => MandrillStatus::Cancelled,
        Ok(Exit::Die(defect)) => defect
            .memory_error()
            .map_or(MandrillStatus::InternalDefect, map_memory_status),
        Ok(Exit::FinalizationFailed(_)) => MandrillStatus::InternalDefect,
        Err(MemoryError::MissingRuntimeStorage) => MandrillStatus::Closed,
        Err(mem) => map_memory_status(mem),
    };
    let active_export = state
        .live
        .with(|slot| slot.as_ref().map(|a| Arc::clone(&a.export)));
    if let Some(ref exp) = active_export {
        state.observe_export_discards(exp);
    }
    let _ = env
        .event_ring
        .push_async(&env, MandrillEvent {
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

fn redact_prepared_otel_attributes(
    attrs: &[KeyValue],
    output: &mut PreparedAttributeWriter<'_>,
) -> Result<(), Defect> {
    for kv in attrs {
        if !is_forbidden_telemetry_key(kv.key.as_str()) {
            output.push(kv).map_err(Defect::from)?;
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
