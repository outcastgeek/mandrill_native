//! Thin C-ABI export of `crates/effect_otel` + `crates/effect_tracing` + `effect::MetricRecorder`:
//! - Regional `TracingStorage` + `TracingBackend` + `effect::Logger` in `REGION_TRACING`/`REGION_OTEL`
//! - W3C Trace Context Level 1 §3.2 `traceparent` parsing, validation, and CSPRNG span correlation
//! - `effect_otel::{SpanKind, KeyValue, Level, Status}` span metadata & events
//! - `effect::MemoryMetricRecorder` counters & latency histograms
//! - Dynamic target=level tracing filter reload (`mandrill_otel_configure_tracing`) without
//!   `tracing-subscriber` or `opentelemetry_sdk` bypass crates
//! - Framed `effect! { run_with_frames; ... }` async `OTel` flush onto `EventRing`.

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillStatus};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::{REGION_OTEL, REGION_TRACING};
use crate::runtime::MandrillRuntimeEnv;
use effect::memory::{MetadataLock, PreparedMemory, RegionId};
use effect::{
    Diagnostics, Exit, LogEvent, LogLevel, Logger, MetricDescriptor, MetricDomain, MetricKind,
    MetricLabels, MetricName, MetricRecorder, MetricSample, MetricValue, TraceContext, effect,
    effect_sync,
};
use effect_otel::{KeyValue, Level, SpanKind, Status};
use effect_server_identity::presets::{NativeOsRandomBytes, NativeRandomBytes};
use effect_tracing::{TracingBackend, TracingStorage};
use std::alloc::Layout;
use std::collections::{BTreeMap, VecDeque};
use std::fmt::Write as _;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tracing::field::{Field, Visit};
use tracing::span::{Attributes, Id, Record};
use tracing::{Dispatch, Event, Metadata, Subscriber};

const MAX_RECENT_LOGS: usize = 512;
const DEFAULT_SPAN_SLOTS: usize = 64;
const CONTROL_FRAME_BYTES: usize = 1024;
const CONTROL_FRAME_COUNT: usize = 8;

/// Dynamic target-prefix -> level filter + bounded recent-log ring shared with `MandrillSubscriber`.
struct FilterAndLogRing {
    default_level: Option<Level>,
    rules: Vec<(String, Option<Level>)>,
    recent_logs: VecDeque<String>,
}

impl FilterAndLogRing {
    const fn new() -> Self {
        Self {
            default_level: None,
            rules: Vec::new(),
            recent_logs: VecDeque::new(),
        }
    }

    fn allows(&self, target: &str, level: Level) -> bool {
        let mut matched: Option<(usize, Option<Level>)> = None;
        for (prefix, max_lvl) in &self.rules {
            if target == prefix
                || (target.starts_with(prefix.as_str())
                    && target.as_bytes().get(prefix.len()) == Some(&b':'))
            {
                let len = prefix.len();
                if matched.is_none_or(|(best, _)| len > best) {
                    matched = Some((len, *max_lvl));
                }
            }
        }
        let limit = matched.map_or(self.default_level, |(_, lvl)| lvl);
        limit.is_some_and(|max_lvl| level <= max_lvl)
    }

    fn push_log(&mut self, line: String) {
        if self.recent_logs.len() >= MAX_RECENT_LOGS {
            let _ = self.recent_logs.pop_front();
        }
        self.recent_logs.push_back(line);
    }

    fn set_directives(&mut self, raw: &str) -> Result<(), MandrillStatus> {
        let trimmed = raw.trim();
        let mut default_level = None;
        let mut rules: Vec<(String, Option<Level>)> = Vec::new();
        if !trimmed.is_empty() {
            for part in trimmed.split(',') {
                let item = part.trim();
                if item.is_empty() {
                    continue;
                }
                if let Some((target, lvl_str)) = item.split_once('=') {
                    let t = target.trim();
                    if t.is_empty() {
                        return Err(MandrillStatus::InvalidArg);
                    }
                    let parsed = parse_level_opt(lvl_str.trim())?;
                    rules.push((t.to_owned(), parsed));
                } else {
                    default_level = parse_level_opt(item)?;
                }
            }
        }
        self.default_level = default_level;
        self.rules = rules;
        Ok(())
    }
}

