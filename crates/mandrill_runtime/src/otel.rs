//! OpenTelemetry & `tracing` telemetry subsystem funded by `REGION_OTEL` / `REGION_TRACING`.
//!
//! Provides:
//! - W3C Trace Context Level 1 `traceparent` parsing & formatting
//!   (`00-<32-hex-trace-id>-<16-hex-span-id>-<2-hex-flags>`) with OS CSPRNG non-zero IDs when
//!   absent or invalid.
//! - Active span registry (`span_start`, `span_set_attr`, `span_add_event`, `span_end`) emitting
//!   structured `tracing` spans/events, attaching `opentelemetry::KeyValue` attributes, and
//!   recording latency histograms and span/status counters.
//! - Bounded diagnostic log emission (`log_emit`) correlated by `(trace_id_hi, trace_id_lo)`.
//! - Effect-first async flush (`flush_async`) pushing `MandrillEventKind::OtelFlushComplete`
//!   onto the regional `EventRing` (zero Tokio -> SBCL callbacks).
//! - Deterministic `clear_all()` closing every active span cleanly on shutdown.

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillOtelSpanSpec, MandrillStatus};
use crate::event_ring::EventRing;
use crate::runtime::MandrillRuntimeEnv;
use effect::memory::MemoryError;
use effect::{Effect, Exit, effect, effect_future};
use effect_otel::{KeyValue, SpanKind, Status};
use effect_tokio::RuntimeOwner;
use identity_rs::identity::password::{OsRandomBytes, RandomBytes};
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Instant;
use tracing::Level;

/// W3C Trace Context Level 1 version byte (`00`).
const W3C_TRACEPARENT_VERSION: &str = "00";
/// W3C Trace Context Level 1 sampled flag (`0x01`).
const W3C_TRACE_FLAG_SAMPLED: u8 = 0x01;
/// Maximum CSPRNG draws to reject the forbidden all-zero W3C trace/span ID (P(zero) = 2^-64 per draw).
const MAX_CSPRNG_NONZERO_ATTEMPTS: usize = 4;
/// OpenTelemetry HTTP Semantic Conventions recommended duration bucket upper bounds (milliseconds).
pub const OTEL_DURATION_BUCKETS_MS: [f64; 14] = [
    5.0, 10.0, 25.0, 50.0, 75.0, 100.0, 250.0, 500.0, 750.0, 1_000.0, 2_500.0, 5_000.0, 7_500.0,
    10_000.0,
];

/// Parsed W3C `traceparent` components (`00-<trace_id>-<span_id>-<flags>`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ParsedTraceparent {
    /// Upper 64 bits of the 128-bit W3C trace ID.
    pub(crate) trace_id_hi: u64,
    /// Lower 64 bits of the 128-bit W3C trace ID.
    pub(crate) trace_id_lo: u64,
    /// 64-bit W3C parent/current span ID.
    pub(crate) span_id: u64,
    /// 8-bit W3C trace flags (`0x01` = sampled).
    pub(crate) trace_flags: u8,
}

impl ParsedTraceparent {
    /// Format as canonical W3C `traceparent` header string.
    #[must_use]
    pub(crate) fn format(self) -> String {
        format!(
            "{W3C_TRACEPARENT_VERSION}-{:016x}{:016x}-{:016x}-{:02x}",
            self.trace_id_hi, self.trace_id_lo, self.span_id, self.trace_flags
        )
    }
}

/// Strictly parse a W3C Trace Context Level 1 `traceparent` header.
///
/// Rejects malformed segments, invalid version (`!= "00"`), uppercase hex, all-zero `trace-id`,
/// or all-zero `parent-id`.
///
/// # Errors
/// Returns [`MandrillStatus::InvalidArg`] on any W3C specification violation.
pub fn parse_traceparent(raw: &str) -> Result<ParsedTraceparent, MandrillStatus> {
    let trimmed = raw.trim();
    let mut parts = trimmed.split('-');
    let version = parts.next().ok_or(MandrillStatus::InvalidArg)?;
    let trace_hex = parts.next().ok_or(MandrillStatus::InvalidArg)?;
    let span_hex = parts.next().ok_or(MandrillStatus::InvalidArg)?;
    let flags_hex = parts.next().ok_or(MandrillStatus::InvalidArg)?;
    if version != W3C_TRACEPARENT_VERSION || parts.next().is_some() {
        return Err(MandrillStatus::InvalidArg);
    }
    if trace_hex.len() != 32 || span_hex.len() != 16 || flags_hex.len() != 2 {
        return Err(MandrillStatus::InvalidArg);
    }
    let hi_hex = trace_hex.get(0..16).ok_or(MandrillStatus::InvalidArg)?;
    let lo_hex = trace_hex.get(16..32).ok_or(MandrillStatus::InvalidArg)?;
    let trace_id_hi = parse_lower_hex_u64(hi_hex)?;
    let trace_id_lo = parse_lower_hex_u64(lo_hex)?;
    let span_id = parse_lower_hex_u64(span_hex)?;
    let trace_flags = parse_lower_hex_u8(flags_hex)?;

    if (trace_id_hi | trace_id_lo) == 0 || span_id == 0 {
        return Err(MandrillStatus::InvalidArg);
    }

    Ok(ParsedTraceparent {
        trace_id_hi,
        trace_id_lo,
        span_id,
        trace_flags,
    })
}