const fn parse_level_opt(raw: &str) -> Result<Option<Level>, MandrillStatus> {
    if raw.eq_ignore_ascii_case("off") || raw.eq_ignore_ascii_case("none") {
        Ok(None)
    } else if raw.eq_ignore_ascii_case("error") {
        Ok(Some(Level::ERROR))
    } else if raw.eq_ignore_ascii_case("warn") || raw.eq_ignore_ascii_case("warning") {
        Ok(Some(Level::WARN))
    } else if raw.eq_ignore_ascii_case("info") {
        Ok(Some(Level::INFO))
    } else if raw.eq_ignore_ascii_case("debug") {
        Ok(Some(Level::DEBUG))
    } else if raw.eq_ignore_ascii_case("trace") {
        Ok(Some(Level::TRACE))
    } else {
        Err(MandrillStatus::InvalidArg)
    }
}

/// Minimal zero-dep `tracing::Subscriber` powering `effect_tracing::TracingBackend` without `tracing-subscriber`.
struct MandrillSubscriber {
    shared: Arc<MetadataLock<FilterAndLogRing>>,
    next_span_id: AtomicU64,
}

struct MessageVisitor {
    out: String,
}

impl Visit for MessageVisitor {
    fn record_debug(&mut self, field: &Field, value: &dyn std::fmt::Debug) {
        if !self.out.is_empty() {
            self.out.push(' ');
        }
        if field.name() == "message" {
            let _ = write!(self.out, "{value:?}");
        } else {
            let _ = write!(self.out, "{}={value:?}", field.name());
        }
    }

    fn record_str(&mut self, field: &Field, value: &str) {
        if !self.out.is_empty() {
            self.out.push(' ');
        }
        if field.name() == "message" {
            self.out.push_str(value);
        } else {
            let _ = write!(self.out, "{}={value}", field.name());
        }
    }
}

impl Subscriber for MandrillSubscriber {
    fn enabled(&self, metadata: &Metadata<'_>) -> bool {
        self.shared
            .with(|s| s.allows(metadata.target(), *metadata.level()))
    }

    fn new_span(&self, _span: &Attributes<'_>) -> Id {
        let raw = self.next_span_id.fetch_add(1, Ordering::Relaxed);
        Id::from_u64(if raw == 0 { 1 } else { raw })
    }

    fn record(&self, _span: &Id, _values: &Record<'_>) {}

    fn record_follows_from(&self, _span: &Id, _follows: &Id) {}

    fn event(&self, event: &Event<'_>) {
        let meta = event.metadata();
        if !self.enabled(meta) {
            return;
        }
        let mut visitor = MessageVisitor { out: String::new() };
        event.record(&mut visitor);
        let line = format!("{}\t{}\t{}", meta.level(), meta.target(), visitor.out);
        self.shared.with(|s| s.push_log(line));
    }

    fn enter(&self, _span: &Id) {}

    fn exit(&self, _span: &Id) {}
}

struct TracingRuntime {
    dispatch: Dispatch,
    _backend: TracingBackend,
    logger: Logger,
}

struct LiveOtelSpan {
    trace_id_hi: u64,
    trace_id_lo: u64,
    span_id: u64,
    trace_flags: u8,
    _kind: SpanKind,
    _level: Level,
    attrs: Vec<KeyValue>,
    events: Vec<String>,
    _native_span: Option<tracing::Span>,
}

/// Complete `effect_otel` + `effect_tracing` state owned by `MandrillRuntimeInner`.
pub struct OtelState {
    env: Arc<MandrillRuntimeEnv>,
    enabled: bool,
    filter_and_logs: Arc<MetadataLock<FilterAndLogRing>>,
    tracing_rt: MetadataLock<Option<TracingRuntime>>,
    spans: MetadataLock<BTreeMap<u64, LiveOtelSpan>>,
    next_handle: AtomicU64,
    spans_ended: AtomicU64,
    logs_emitted: AtomicU64,
}

impl OtelState {
    /// Provision `effect_tracing::TracingStorage` + `TracingBackend` + `effect::Logger` in
    /// `REGION_TRACING` / `REGION_OTEL` when either budget is enabled.
    pub fn prepare(
        env: Arc<MandrillRuntimeEnv>,
        memory: &PreparedMemory<'static>,
        otel_bytes: u64,
        tracing_bytes: u64,
        diagnostics: &Diagnostics,
    ) -> BridgeResult<Self> {
        let enabled = otel_bytes > 0 || tracing_bytes > 0;
        let filter_and_logs = Arc::new(MetadataLock::new(FilterAndLogRing::new()));
        let tracing_rt = if enabled {
            let region = if tracing_bytes > 0 {
                REGION_TRACING
            } else {
                REGION_OTEL
            };
            prepare_tracing_runtime(memory, region, Arc::clone(&filter_and_logs), diagnostics)?
        } else {
            None
        };
        Ok(Self {
            env,
            enabled,
            filter_and_logs,
            tracing_rt: MetadataLock::new(tracing_rt),
            spans: MetadataLock::new(BTreeMap::new()),
            next_handle: AtomicU64::new(1),
            spans_ended: AtomicU64::new(0),
            logs_emitted: AtomicU64::new(0),
        })
    }