/// Parse `raw` when present and valid, or mint fresh CSPRNG non-zero W3C trace/span IDs.
///
/// # Errors
/// Returns [`MandrillStatus::InternalDefect`] only if OS CSPRNG fails.
pub fn parse_or_new_traceparent(
    raw: Option<&str>,
) -> Result<ParsedTraceparent, MandrillStatus> {
    if let Some(candidate) = raw
        && !candidate.trim().is_empty()
        && let Ok(parsed) = parse_traceparent(candidate)
    {
        return Ok(parsed);
    }
    let (trace_id_hi, trace_id_lo) = generate_nonzero_trace_id()?;
    let span_id = generate_nonzero_span_id()?;
    Ok(ParsedTraceparent {
        trace_id_hi,
        trace_id_lo,
        span_id,
        trace_flags: W3C_TRACE_FLAG_SAMPLED,
    })
}

/// Metadata returned when starting an active span via [`OtelSubsystemState::span_start`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StartedSpanInfo {
    /// Local monotonic span handle used for `span_set_attr`, `span_add_event`, and `span_end`.
    pub(crate) handle: u64,
    /// Upper 64 bits of the span's W3C trace ID.
    pub(crate) trace_id_hi: u64,
    /// Lower 64 bits of the span's W3C trace ID.
    pub(crate) trace_id_lo: u64,
    /// 64-bit W3C span ID.
    pub(crate) span_id: u64,
}

/// Timestamped span event record stored on an active span.
#[derive(Clone, Debug)]
struct SpanEventRecord {
    /// Event name.
    name: String,
    /// Elapsed milliseconds since span start.
    offset_ms: f64,
}

/// Active telemetry span entry tracked in `OtelSubsystemState`.
struct ActiveSpan {
    /// Human-readable span name.
    name: String,
    /// W3C trace context components (`trace_id`, `span_id`, `flags`).
    traceparent: ParsedTraceparent,
    /// Optional parent span ID extracted from inbound `traceparent`.
    parent_span_id: Option<u64>,
    /// OpenTelemetry `SpanKind`.
    span_kind: SpanKind,
    /// `tracing::Level` for structured emission.
    level: Level,
    /// Monotonic start instant for exact duration recording.
    started_at: Instant,
    /// Attached OpenTelemetry `KeyValue` attributes.
    attributes: Vec<KeyValue>,
    /// Recorded span events.
    events: Vec<SpanEventRecord>,
    /// Underlying `tracing::Span` closed cleanly on `span_end` or `clear_all`.
    tracing_span: tracing::Span,
}

/// Exact explicit-bucket latency histogram snapshot.
#[derive(Clone, Debug, PartialEq)]
pub struct LatencyHistogramSnapshot {
    /// Total observed samples.
    pub(crate) count: u64,
    /// Sum of observed durations in milliseconds.
    pub(crate) sum_ms: f64,
    /// Minimum observed duration in milliseconds.
    pub(crate) min_ms: f64,
    /// Maximum observed duration in milliseconds.
    pub(crate) max_ms: f64,
    /// Cumulative bucket counts aligned with [`OTEL_DURATION_BUCKETS_MS`].
    pub(crate) bucket_counts: [u64; 14],
    /// Overflow bucket count (`> 10_000.0 ms`).
    pub(crate) inf_count: u64,
}

impl LatencyHistogramSnapshot {
    /// Record one finite non-negative sample in milliseconds.
    fn observe(&mut self, duration_ms: f64) {
        if self.count == 0 {
            self.min_ms = duration_ms;
            self.max_ms = duration_ms;
        } else {
            if duration_ms < self.min_ms {
                self.min_ms = duration_ms;
            }
            if duration_ms > self.max_ms {
                self.max_ms = duration_ms;
            }
        }
        self.count = self.count.saturating_add(1);
        self.sum_ms += duration_ms;

        let mut placed = false;
        for (bound, slot) in OTEL_DURATION_BUCKETS_MS
            .iter()
            .zip(self.bucket_counts.iter_mut())
        {
            if duration_ms <= *bound {
                *slot = slot.saturating_add(1);
                placed = true;
                break;
            }
        }
        if !placed {
            self.inf_count = self.inf_count.saturating_add(1);
        }
    }
}