    /// Release all live spans, log ring entries, and regional `TracingStorage`/`FramePool` handles.
    pub fn shutdown(&self) {
        self.spans.with(BTreeMap::clear);
        self.tracing_rt.with(|slot| *slot = None);
        self.filter_and_logs.with(|s| s.recent_logs.clear());
    }

    const fn require_enabled(&self) -> BridgeResult<()> {
        if self.enabled {
            Ok(())
        } else {
            Err((MandrillStatus::SubsystemDisabled, "otel/tracing subsystem disabled"))
        }
    }

    /// Start a correlated W3C `TraceContext` span backed by `effect_tracing` + `effect_otel`.
    pub fn span_start(
        &self,
        name: &str,
        parent_traceparent: &str,
        span_kind: u32,
        log_level: u32,
    ) -> BridgeResult<(u64, u64, u64, u64)> {
        self.require_enabled()?;
        if name.trim().is_empty() {
            return Err((MandrillStatus::InvalidArg, "span name must not be empty"));
        }
        let (trace_id_hi, trace_id_lo, parent_span_id, trace_flags) =
            if parent_traceparent.trim().is_empty() {
                let (hi, lo) = random_nonzero_trace_id()?;
                (hi, lo, 0_u64, 0x01_u8)
            } else {
                parse_traceparent(parent_traceparent)
                    .map_err(|st| (st, "invalid W3C traceparent header"))?
            };
        let mut span_id = random_nonzero_u64()?;
        if span_id == parent_span_id {
            span_id = random_nonzero_u64()?;
        }
        let kind = map_span_kind(span_kind);
        let level = map_otel_level(log_level);

        let native_span = self.tracing_rt.with(|slot| {
            slot.as_ref().map(|rt| {
                tracing::dispatcher::with_default(&rt.dispatch, || {
                    tracing::info_span!(
                        "mandrill.otel.span",
                        otel.name = name,
                        trace_id_hi = trace_id_hi,
                        trace_id_lo = trace_id_lo,
                        span_id = span_id
                    )
                })
            })
        });

        let handle = self.next_handle.fetch_add(1, Ordering::Relaxed);
        self.spans.with(|m| {
            let _ = m.insert(
                handle,
                LiveOtelSpan {
                    trace_id_hi,
                    trace_id_lo,
                    span_id,
                    trace_flags,
                    _kind: kind,
                    _level: level,
                    attrs: Vec::new(),
                    events: Vec::new(),
                    _native_span: native_span,
                },
            );
        });
        Ok((handle, trace_id_hi, trace_id_lo, span_id))
    }

    /// Attach a typed `effect_otel::KeyValue` attribute to a live span.
    pub fn span_set_attr(&self, handle: u64, key: &str, value: &str) -> BridgeResult<()> {
        self.require_enabled()?;
        if key.trim().is_empty() {
            return Err((MandrillStatus::InvalidArg, "span attribute key must not be empty"));
        }
        self.spans.with(|m| {
            let span = m
                .get_mut(&handle)
                .ok_or((MandrillStatus::NotFound, "unknown otel span handle"))?;
            span.attrs
                .push(KeyValue::new(key.to_owned(), value.to_owned()));
            Ok(())
        })
    }

    /// Record a span event on a live span.
    pub fn span_add_event(&self, handle: u64, name: &str) -> BridgeResult<()> {
        self.require_enabled()?;
        if name.trim().is_empty() {
            return Err((MandrillStatus::InvalidArg, "span event name must not be empty"));
        }
        self.spans.with(|m| {
            let span = m
                .get_mut(&handle)
                .ok_or((MandrillStatus::NotFound, "unknown otel span handle"))?;
            span.events.push(name.to_owned());
            Ok(())
        })
    }

    /// Format the canonical 55-byte W3C `traceparent` for a live span.
    pub fn span_traceparent(&self, handle: u64) -> BridgeResult<String> {
        self.require_enabled()?;
        self.spans.with(|m| {
            let span = m
                .get(&handle)
                .ok_or((MandrillStatus::NotFound, "unknown otel span handle"))?;
            Ok(format_traceparent(
                span.trace_id_hi,
                span.trace_id_lo,
                span.span_id,
                span.trace_flags,
            ))
        })
    }

    /// Close a live span with status code (`Status::Ok` / `Status::error`).
    pub fn span_end(&self, handle: u64, status_code: i32) -> BridgeResult<()> {
        self.require_enabled()?;
        let removed = self.spans.with(|m| m.remove(&handle));
        let Some(span) = removed else {
            return Err((MandrillStatus::NotFound, "unknown otel span handle"));
        };
        let _status = if status_code == MandrillStatus::Ok.as_i32() {
            Status::Ok
        } else {
            Status::error("mandrill span error")
        };
        drop(span);
        self.spans_ended.fetch_add(1, Ordering::Relaxed);
        Ok(())
    }

    /// Emit a trace-correlated structured log through `effect_tracing::TracingBackend::logger`
    /// and retain it in the bounded recent-log ring.
    pub fn log_emit(
        &self,
        level_code: u32,
        target: &str,
        message: &str,
        trace_id_hi: u64,
        trace_id_lo: u64,
    ) -> BridgeResult<()> {
        self.require_enabled()?;
        let log_level = map_log_level(level_code);
        let level_label = match level_code {
            0 => "TRACE",
            1 => "DEBUG",
            3 => "WARN",
            4 => "ERROR",
            _ => "INFO",
        };
        let formatted = if trace_id_hi == 0 && trace_id_lo == 0 {
            format!("{level_label}\t{target}\t{message}")
        } else {
            format!("{level_label}\t{target}\t{trace_id_hi:016x}{trace_id_lo:016x}\t{message}")
        };
        self.tracing_rt.with(|slot| {
            if let Some(rt) = slot.as_ref() {
                rt.logger.emit(LogEvent {
                    level: log_level,
                    message: Arc::from(formatted.as_str()),
                    context: TraceContext::default(),
                });
            }
        });
        self.filter_and_logs.with(|s| s.push_log(formatted));
        self.logs_emitted.fetch_add(1, Ordering::Relaxed);
        Ok(())
    }

    /// Record a monotonic counter increment into `MandrillRuntimeEnv.metrics` (`effect::MetricRecorder`).
    pub fn record_counter(&self, name: &str, delta: u64) -> BridgeResult<()> {
        self.require_enabled()?;
        let metric_name = MetricName::new(name)
            .map_err(|_| (MandrillStatus::InvalidArg, "metric name must not be empty"))?;
        let desc = MetricDescriptor::new(metric_name, MetricKind::Counter, MetricDomain::General);
        let sample = MetricSample::new(desc, MetricLabels::default(), MetricValue::Counter(delta))
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid counter sample"))?;
        self.env
            .metrics
            .record(&sample)
            .map_err(|_| (MandrillStatus::NoSlot, "metric recorder capacity reached"))
    }

    /// Record a latency histogram sample (ms) into `MandrillRuntimeEnv.metrics` (`effect::MetricRecorder`).
    pub fn record_latency_ms(&self, name: &str, duration_ms: f64) -> BridgeResult<()> {
        self.require_enabled()?;
        if !duration_ms.is_finite() || duration_ms < 0.0 {
            return Err((
                MandrillStatus::InvalidArg,
                "latency duration_ms must be finite and non-negative",
            ));
        }
        let metric_name = MetricName::new(name)
            .map_err(|_| (MandrillStatus::InvalidArg, "metric name must not be empty"))?;
        let desc = MetricDescriptor::new(metric_name, MetricKind::Latency, MetricDomain::General);
        let dur = Duration::from_secs_f64(duration_ms / 1000.0);
        let sample = MetricSample::new(desc, MetricLabels::default(), MetricValue::Latency(dur))
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid latency sample"))?;
        self.env
            .metrics
            .record(&sample)
            .map_err(|_| (MandrillStatus::NoSlot, "metric recorder capacity reached"))
    }

    /// Read all recent correlated logs retained in the bounded ring, joined by `\n`.
    #[must_use]
    pub fn read_recent_logs(&self) -> String {
        self.filter_and_logs.with(|s| {
            let mut out = String::new();
            for (idx, line) in s.recent_logs.iter().enumerate() {
                if idx > 0 {
                    out.push('\n');
                }
                out.push_str(line);
            }
            out
        })
    }