impl Default for LatencyHistogramSnapshot {
    fn default() -> Self {
        Self {
            count: 0,
            sum_ms: 0.0,
            min_ms: 0.0,
            max_ms: 0.0,
            bucket_counts: [0_u64; 14],
            inf_count: 0,
        }
    }
}

/// One structured diagnostic log record stored in the bounded log ring.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OtelLogRecord {
    /// Severity discriminant (`0` = Trace .. `4` = Error).
    pub(crate) level: u32,
    /// Diagnostic target/module label.
    pub(crate) target: String,
    /// Diagnostic message text.
    pub(crate) message: String,
    /// Correlated W3C trace ID upper 64 bits (`0` if uncorrelated).
    pub(crate) trace_id_hi: u64,
    /// Correlated W3C trace ID lower 64 bits (`0` if uncorrelated).
    pub(crate) trace_id_lo: u64,
}

/// Snapshot of counters, histograms, and span/log lifecycle metrics.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct OtelMetricsSnapshot {
    /// Total spans started.
    pub(crate) spans_started: u64,
    /// Total spans ended normally or with error.
    pub(crate) spans_ended: u64,
    /// Currently open active spans.
    pub(crate) spans_active: u64,
    /// Spans ended with `Status::Error`.
    pub(crate) spans_errored: u64,
    /// Total diagnostic logs emitted.
    pub(crate) logs_emitted: u64,
    /// Logs evicted from bounded ring buffer due to caller capacity limit.
    pub(crate) logs_dropped: u64,
    /// Named monotonic counters.
    pub(crate) counters: BTreeMap<String, u64>,
    /// Named latency histograms (including per-span duration histograms).
    pub(crate) histograms: BTreeMap<String, LatencyHistogramSnapshot>,
}

/// OpenTelemetry & tracing subsystem state funded by `REGION_OTEL` / `REGION_TRACING`.
pub struct OtelSubsystemState {
    /// Whether telemetry was enabled by caller budget (`otel_bytes > 0 || tracing_bytes > 0`).
    enabled: bool,
    /// Set on `clear_all()` to prevent post-shutdown span creation.
    closed: AtomicBool,
    /// Explicit caller-supplied bounded log ring capacity (`0` = emit via `tracing` only, no ring).
    log_ring_capacity: usize,
    /// Monotonic non-zero span handle generator.
    next_handle: AtomicU64,
    /// Total spans started.
    spans_started: AtomicU64,
    /// Total spans ended.
    spans_ended: AtomicU64,
    /// Total spans ended with error status.
    spans_errored: AtomicU64,
    /// Total diagnostic logs emitted.
    logs_emitted: AtomicU64,
    /// Total logs dropped/evicted from bounded diagnostic ring.
    logs_dropped: AtomicU64,
    /// Active open spans keyed by `handle`.
    spans: Mutex<HashMap<u64, ActiveSpan>>,
    /// Monotonic counters keyed by metric name.
    counters: Mutex<BTreeMap<String, u64>>,
    /// Latency histograms keyed by metric name.
    histograms: Mutex<BTreeMap<String, LatencyHistogramSnapshot>>,
    /// Bounded ring buffer of recent diagnostic log records.
    logs: Mutex<VecDeque<OtelLogRecord>>,
}

impl OtelSubsystemState {
    /// Construct a new telemetry subsystem state with explicit caller `log_ring_capacity`.
    #[must_use]
    pub(crate) fn new(enabled: bool, log_ring_capacity: usize) -> Self {
        Self {
            enabled,
            closed: AtomicBool::new(false),
            log_ring_capacity,
            next_handle: AtomicU64::new(1),
            spans_started: AtomicU64::new(0),
            spans_ended: AtomicU64::new(0),
            spans_errored: AtomicU64::new(0),
            logs_emitted: AtomicU64::new(0),
            logs_dropped: AtomicU64::new(0),
            spans: Mutex::new(HashMap::new()),
            counters: Mutex::new(BTreeMap::new()),
            histograms: Mutex::new(BTreeMap::new()),
            logs: Mutex::new(VecDeque::with_capacity(log_ring_capacity)),
        }
    }

    /// Validate enabled and open invariants.
    fn check_active(&self) -> Result<(), MandrillStatus> {
        if !self.enabled {
            return Err(MandrillStatus::SubsystemDisabled);
        }
        if self.closed.load(Ordering::Acquire) {
            return Err(MandrillStatus::Closed);
        }
        Ok(())
    }