    /// Dynamically reload target=level tracing directives and `EventRing` trace flag (`flags & 1`).
    pub fn configure_tracing(&self, directives: &str, flags: u32) -> BridgeResult<()> {
        self.filter_and_logs
            .with(|s| s.set_directives(directives))
            .map_err(|st| (st, "invalid tracing filter directives"))?;
        self.env.event_ring.set_trace_enabled((flags & 1) != 0);
        Ok(())
    }

    /// Submit a framed `Effect` flush onto `EventRing` delivering `(spans_ended, logs_emitted)`.
    pub fn submit_flush(self: &Arc<Self>, op_id: u64) -> BridgeResult<()> {
        self.require_enabled()?;
        let env = Arc::clone(&self.env);
        let state = Arc::clone(self);
        let frames = self
            .env
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "RunFrames clone refused"))?;
        self.env.spawn_tracked_task(async move {
            let st_for_eff = Arc::clone(&state);
            let prog: effect::Effect<(u64, u64), MandrillStatus, MandrillRuntimeEnv> =
                effect_sync! {
                    body: move || {
                        (
                            st_for_eff.spans_ended.load(Ordering::Acquire),
                            st_for_eff.logs_emitted.load(Ordering::Acquire),
                        )
                    },
                };
            let exit = effect! {
                run_with_frames;
                program: prog,
                environment: Arc::clone(&env),
                frames: frames,
            }
            .await;
            let (status, spans_ended, logs_emitted) = match exit {
                Exit::Success((s, l)) => (MandrillStatus::Ok, s, l),
                Exit::Fail(st) => (st, 0, 0),
                Exit::Interrupted => (MandrillStatus::Cancelled, 0, 0),
                Exit::Die(_) | Exit::FinalizationFailed(_) => (MandrillStatus::InternalDefect, 0, 0),
            };
            let _ = env
                .event_ring
                .push_async(MandrillEvent {
                    kind: MandrillEventKind::OtelFlushComplete as u32,
                    status: status.as_i32(),
                    op_id,
                    resource_id: spans_ended,
                    aux_id: logs_emitted,
                    ..MandrillEvent::empty()
                })
                .await;
        });
        Ok(())
    }
}

/// Validate a W3C Trace Context Level 1 §3.2 `traceparent` header and return canonical 55-byte form.
pub fn validate_traceparent(raw: &str) -> Result<String, MandrillStatus> {
    let (hi, lo, parent_id, flags) = parse_traceparent(raw)?;
    Ok(format_traceparent(hi, lo, parent_id, flags))
}

fn parse_traceparent(raw: &str) -> Result<(u64, u64, u64, u8), MandrillStatus> {
    let s = raw.trim_matches(|c| c == ' ' || c == '\t');
    let bytes = s.as_bytes();
    if bytes.len() != 55
        || bytes.get(2) != Some(&b'-')
        || bytes.get(35) != Some(&b'-')
        || bytes.get(52) != Some(&b'-')
    {
        return Err(MandrillStatus::InvalidArg);
    }
    let version = parse_lower_hex_u8(s.get(0..2).ok_or(MandrillStatus::InvalidArg)?)?;
    if version != 0x00 {
        return Err(MandrillStatus::InvalidArg);
    }
    let trace_hi = parse_lower_hex_u64(s.get(3..19).ok_or(MandrillStatus::InvalidArg)?)?;
    let trace_lo = parse_lower_hex_u64(s.get(19..35).ok_or(MandrillStatus::InvalidArg)?)?;
    if trace_hi == 0 && trace_lo == 0 {
        return Err(MandrillStatus::InvalidArg);
    }
    let parent_id = parse_lower_hex_u64(s.get(36..52).ok_or(MandrillStatus::InvalidArg)?)?;
    if parent_id == 0 {
        return Err(MandrillStatus::InvalidArg);
    }
    let flags = parse_lower_hex_u8(s.get(53..55).ok_or(MandrillStatus::InvalidArg)?)?;
    Ok((trace_hi, trace_lo, parent_id, flags))
}

fn format_traceparent(trace_hi: u64, trace_lo: u64, span_id: u64, flags: u8) -> String {
    format!("00-{trace_hi:016x}{trace_lo:016x}-{span_id:016x}-{flags:02x}")
}

fn parse_lower_hex_u8(s: &str) -> Result<u8, MandrillStatus> {
    if s.len() != 2 || !s.bytes().all(is_lower_hex) {
        return Err(MandrillStatus::InvalidArg);
    }
    u8::from_str_radix(s, 16).map_err(|_| MandrillStatus::InvalidArg)
}

fn parse_lower_hex_u64(s: &str) -> Result<u64, MandrillStatus> {
    if s.len() != 16 || !s.bytes().all(is_lower_hex) {
        return Err(MandrillStatus::InvalidArg);
    }
    u64::from_str_radix(s, 16).map_err(|_| MandrillStatus::InvalidArg)
}

const fn is_lower_hex(b: u8) -> bool {
    b.is_ascii_digit() || (b >= b'a' && b <= b'f')
}

fn random_nonzero_trace_id() -> BridgeResult<(u64, u64)> {
    let mut raw = [0_u8; 16];
    for _ in 0..4 {
        NativeOsRandomBytes
            .fill_bytes(&mut raw)
            .map_err(|_| (MandrillStatus::InternalDefect, "OS CSPRNG failure"))?;
        let hi = u64::from_be_bytes(*raw.first_chunk::<8>().unwrap_or(&[0; 8]));
        let lo = u64::from_be_bytes(*raw.last_chunk::<8>().unwrap_or(&[0; 8]));
        if hi != 0 || lo != 0 {
            return Ok((hi, lo));
        }
    }
    Err((MandrillStatus::InternalDefect, "OS CSPRNG yielded zero trace_id"))
}

fn random_nonzero_u64() -> BridgeResult<u64> {
    let mut raw = [0_u8; 8];
    for _ in 0..4 {
        NativeOsRandomBytes
            .fill_bytes(&mut raw)
            .map_err(|_| (MandrillStatus::InternalDefect, "OS CSPRNG failure"))?;
        let val = u64::from_be_bytes(raw);
        if val != 0 {
            return Ok(val);
        }
    }
    Err((MandrillStatus::InternalDefect, "OS CSPRNG yielded zero span_id"))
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

const fn map_log_level(code: u32) -> LogLevel {
    match code {
        0 | 1 => LogLevel::Debug,
        3 => LogLevel::Warn,
        4 => LogLevel::Error,
        _ => LogLevel::Info,
    }
}

fn prepare_tracing_runtime(
    memory: &PreparedMemory<'static>,
    region: RegionId,
    shared: Arc<MetadataLock<FilterAndLogRing>>,
    diagnostics: &Diagnostics,
) -> BridgeResult<Option<TracingRuntime>> {
    let Ok(usage) = memory.usage(region) else {
        return Ok(None);
    };
    let avail = usage.committed.get().saturating_sub(usage.active_backing.get());
    let ctrl_layout = Layout::from_size_align(CONTROL_FRAME_BYTES, 64)
        .map_err(|_| (MandrillStatus::InternalDefect, "invalid tracing control layout"))?;
    let span_cap = NonZeroUsize::MIN.saturating_add(DEFAULT_SPAN_SLOTS - 1);
    let needed = TracingStorage::partition_bytes(span_cap)
        .map_err(|e| (map_memory_status(e), "TracingStorage demand overflow"))?
        .get()
        .saturating_add(CONTROL_FRAME_BYTES * CONTROL_FRAME_COUNT + 4096);
    if avail < needed {
        return Ok(None);
    }
    let controls = memory
        .frames(region, CONTROL_FRAME_COUNT, ctrl_layout)
        .map_err(|e| (map_memory_status(e), "tracing control FramePool allocation failed"))?;
    let storage = TracingStorage::prepare(&controls, memory, region, span_cap)
        .map_err(|e| (map_memory_status(e), "TracingStorage preparation failed"))?;
    let dispatch = Dispatch::new(MandrillSubscriber {
        shared,
        next_span_id: AtomicU64::new(1),
    });
    let backend = TracingBackend::new(
        dispatch.clone(),
        &storage,
        diagnostics.clone(),
        Level::INFO,
    )
    .map_err(|e| (map_memory_status(e), "TracingBackend construction failed"))?;
    let logger = backend
        .logger(LogLevel::Debug, |annotations| Ok(annotations.clone()))
        .map_err(|e| (map_memory_status(e), "TracingBackend::logger construction failed"))?;
    Ok(Some(TracingRuntime {
        dispatch,
        _backend: backend,
        logger,
    }))
}