    /// Start an active span from a C-ABI [`MandrillOtelSpanSpec`].
    ///
    /// # Safety
    /// Embedded `name` and `traceparent` `BorrowedSlice<u8>` fields must remain readable during this call.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on blank name, invalid UTF-8, or unknown span kind/level.
    pub(crate) unsafe fn span_start(
        &self,
        spec: &MandrillOtelSpanSpec,
    ) -> Result<StartedSpanInfo, MandrillStatus> {
        // SAFETY: caller guarantees embedded slices remain readable for this call.
        let name_bytes = unsafe { spec.name.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
        // SAFETY: caller guarantees embedded slices remain readable for this call.
        let tp_bytes =
            unsafe { spec.traceparent.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;

        let name = core::str::from_utf8(name_bytes).map_err(|_| MandrillStatus::InvalidArg)?;
        let traceparent = if tp_bytes.is_empty() {
            None
        } else {
            Some(core::str::from_utf8(tp_bytes).map_err(|_| MandrillStatus::InvalidArg)?)
        };
        self.span_start_owned(name, traceparent, spec.span_kind, spec.log_level)
    }

    /// Start an active span from validated owned/borrowed inputs, emitting a structured `tracing`
    /// span and returning its [`StartedSpanInfo`].
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on blank name or unknown `span_kind`/`log_level`.
    pub(crate) fn span_start_owned(
        &self,
        name: &str,
        parent_traceparent: Option<&str>,
        span_kind_raw: u32,
        log_level_raw: u32,
    ) -> Result<StartedSpanInfo, MandrillStatus> {
        self.check_active()?;
        let trimmed_name = name.trim();
        if trimmed_name.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let span_kind = decode_span_kind(span_kind_raw)?;
        let level = decode_tracing_level(log_level_raw)?;

        let (trace_id_hi, trace_id_lo, parent_span_id, trace_flags) = match parent_traceparent {
            Some(raw) if !raw.trim().is_empty() => {
                if let Ok(parent) = parse_traceparent(raw) {
                    (
                        parent.trace_id_hi,
                        parent.trace_id_lo,
                        Some(parent.span_id),
                        parent.trace_flags,
                    )
                } else {
                    let fresh = parse_or_new_traceparent(None)?;
                    (fresh.trace_id_hi, fresh.trace_id_lo, None, fresh.trace_flags)
                }
            }
            Some(_) | None => {
                let fresh = parse_or_new_traceparent(None)?;
                (fresh.trace_id_hi, fresh.trace_id_lo, None, fresh.trace_flags)
            }
        };

        let span_id = generate_nonzero_span_id()?;
        let traceparent = ParsedTraceparent {
            trace_id_hi,
            trace_id_lo,
            span_id,
            trace_flags,
        };
        let trace_id_hex = format!("{trace_id_hi:016x}{trace_id_lo:016x}");
        let span_id_hex = format!("{span_id:016x}");

        let tracing_span = create_tracing_span(
            level,
            trimmed_name,
            &trace_id_hex,
            &span_id_hex,
            span_kind_label(&span_kind),
        );
        emit_tracing_event(
            level,
            "mandrill.otel.span",
            &format!("span.start name={trimmed_name} kind={}", span_kind_label(&span_kind)),
            trace_id_hi,
            trace_id_lo,
        );

        let handle = self.next_handle.fetch_add(1, Ordering::Relaxed);
        let active = ActiveSpan {
            name: trimmed_name.to_owned(),
            traceparent,
            parent_span_id,
            span_kind,
            level,
            started_at: Instant::now(),
            attributes: Vec::new(),
            events: Vec::new(),
            tracing_span,
        };

        {
            let mut guard = self.spans.lock().unwrap_or_else(PoisonError::into_inner);
            if self.closed.load(Ordering::Acquire) {
                return Err(MandrillStatus::Closed);
            }
            guard.insert(handle, active);
        }
        self.spans_started.fetch_add(1, Ordering::Relaxed);

        Ok(StartedSpanInfo {
            handle,
            trace_id_hi,
            trace_id_lo,
            span_id,
        })
    }

    /// Attach a string key/value attribute (`opentelemetry::KeyValue`) to an active span.
    pub(crate) fn span_set_attr(&self, handle: u64, key: &str, value: &str) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let clean_key = key.trim();
        if clean_key.is_empty() {
            return MandrillStatus::InvalidArg;
        }
        self.span_set_attr_kv(handle, KeyValue::new(clean_key.to_owned(), value.to_owned()))
    }

    /// Attach a typed `opentelemetry::KeyValue` attribute to an active span.
    pub(crate) fn span_set_attr_kv(&self, handle: u64, kv: KeyValue) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        if kv.key.as_str().trim().is_empty() {
            return MandrillStatus::InvalidArg;
        }
        let updated = self
            .spans
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get_mut(&handle)
            .is_some_and(|span| {
                span.attributes.push(kv);
                true
            });
        if updated {
            MandrillStatus::Ok
        } else {
            MandrillStatus::NotFound
        }
    }

    /// Record a named timestamped event on an active span and emit via `tracing`.
    pub(crate) fn span_add_event(&self, handle: u64, event_name: &str) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let clean_name = event_name.trim();
        if clean_name.is_empty() {
            return MandrillStatus::InvalidArg;
        }
        let Some((level, trace_hi, trace_lo, span_name)) = ({
            let mut guard = self.spans.lock().unwrap_or_else(PoisonError::into_inner);
            let out = guard.get_mut(&handle).map(|span| {
                let offset_ms = span.started_at.elapsed().as_secs_f64() * 1_000.0;
                span.events.push(SpanEventRecord {
                    name: clean_name.to_owned(),
                    offset_ms,
                });
                (
                    span.level,
                    span.traceparent.trace_id_hi,
                    span.traceparent.trace_id_lo,
                    span.name.clone(),
                )
            });
            drop(guard);
            out
        }) else {
            return MandrillStatus::NotFound;
        };
        emit_tracing_event(
            level,
            "mandrill.otel.event",
            &format!("span.event span={span_name} event={clean_name}"),
            trace_hi,
            trace_lo,
        );
        MandrillStatus::Ok
    }

    /// End an active span (`status_code`: `0` = Unset, `1` = Ok, `2` = Error), recording its
    /// latency histogram, status counters, and structured `tracing` completion event.
    pub(crate) fn span_end(&self, handle: u64, status_code: u32) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let otel_status = match status_code {
            0 => Status::Unset,
            1 => Status::Ok,
            2 => Status::error("span error"),
            _ => return MandrillStatus::InvalidArg,
        };

        let span = self
            .spans
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&handle);
        let Some(span) = span else {
            return MandrillStatus::NotFound;
        };

        self.finalize_span(span, &otel_status);
        MandrillStatus::Ok
    }

    /// Format the W3C `traceparent` header (`00-<trace>-<span>-<flags>`) of an active span.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] if `handle` is not active.
    pub(crate) fn span_traceparent(&self, handle: u64) -> Result<String, MandrillStatus> {
        self.check_active()?;
        self.spans
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&handle)
            .map(|span| span.traceparent.format())
            .ok_or(MandrillStatus::NotFound)
    }

    /// Increment a named monotonic counter by `delta`.
    pub(crate) fn record_counter(&self, name: &str, delta: u64) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let clean = name.trim();
        if clean.is_empty() {
            return MandrillStatus::InvalidArg;
        }
        {
            let mut guard = self.counters.lock().unwrap_or_else(PoisonError::into_inner);
            let entry = guard.entry(clean.to_owned()).or_insert(0);
            *entry = entry.saturating_add(delta);
            drop(guard);
        }
        MandrillStatus::Ok
    }

    /// Observe a latency sample in milliseconds on a named explicit-bucket histogram.
    pub(crate) fn record_latency_ms(&self, name: &str, duration_ms: f64) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let clean = name.trim();
        if clean.is_empty() || !duration_ms.is_finite() || duration_ms < 0.0 {
            return MandrillStatus::InvalidArg;
        }
        self.histograms
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .entry(clean.to_owned())
            .or_default()
            .observe(duration_ms);
        MandrillStatus::Ok
    }

    /// Emit a bounded correlated diagnostic log record via `tracing` and the bounded log ring.
    pub(crate) fn log_emit(
        &self,
        level_raw: u32,
        target: &str,
        message: &str,
        trace_id_hi: u64,
        trace_id_lo: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let Ok(level) = decode_tracing_level(level_raw) else {
            return MandrillStatus::InvalidArg;
        };
        let clean_target = target.trim();
        if clean_target.is_empty() {
            return MandrillStatus::InvalidArg;
        }

        emit_tracing_event(level, clean_target, message, trace_id_hi, trace_id_lo);
        self.logs_emitted.fetch_add(1, Ordering::Relaxed);

        if self.log_ring_capacity > 0 {
            let mut guard = self.logs.lock().unwrap_or_else(PoisonError::into_inner);
            if guard.len() >= self.log_ring_capacity {
                let _ = guard.pop_front();
                self.logs_dropped.fetch_add(1, Ordering::Relaxed);
            }
            guard.push_back(OtelLogRecord {
                level: level_raw,
                target: clean_target.to_owned(),
                message: message.to_owned(),
                trace_id_hi,
                trace_id_lo,
            });
        }
        MandrillStatus::Ok
    }

    /// Snapshot recent bounded diagnostic logs retained in the ring buffer.
    #[must_use]
    pub(crate) fn recent_logs(&self) -> Vec<OtelLogRecord> {
        self.logs
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .iter()
            .cloned()
            .collect()
    }

    /// Capture a live metrics snapshot across span lifecycle counters, named counters, and histograms.
    #[must_use]
    pub(crate) fn metrics_snapshot(&self) -> OtelMetricsSnapshot {
        let spans_active = {
            let guard = self.spans.lock().unwrap_or_else(PoisonError::into_inner);
            u64::try_from(guard.len()).unwrap_or(u64::MAX)
        };
        let counters = {
            let guard = self.counters.lock().unwrap_or_else(PoisonError::into_inner);
            guard.clone()
        };
        let histograms = {
            let guard = self
                .histograms
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            guard.clone()
        };
        OtelMetricsSnapshot {
            spans_started: self.spans_started.load(Ordering::Relaxed),
            spans_ended: self.spans_ended.load(Ordering::Relaxed),
            spans_active,
            spans_errored: self.spans_errored.load(Ordering::Relaxed),
            logs_emitted: self.logs_emitted.load(Ordering::Relaxed),
            logs_dropped: self.logs_dropped.load(Ordering::Relaxed),
            counters,
            histograms,
        }
    }

    /// Execute an async telemetry flush as an `Effect` on `rt_owner`, pushing
    /// `MandrillEventKind::OtelFlushComplete` (`resource_id = spans_ended`, `aux_id = logs_emitted`)
    /// onto `EventRing`.
    pub(crate) fn flush_async(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let queue = match env.event_ring.try_clone_queue() {
            Ok(q) => q,
            Err(err) => return map_ring_clone_error(err),
        };
        let state = Arc::clone(self);
        let program: Effect<(), core::convert::Infallible, MandrillRuntimeEnv> = effect_future! {
            once;
            body: move |_cancel| {
                async move {
                    let snap = state.metrics_snapshot();
                    tracing::info!(
                        target: "mandrill.otel.flush",
                        spans_started = snap.spans_started,
                        spans_ended = snap.spans_ended,
                        spans_active = snap.spans_active,
                        spans_errored = snap.spans_errored,
                        logs_emitted = snap.logs_emitted,
                        "otel telemetry flush completed"
                    );
                    let event = MandrillEvent {
                        kind: MandrillEventKind::OtelFlushComplete as u32,
                        status: MandrillStatus::Ok.as_i32(),
                        op_id,
                        resource_id: snap.spans_ended,
                        aux_id: snap.logs_emitted,
                        flags: 0,
                        payload_len: 0,
                        payload_ptr: core::ptr::null(),
                        trace_id_hi: 0,
                        trace_id_lo: 0,
                    };
                    let _ = EventRing::push_async(queue, event).await;
                }
            },
        };
        let env_clone = Arc::clone(env);
        env.spawn_tracked(rt_owner, async move {
            let outcome = effect! { run; program: program, environment: env_clone, }.await;
            let _ = matches!(outcome, Exit::Success(()));
        })
    }

    /// Deterministically close every remaining active span and clear all telemetry buffers on shutdown.
    pub(crate) fn clear_all(&self) {
        self.closed.store(true, Ordering::Release);
        let lingering: Vec<ActiveSpan> = self
            .spans
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .drain()
            .map(|(_, span)| span)
            .collect();
        let shutdown_status = Status::error("closed during runtime shutdown");
        for span in lingering {
            self.finalize_span(span, &shutdown_status);
        }
        self.logs
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        self.counters
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        self.histograms
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
    }

    /// Emit end event, record duration histogram + counters, and drop `tracing::Span`.
    fn finalize_span(&self, span: ActiveSpan, otel_status: &Status) {
        let duration_ms = span.started_at.elapsed().as_secs_f64() * 1_000.0;
        let is_error = matches!(otel_status, Status::Error { .. });
        let status_label = match otel_status {
            Status::Unset => "unset",
            Status::Ok => "ok",
            Status::Error { .. } => "error",
        };
        let attr_count = span.attributes.len();
        let event_count = span.events.len();
        let parent_id = span.parent_span_id.unwrap_or(0);
        let (last_event_name, last_event_offset_ms) = span
            .events
            .last()
            .map_or(("", 0.0), |ev| (ev.name.as_str(), ev.offset_ms));
        let hist_key = format!("span.duration_ms.{}", span.name);

        self.histograms
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .entry(hist_key)
            .or_default()
            .observe(duration_ms);
        self.spans_ended.fetch_add(1, Ordering::Relaxed);
        if is_error {
            self.spans_errored.fetch_add(1, Ordering::Relaxed);
        }

        emit_tracing_event(
            span.level,
            "mandrill.otel.span",
            &format!(
                "span.end name={} kind={} status={status_label} duration_ms={duration_ms:.3} \
                 parent_span_id={parent_id:016x} attrs={attr_count} events={event_count} \
                 last_event={last_event_name} last_event_ms={last_event_offset_ms:.3}",
                span.name,
                span_kind_label(&span.span_kind),
            ),
            span.traceparent.trace_id_hi,
            span.traceparent.trace_id_lo,
        );
        drop(span.tracing_span);
    }
}

/// Exhaustively map a `MemoryError` from `EventRing::try_clone_queue` into [`MandrillStatus`].
#[must_use]
const fn map_ring_clone_error(err: MemoryError) -> MandrillStatus {
    match err {
        MemoryError::Closed => MandrillStatus::Closed,
        MemoryError::NoSlot
        | MemoryError::OwnerLimit
        | MemoryError::BudgetExceeded { .. }
        | MemoryError::Exhausted { .. } => MandrillStatus::NoSlot,
        MemoryError::ArithmeticOverflow
        | MemoryError::CollectionReservationFailed
        | MemoryError::Busy
        | MemoryError::InvalidUtf8Boundary
        | MemoryError::InvalidRange
        | MemoryError::MissingRuntimeStorage
        | MemoryError::UnsupportedRunContract
        | MemoryError::ConstructionAlreadyBound
        | MemoryError::ConstructionUnbound
        | MemoryError::ConstructionDuplicateKey(_)
        | MemoryError::ConstructionMissingKey(_)
        | MemoryError::ConstructionTypeMismatch(_)
        | MemoryError::ConstructionAlreadyClaimed(_)
        | MemoryError::ControlPoolAlias
        | MemoryError::ValueTooLarge { .. }
        | MemoryError::CapacityExceeded { .. }
        | MemoryError::InvalidLayout
        | MemoryError::DuplicateRegion(_)
        | MemoryError::UnknownRegion(_)
        | MemoryError::BackingAllocationFailed
        | MemoryError::BackingExceedsBudget { .. }
        | MemoryError::UnsupportedAlignment { .. }
        | MemoryError::Sealed
        | MemoryError::NotSealed
        | MemoryError::PreparedOnly => MandrillStatus::InternalDefect,
    }
}

/// Decode C-ABI `span_kind` (`0..=4`) into `opentelemetry::trace::SpanKind`.
const fn decode_span_kind(raw: u32) -> Result<SpanKind, MandrillStatus> {
    match raw {
        0 => Ok(SpanKind::Internal),
        1 => Ok(SpanKind::Server),
        2 => Ok(SpanKind::Client),
        3 => Ok(SpanKind::Producer),
        4 => Ok(SpanKind::Consumer),
        _ => Err(MandrillStatus::InvalidArg),
    }
}

/// Stable static label for `SpanKind`.
const fn span_kind_label(kind: &SpanKind) -> &'static str {
    match kind {
        SpanKind::Internal => "internal",
        SpanKind::Server => "server",
        SpanKind::Client => "client",
        SpanKind::Producer => "producer",
        SpanKind::Consumer => "consumer",
    }
}

/// Decode C-ABI `log_level` (`0..=4`) into `tracing::Level`.
const fn decode_tracing_level(raw: u32) -> Result<Level, MandrillStatus> {
    match raw {
        0 => Ok(Level::TRACE),
        1 => Ok(Level::DEBUG),
        2 => Ok(Level::INFO),
        3 => Ok(Level::WARN),
        4 => Ok(Level::ERROR),
        _ => Err(MandrillStatus::InvalidArg),
    }
}

/// Create a `tracing::Span` at the requested runtime `Level`.
fn create_tracing_span(
    level: Level,
    span_name: &str,
    trace_id: &str,
    span_id: &str,
    span_kind: &str,
) -> tracing::Span {
    match level {
        Level::TRACE => tracing::trace_span!(
            "mandrill.span",
            otel.name = span_name,
            trace_id = trace_id,
            span_id = span_id,
            otel.kind = span_kind
        ),
        Level::DEBUG => tracing::debug_span!(
            "mandrill.span",
            otel.name = span_name,
            trace_id = trace_id,
            span_id = span_id,
            otel.kind = span_kind
        ),
        Level::INFO => tracing::info_span!(
            "mandrill.span",
            otel.name = span_name,
            trace_id = trace_id,
            span_id = span_id,
            otel.kind = span_kind
        ),
        Level::WARN => tracing::warn_span!(
            "mandrill.span",
            otel.name = span_name,
            trace_id = trace_id,
            span_id = span_id,
            otel.kind = span_kind
        ),
        Level::ERROR => tracing::error_span!(
            "mandrill.span",
            otel.name = span_name,
            trace_id = trace_id,
            span_id = span_id,
            otel.kind = span_kind
        ),
    }
}

/// Emit a structured `tracing` event correlated by W3C trace ID.
fn emit_tracing_event(
    level: Level,
    log_target: &str,
    message: &str,
    trace_id_hi: u64,
    trace_id_lo: u64,
) {
    match level {
        Level::TRACE => tracing::trace!(
            log_target = log_target,
            trace_id_hi = trace_id_hi,
            trace_id_lo = trace_id_lo,
            "{message}"
        ),
        Level::DEBUG => tracing::debug!(
            log_target = log_target,
            trace_id_hi = trace_id_hi,
            trace_id_lo = trace_id_lo,
            "{message}"
        ),
        Level::INFO => tracing::info!(
            log_target = log_target,
            trace_id_hi = trace_id_hi,
            trace_id_lo = trace_id_lo,
            "{message}"
        ),
        Level::WARN => tracing::warn!(
            log_target = log_target,
            trace_id_hi = trace_id_hi,
            trace_id_lo = trace_id_lo,
            "{message}"
        ),
        Level::ERROR => tracing::error!(
            log_target = log_target,
            trace_id_hi = trace_id_hi,
            trace_id_lo = trace_id_lo,
            "{message}"
        ),
    }
}

/// Generate a cryptographically random non-zero 128-bit W3C trace ID `(hi, lo)`.
fn generate_nonzero_trace_id() -> Result<(u64, u64), MandrillStatus> {
    let mut buf = [0_u8; 16];
    for _ in 0..MAX_CSPRNG_NONZERO_ATTEMPTS {
        OsRandomBytes
            .fill_bytes(&mut buf)
            .map_err(|_| MandrillStatus::InternalDefect)?;
        let hi_slice = buf.get(0..8).ok_or(MandrillStatus::InternalDefect)?;
        let lo_slice = buf.get(8..16).ok_or(MandrillStatus::InternalDefect)?;
        let hi = u64::from_be_bytes(
            hi_slice
                .try_into()
                .map_err(|_| MandrillStatus::InternalDefect)?,
        );
        let lo = u64::from_be_bytes(
            lo_slice
                .try_into()
                .map_err(|_| MandrillStatus::InternalDefect)?,
        );
        if (hi | lo) != 0 {
            return Ok((hi, lo));
        }
    }
    Err(MandrillStatus::InternalDefect)
}

/// Generate a cryptographically random non-zero 64-bit W3C span ID.
fn generate_nonzero_span_id() -> Result<u64, MandrillStatus> {
    let mut buf = [0_u8; 8];
    for _ in 0..MAX_CSPRNG_NONZERO_ATTEMPTS {
        OsRandomBytes
            .fill_bytes(&mut buf)
            .map_err(|_| MandrillStatus::InternalDefect)?;
        let val = u64::from_be_bytes(buf);
        if val != 0 {
            return Ok(val);
        }
    }
    Err(MandrillStatus::InternalDefect)
}

/// Parse 16 lowercase ASCII hex characters into a `u64` (strict W3C lowercase hex).
fn parse_lower_hex_u64(hex: &str) -> Result<u64, MandrillStatus> {
    if hex.len() != 16 {
        return Err(MandrillStatus::InvalidArg);
    }
    let mut acc: u64 = 0;
    for byte in hex.bytes() {
        let nibble = lower_hex_nibble(byte).ok_or(MandrillStatus::InvalidArg)?;
        acc = (acc << 4) | u64::from(nibble);
    }
    Ok(acc)
}

/// Parse 2 lowercase ASCII hex characters into a `u8` (strict W3C lowercase hex).
fn parse_lower_hex_u8(hex: &str) -> Result<u8, MandrillStatus> {
    let bytes = hex.as_bytes();
    if bytes.len() != 2 {
        return Err(MandrillStatus::InvalidArg);
    }
    let hi = lower_hex_nibble(*bytes.first().ok_or(MandrillStatus::InvalidArg)?)
        .ok_or(MandrillStatus::InvalidArg)?;
    let lo = lower_hex_nibble(*bytes.get(1).ok_or(MandrillStatus::InvalidArg)?)
        .ok_or(MandrillStatus::InvalidArg)?;
    Ok((hi << 4) | lo)
}

/// Decode one lowercase ASCII hexadecimal digit (`0-9`, `a-f`).
const fn lower_hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        _ => None,
    }
}
