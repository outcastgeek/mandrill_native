//! C-ABI structs, status codes, enums, and compile-time size/alignment/offset locks
//! for `effect_otel_bridge`.
//!
//! Layout-identical to `mpkgs/effect_otel/include/effect_otel_bridge.h` and
//! `mpkgs/effect_otel/effect_otel/ffi.mojo`.

use core::mem::{align_of, offset_of, size_of};
use effect::{LogLevel, MetricDomain, MetricKind, SpanOutcome};
use effect_otel::{
    ExportConfigurationError, LatencyUnit, Level, LifecyclePhase, LogRouting, NativeError,
    NativeInstrumentKind, OtelMetricError, PreparedLifecycleCause, Signal, SpanKind,
};
use mojo_effect_bridge::abi::{BridgeStatus, MojoRegionUsage};
use mojo_effect_bridge::allocator::extension_id_fnv1a;
use opentelemetry_sdk::metrics::Temporality;

/// OpenTelemetry bridge-specific status code: provider admission is closed.
pub const OTEL_ERR_PROVIDER_CLOSED: i32 = 100;
/// OpenTelemetry bridge-specific status code: no active span matched the handle or context.
pub const OTEL_ERR_NO_ACTIVE_SPAN: i32 = 101;
/// OpenTelemetry bridge-specific status code: invalid parent context.
pub const OTEL_ERR_PARENT: i32 = 102;
/// OpenTelemetry bridge-specific status code: invalid metric definition.
pub const OTEL_ERR_INVALID_METRIC_DEF: i32 = 103;
/// OpenTelemetry bridge-specific status code: conflicting metric definition.
pub const OTEL_ERR_CONFLICTING_METRIC_DEF: i32 = 104;
/// OpenTelemetry bridge-specific status code: metric descriptor or series capacity reached.
pub const OTEL_ERR_METRIC_CAPACITY: i32 = 105;
/// OpenTelemetry bridge-specific status code: metric sample kind mismatched descriptor.
pub const OTEL_ERR_METRIC_WRONG_KIND: i32 = 106;
/// OpenTelemetry bridge-specific status code: metric conversion lost numeric precision.
pub const OTEL_ERR_METRIC_PRECISION_LOSS: i32 = 107;
/// OpenTelemetry bridge-specific status code: invalid batch export configuration.
pub const OTEL_ERR_EXPORT_CONFIG_BATCH: i32 = 108;
/// OpenTelemetry bridge-specific status code: invalid metrics export configuration.
pub const OTEL_ERR_EXPORT_CONFIG_METRICS: i32 = 109;
/// OpenTelemetry bridge-specific status code: provider startup/acquisition failed.
pub const OTEL_ERR_LIFECYCLE_ACQUIRE: i32 = 110;
/// OpenTelemetry bridge-specific status code: provider close or flush failed.
pub const OTEL_ERR_LIFECYCLE_CLOSE: i32 = 111;
/// OpenTelemetry bridge-specific status code: close observer admission failed.
pub const OTEL_ERR_LIFECYCLE_OBSERVE: i32 = 112;
/// OpenTelemetry bridge-specific status code: shutdown worker or blocking pool refusal.
pub const OTEL_ERR_SHUTDOWN_REFUSAL: i32 = 113;
/// OpenTelemetry bridge-specific status code: caller output buffer too small.
pub const OTEL_ERR_BUFFER_TOO_SMALL: i32 = 114;

/// Provider backend mode selector: no-op SDK providers.
pub const OTEL_PROVIDER_NOOP: u8 = 0;
/// Provider backend mode selector: in-memory test capture exporters.
pub const OTEL_PROVIDER_IN_MEMORY: u8 = 1;
/// Provider backend mode selector: bounded regional `PreparedExport` sink.
pub const OTEL_PROVIDER_PREPARED_EXPORT: u8 = 2;
/// Provider backend mode selector: bounded regional `PreparedExport` writing via `effect::StandardConsole`.
pub const OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE: u8 = 3;

/// Signal code: none / empty order slot.
pub const OTEL_SIGNAL_NONE: u8 = 0;
/// Signal code: traces (`Signal::Traces`).
pub const OTEL_SIGNAL_TRACES: u8 = 1;
/// Signal code: metrics (`Signal::Metrics`).
pub const OTEL_SIGNAL_METRICS: u8 = 2;
/// Signal code: logs (`Signal::Logs`).
pub const OTEL_SIGNAL_LOGS: u8 = 3;

/// Lifecycle phase code: none.
pub const OTEL_PHASE_NONE: u8 = 0;
/// Lifecycle phase code: acquire (`LifecyclePhase::Acquire`).
pub const OTEL_PHASE_ACQUIRE: u8 = 1;
/// Lifecycle phase code: flush (`LifecyclePhase::Flush`).
pub const OTEL_PHASE_FLUSH: u8 = 2;
/// Lifecycle phase code: shutdown (`LifecyclePhase::Shutdown`).
pub const OTEL_PHASE_SHUTDOWN: u8 = 3;

/// Lifecycle failure cause code: none.
pub const OTEL_CAUSE_NONE: u8 = 0;
/// Lifecycle failure cause code: SDK error (`PreparedLifecycleCause::Sdk`).
pub const OTEL_CAUSE_SDK: u8 = 1;
/// Lifecycle failure cause code: native defect (`PreparedLifecycleCause::Native`).
pub const OTEL_CAUSE_NATIVE: u8 = 2;
/// Lifecycle failure cause code: shutdown budget expired (`PreparedLifecycleCause::BudgetExpired`).
pub const OTEL_CAUSE_BUDGET_EXPIRED: u8 = 3;
/// Lifecycle failure cause code: provider refusal.
pub const OTEL_CAUSE_REFUSAL: u8 = 4;

/// W3C Trace Context trace ID length in bytes (`16` bytes / 128 bits).
pub const OTEL_TRACE_ID_BYTES: usize = 16;
/// W3C Trace Context span ID length in bytes (`8` bytes / 64 bits).
pub const OTEL_SPAN_ID_BYTES: usize = 8;
/// Fixed lifecycle flush/shutdown order report slots (`[u8; 4]`, 3 signals + sentinel).
pub const OTEL_ORDER_SLOTS: usize = 4;

/// Packed typed attribute tag: `bool`.
pub const OTEL_ATTR_BOOL: u8 = 0;
/// Packed typed attribute tag: `i64`.
pub const OTEL_ATTR_I64: u8 = 1;
/// Packed typed attribute tag: `f64`.
pub const OTEL_ATTR_F64: u8 = 2;
/// Packed typed attribute tag: UTF-8 string.
pub const OTEL_ATTR_STRING: u8 = 3;

/// Span status code: `Status::Unset`.
pub const OTEL_STATUS_UNSET: u8 = 0;
/// Span status code: `Status::Ok`.
pub const OTEL_STATUS_OK: u8 = 1;
/// Span status code: `Status::Error`.
pub const OTEL_STATUS_ERROR: u8 = 2;

/// Wire span kind code: `SpanKind::Internal`.
pub const OTEL_SPAN_KIND_INTERNAL: u8 = 0;
/// Wire span kind code: `SpanKind::Server`.
pub const OTEL_SPAN_KIND_SERVER: u8 = 1;
/// Wire span kind code: `SpanKind::Client`.
pub const OTEL_SPAN_KIND_CLIENT: u8 = 2;
/// Wire span kind code: `SpanKind::Producer`.
pub const OTEL_SPAN_KIND_PRODUCER: u8 = 3;
/// Wire span kind code: `SpanKind::Consumer`.
pub const OTEL_SPAN_KIND_CONSUMER: u8 = 4;

/// Wire span level code: `tracing::Level::TRACE` (`1`).
pub const OTEL_SPAN_LEVEL_TRACE: u8 = 1;
/// Wire span level code: `tracing::Level::DEBUG` (`2`).
pub const OTEL_SPAN_LEVEL_DEBUG: u8 = 2;
/// Wire span level code: `tracing::Level::INFO` (`3`).
pub const OTEL_SPAN_LEVEL_INFO: u8 = 3;
/// Wire span level code: `tracing::Level::WARN` (`4`).
pub const OTEL_SPAN_LEVEL_WARN: u8 = 4;
/// Wire span level code: `tracing::Level::ERROR` (`5`).
pub const OTEL_SPAN_LEVEL_ERROR: u8 = 5;

/// Wire span outcome code: `SpanOutcome::Succeeded`.
pub const OTEL_SPAN_OUTCOME_SUCCEEDED: u8 = 0;
/// Wire span outcome code: `SpanOutcome::Failed`.
pub const OTEL_SPAN_OUTCOME_FAILED: u8 = 1;
/// Wire span outcome code: `SpanOutcome::Defected`.
pub const OTEL_SPAN_OUTCOME_DEFECTED: u8 = 2;
/// Wire span outcome code: `SpanOutcome::Interrupted`.
pub const OTEL_SPAN_OUTCOME_INTERRUPTED: u8 = 3;
/// Wire span outcome code: `SpanOutcome::Abandoned`.
pub const OTEL_SPAN_OUTCOME_ABANDONED: u8 = 4;

/// Wire log level code: `LogLevel::Debug`.
pub const OTEL_LOG_LEVEL_DEBUG: u8 = 0;
/// Wire log level code: `LogLevel::Info`.
pub const OTEL_LOG_LEVEL_INFO: u8 = 1;
/// Wire log level code: `LogLevel::Warn`.
pub const OTEL_LOG_LEVEL_WARN: u8 = 2;
/// Wire log level code: `LogLevel::Error`.
pub const OTEL_LOG_LEVEL_ERROR: u8 = 3;

/// Wire native instrument kind code: `CounterU64`.
pub const OTEL_INSTRUMENT_COUNTER_U64: u8 = 0;
/// Wire native instrument kind code: `CounterF64`.
pub const OTEL_INSTRUMENT_COUNTER_F64: u8 = 1;
/// Wire native instrument kind code: `UpDownI64`.
pub const OTEL_INSTRUMENT_UP_DOWN_I64: u8 = 2;
/// Wire native instrument kind code: `UpDownF64`.
pub const OTEL_INSTRUMENT_UP_DOWN_F64: u8 = 3;
/// Wire native instrument kind code: `GaugeI64`.
pub const OTEL_INSTRUMENT_GAUGE_I64: u8 = 4;
/// Wire native instrument kind code: `GaugeU64`.
pub const OTEL_INSTRUMENT_GAUGE_U64: u8 = 5;
/// Wire native instrument kind code: `GaugeF64`.
pub const OTEL_INSTRUMENT_GAUGE_F64: u8 = 6;
/// Wire native instrument kind code: `HistogramU64`.
pub const OTEL_INSTRUMENT_HISTOGRAM_U64: u8 = 7;
/// Wire native instrument kind code: `HistogramF64`.
pub const OTEL_INSTRUMENT_HISTOGRAM_F64: u8 = 8;

/// Wire latency unit code: `None`.
pub const OTEL_LATENCY_UNIT_NONE: u8 = 0;
/// Wire latency unit code: `LatencyUnit::Nanoseconds`.
pub const OTEL_LATENCY_UNIT_NANOSECONDS: u8 = 1;
/// Wire latency unit code: `LatencyUnit::Microseconds`.
pub const OTEL_LATENCY_UNIT_MICROSECONDS: u8 = 2;
/// Wire latency unit code: `LatencyUnit::Milliseconds`.
pub const OTEL_LATENCY_UNIT_MILLISECONDS: u8 = 3;
/// Wire latency unit code: `LatencyUnit::Seconds`.
pub const OTEL_LATENCY_UNIT_SECONDS: u8 = 4;

/// Wire portable metric kind code: `MetricKind::Counter`.
pub const OTEL_METRIC_KIND_COUNTER: u8 = 0;
/// Wire portable metric kind code: `MetricKind::Gauge`.
pub const OTEL_METRIC_KIND_GAUGE: u8 = 1;
/// Wire portable metric kind code: `MetricKind::Latency`.
pub const OTEL_METRIC_KIND_LATENCY: u8 = 2;

/// Wire portable metric domain code: `MetricDomain::General`.
pub const OTEL_METRIC_DOMAIN_GENERAL: u8 = 0;
/// Wire portable metric domain code: `MetricDomain::Queue`.
pub const OTEL_METRIC_DOMAIN_QUEUE: u8 = 1;
/// Wire portable metric domain code: `MetricDomain::Retry`.
pub const OTEL_METRIC_DOMAIN_RETRY: u8 = 2;
/// Wire portable metric domain code: `MetricDomain::Commit`.
pub const OTEL_METRIC_DOMAIN_COMMIT: u8 = 3;

/// Wire log routing code: `LogRouting::EffectLogsOnly`.
pub const OTEL_LOG_ROUTING_EFFECT_LOGS_ONLY: u8 = 0;
/// Wire log routing code: `LogRouting::NativeEventsAsLogs`.
pub const OTEL_LOG_ROUTING_NATIVE_EVENTS_AS_LOGS: u8 = 1;

/// Wire metric aggregation temporality code: `Temporality::Cumulative`.
pub const OTEL_TEMPORALITY_CUMULATIVE: u8 = 0;
/// Wire metric aggregation temporality code: `Temporality::Delta`.
pub const OTEL_TEMPORALITY_DELTA: u8 = 1;
/// Wire metric aggregation temporality code: `Temporality::LowMemory`.
pub const OTEL_TEMPORALITY_LOW_MEMORY: u8 = 2;

/// Deterministic FNV-1a 64-bit extension ID for `effect.otel.context`
/// (exact match to `mpkgs/asgi/asgi/types.mojo` `EXT_OTEL_CONTEXT`).
pub const EXT_OTEL_CONTEXT_ID: u64 = extension_id_fnv1a(b"effect.otel.context");

/// Caller-explicit OpenTelemetry subsystem capacities (ZERO library defaults).
#[repr(C)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct COtelCapacity {
    /// Maximum concurrent live spans.
    pub spans: usize,
    /// Maximum UTF-8 bytes per span name.
    pub name_bytes: usize,
    /// Maximum annotation key-value pairs per span.
    pub annotations: usize,
    /// Maximum packed annotation bytes per span.
    pub annotation_bytes: usize,
    /// Concurrent redaction/handoff signal record slots (`PreparedOtelSignalCapacity::records`).
    pub signal_records: usize,
    /// Maximum packed signal record bytes (`PreparedOtelSignalCapacity::record_bytes`).
    pub signal_record_bytes: usize,
    /// Maximum UTF-8 bytes per event name (`PreparedOtelSignalCapacity::event_name_bytes`).
    pub event_name_bytes: usize,
    /// Maximum attributes per signal record (`PreparedOtelSignalCapacity::attributes`).
    pub signal_attributes: usize,
    /// Maximum links per span start (`PreparedOtelSignalCapacity::links`).
    pub signal_links: usize,
    /// Maximum distinct metric descriptors (`MetricPolicy::descriptors`).
    pub metric_descriptors: usize,
    /// Maximum label series per metric descriptor (`MetricPolicy::series_per_descriptor`).
    pub metric_series_per_descriptor: usize,
    /// Concurrent metric recording drafts (`PreparedOtelMetricCapacity::drafts`).
    pub metric_drafts: usize,
    /// Maximum labels per metric series (`PreparedOtelMetricCapacity::labels_per_series`).
    pub metric_labels_per_series: usize,
    /// Maximum label bytes per metric series (`PreparedOtelMetricCapacity::label_bytes_per_series`).
    pub metric_label_bytes_per_series: usize,
    /// Concurrent propagation carrier operations (`PreparedPropagationCapacity::carriers`).
    pub propagation_carriers: usize,
    /// Distinct fields per propagation carrier (`PreparedPropagationCapacity::fields`).
    pub propagation_fields: usize,
    /// Visible values per propagation carrier (`PreparedPropagationCapacity::values`).
    pub propagation_values: usize,
    /// Total text bytes per propagation carrier (`PreparedPropagationCapacity::bytes`).
    pub propagation_bytes: usize,
    /// Concurrent encoded export batch buffers (`PreparedExportCapacity::batches`).
    pub export_batches: usize,
    /// Maximum bytes per encoded export batch (`PreparedExportCapacity::bytes_per_batch`).
    pub export_bytes_per_batch: usize,
    /// Control frames in `otel.lifecycle` (minimum `MIN_CONTROL_FRAMES = 5` for standalone
    /// `OtelBackend` + framed close; `>= MIN_ASGI_CONTROL_FRAMES = 13` for `OtelAsgiHook`).
    pub controls_frames: usize,
    /// Prepared diagnostic queue entries (`PreparedDiagnosticCapacity::entries`).
    pub diagnostic_entries: usize,
    /// UTF-8 message bytes per prepared diagnostic (`PreparedDiagnosticCapacity::bytes_per_message`).
    pub diagnostic_message_bytes: usize,
    /// Simultaneously retained diagnostic drain snapshots (`PreparedDiagnosticCapacity::snapshots`).
    pub diagnostic_snapshots: usize,
    /// Additional concurrent close observers (`PreparedProviderLifecycle::partition_demand`).
    pub lifecycle_additional_observers: usize,
    /// Dedicated OS threads in `PreparedShutdownWorkers` (minimum `1`).
    pub shutdown_workers: usize,
    /// Bytes per panic message across `PreparedShutdownWorkers::PARKED_SHUTDOWN_PANICS` slots.
    pub shutdown_panic_bytes: usize,
    /// Explicit native OS thread stack size in bytes for shutdown and blocking workers.
    pub shutdown_worker_stack_bytes: usize,
    /// Concurrent regional `PreparedParker` slots in `otel.lifecycle` (minimum `1`).
    pub parker_slots: usize,
    /// Byte size of each runtime frame in `OtelSpanTable`'s `RunFrames` and recipe pools.
    pub run_frame_size: usize,
    /// Bounded queue capacity for the prepared startup/flush blocking worker pool (minimum `1`).
    pub blocking_queue_capacity: usize,
    /// Fixed OS worker threads for the prepared startup/flush blocking worker pool (minimum `1`).
    pub blocking_workers: usize,
    /// Maximum concurrently live regional `OtelContext` handles in `otel.carriers` (minimum `1`).
    pub context_slots: usize,
}

/// Caller-explicit SDK processor, reader, and shutdown limits (ZERO library defaults).
#[repr(C)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct COtelExportLimits {
    /// Trace batch exporter scheduled delay in milliseconds (non-zero).
    pub trace_interval_ms: u64,
    /// Log batch exporter scheduled delay in milliseconds (non-zero).
    pub log_interval_ms: u64,
    /// Metric periodic reader collection interval in milliseconds (non-zero).
    pub metric_interval_ms: u64,
    /// Total shutdown timeout budget in milliseconds (non-zero).
    pub shutdown_budget_ms: u64,
    /// Per-batch maximum export timeout in milliseconds (`PreparedBatchLimits::max_export_timeout`, non-zero).
    pub max_export_timeout_ms: u64,
    /// Maximum concurrent native provider accesses (`AdmissionCapacity::Bounded`, non-zero).
    pub native_access: usize,
    /// Bounded SDK trace batch queue size (non-zero).
    pub trace_queue: usize,
    /// Bounded SDK trace export batch size (`1..=trace_queue`).
    pub trace_batch: usize,
    /// Maximum encoded trace record bytes accepted before discard (non-zero).
    pub trace_record_bytes: usize,
    /// Bounded SDK log batch queue size (non-zero).
    pub log_queue: usize,
    /// Bounded SDK log export batch size (`1..=log_queue`).
    pub log_batch: usize,
    /// Maximum encoded log record bytes accepted before discard (non-zero).
    pub log_record_bytes: usize,
    /// Maximum metric series cardinality per stream (`1..usize::MAX`).
    pub metric_series_limit: usize,
    /// Maximum metric instruments per periodic export (non-zero).
    pub metrics_per_export: usize,
    /// Maximum concurrent trace exports (`PreparedBatchLimits::max_concurrent_exports`, non-zero;
    /// log batch export uses serial `1` as required by `opentelemetry_sdk::BatchLogProcessor`).
    pub max_concurrent_exports: usize,
    /// SDK `SpanLimits::max_events_per_span` (non-zero).
    pub max_events_per_span: u32,
    /// SDK `SpanLimits::max_attributes_per_span` (non-zero).
    pub max_attributes_per_span: u32,
    /// SDK `SpanLimits::max_links_per_span` (non-zero).
    pub max_links_per_span: u32,
    /// SDK `SpanLimits::max_attributes_per_event` (non-zero).
    pub max_attributes_per_event: u32,
    /// SDK `SpanLimits::max_attributes_per_link` (non-zero).
    pub max_attributes_per_link: u32,
    /// Reserved alignment field (caller initializes to `0`).
    pub reserved_u32: u32,
    /// Maximum nested `AnyValue` depth accepted for structured log records.
    pub log_nesting: u8,
    /// Metric temporality selector (`OTEL_TEMPORALITY_*`).
    pub temporality: u8,
    /// Log routing selector (`OTEL_LOG_ROUTING_*`).
    pub log_routing: u8,
    /// Whether `ShutdownPolicy` flushes signals before shutdown (`0=false`, non-zero=`true`).
    pub flush_before_shutdown: u8,
    /// Provider mode selector (`OTEL_PROVIDER_*`).
    pub provider_mode: u8,
    /// Explicit native span severity code (`OTEL_SPAN_LEVEL_*`, `1..=5`; `0` is rejected).
    pub span_level: u8,
    /// Explicit ABI alignment padding byte (caller initializes to `0`).
    pub pad0: u8,
    /// Explicit ABI alignment padding byte (caller initializes to `0`).
    pub pad1: u8,
}

/// Exact checked lower-bound memory demand queried from `crates/effect_otel`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct COtelDemand {
    /// Minimum total bytes required in consumer's dedicated `Region[OtelSeg]`.
    pub min_total_bytes: usize,
    /// Minimum power-of-two alignment required for the segment backing.
    pub required_alignment: usize,
    /// Minimum bytes required for `otel.signals`.
    pub min_signals_bytes: usize,
    /// Minimum bytes required for `otel.metrics`.
    pub min_metrics_bytes: usize,
    /// Minimum bytes required for `otel.carriers`.
    pub min_carriers_bytes: usize,
    /// Minimum bytes required for `otel.export`.
    pub min_export_bytes: usize,
    /// Minimum bytes required for `otel.lifecycle`.
    pub min_lifecycle_bytes: usize,
    /// Minimum bytes required for `otel.shutdown`.
    pub min_shutdown_bytes: usize,
}

/// Consumer-assigned dedicated `Region[OtelSeg]` budget split into 6 disjoint partitions.
#[repr(C)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct COtelSegmentBudget {
    /// Total bytes granted from consumer's dedicated `Region[OtelSeg]`.
    pub total_segment_bytes: usize,
    /// Segment alignment (power of two `>= required_alignment`).
    pub alignment: usize,
    /// Bytes assigned to `otel.signals`.
    pub signals_bytes: usize,
    /// Bytes assigned to `otel.metrics`.
    pub metrics_bytes: usize,
    /// Bytes assigned to `otel.carriers`.
    pub carriers_bytes: usize,
    /// Bytes assigned to `otel.export`.
    pub export_bytes: usize,
    /// Bytes assigned to `otel.lifecycle`.
    pub lifecycle_bytes: usize,
    /// Bytes assigned to `otel.shutdown`.
    pub shutdown_bytes: usize,
}

/// Live per-partition memory and span telemetry snapshot for `Region[OtelSeg]`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct COtelMemoryReport {
    /// Total backing bytes committed by `MemoryPlan`.
    pub committed_bytes: usize,
    /// Root control header + descriptor bytes inside `otel.lifecycle`.
    pub root_control_bytes: usize,
    /// Total usable partition storage bytes across all 6 partitions.
    pub partition_storage_bytes: usize,
    /// Usage telemetry for `otel.signals`.
    pub signals: MojoRegionUsage,
    /// Usage telemetry for `otel.metrics`.
    pub metrics: MojoRegionUsage,
    /// Usage telemetry for `otel.carriers`.
    pub carriers: MojoRegionUsage,
    /// Usage telemetry for `otel.export`.
    pub export: MojoRegionUsage,
    /// Usage telemetry for `otel.lifecycle`.
    pub lifecycle: MojoRegionUsage,
    /// Usage telemetry for `otel.shutdown`.
    pub shutdown: MojoRegionUsage,
    /// Currently active spans tracked in `OtelSpanTable`.
    pub active_spans: usize,
    /// Currently active control frames checked out from `otel.lifecycle`.
    pub active_control_frames: usize,
}

/// Terminal lifecycle report produced by `PreparedOwnedProviders::close()` via `PreparedShutdownWorkers`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct COtelLifecycleReport {
    /// Terminal C-ABI outcome status code.
    pub outcome_code: i32,
    /// Total failures observed across acquire/flush/shutdown.
    pub failure_count: u32,
    /// Failures discarded when the fixed failure vector reached capacity.
    pub discarded_failures: u32,
    /// Shutdown worker panics observed.
    pub worker_panics: u32,
    /// Diagnostic sink deliveries recorded during shutdown.
    pub diagnostic_deliveries: u32,
    /// Non-zero once providers have completed close.
    pub closed: u8,
    /// First failed signal code (`OTEL_SIGNAL_*`).
    pub first_signal: u8,
    /// First failed lifecycle phase code (`OTEL_PHASE_*`).
    pub first_phase: u8,
    /// First failure cause code (`OTEL_CAUSE_*`).
    pub first_cause: u8,
    /// Observed close flush order (`OTEL_SIGNAL_*` sequence).
    pub flush_order: [u8; OTEL_ORDER_SLOTS],
    /// Observed shutdown order (`OTEL_SIGNAL_*` sequence).
    pub shutdown_order: [u8; OTEL_ORDER_SLOTS],
}

/// Distributed W3C span identity + baggage summary.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct COtelSpanContext {
    /// 16-byte W3C trace identifier.
    pub trace_id: [u8; OTEL_TRACE_ID_BYTES],
    /// 8-byte W3C span identifier.
    pub span_id: [u8; OTEL_SPAN_ID_BYTES],
    /// W3C trace flags byte.
    pub trace_flags: u8,
    /// Non-zero if the span context originated from a remote parent.
    pub is_remote: u8,
    /// Non-zero if `trace_id` and `span_id` are valid.
    pub is_valid: u8,
    /// Explicit alignment padding byte.
    pub pad: u8,
    /// Number of baggage entries attached to the context.
    pub baggage_count: u32,
}

/// Captured telemetry counters when running with `OTEL_PROVIDER_IN_MEMORY`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct COtelInMemoryStats {
    /// Total finished spans exported to `InMemorySpanExporter`.
    pub finished_spans: u64,
    /// Total log records exported to `InMemoryLogExporter`.
    pub exported_log_records: u64,
    /// Total metric export batches captured.
    pub exported_metric_batches: u64,
    /// Total metric data points captured.
    pub exported_metric_points: u64,
    /// Total events recorded across finished spans.
    pub span_events_total: u64,
    /// Total links recorded across finished spans.
    pub span_links_total: u64,
    /// Total attributes recorded across finished spans.
    pub span_attributes_total: u64,
    /// Total spans finished with `Status::Error`.
    pub error_spans_total: u64,
    /// Total spans finished with `Status::Ok`.
    pub ok_spans_total: u64,
    /// Total exported logs carrying a valid trace context.
    pub logs_with_trace_id: u64,
    /// Non-zero once trace exporter shutdown ran.
    pub trace_shutdown_called: u8,
    /// Non-zero once metric exporter shutdown ran.
    pub metric_shutdown_called: u8,
    /// Non-zero once log exporter shutdown ran.
    pub log_shutdown_called: u8,
    /// Explicit alignment padding bytes.
    pub pad: [u8; 5],
}

/// Bounded regional export counters when running with `OTEL_PROVIDER_PREPARED_EXPORT`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct COtelExportStats {
    /// Total encoded trace batches delivered.
    pub trace_batches_sent: u64,
    /// Total encoded log batches delivered.
    pub log_batches_sent: u64,
    /// Total encoded metric batches delivered.
    pub metric_batches_sent: u64,
    /// Total encoded trace bytes delivered.
    pub trace_bytes_sent: u64,
    /// Total encoded log bytes delivered.
    pub log_bytes_sent: u64,
    /// Total encoded metric bytes delivered.
    pub metric_bytes_sent: u64,
    /// Discarded trace records exceeding configured bounds.
    pub discarded_trace_records: u64,
    /// Discarded trace batches exceeding configured bounds.
    pub discarded_trace_batches: u64,
    /// Discarded log records exceeding configured bounds.
    pub discarded_log_records: u64,
    /// Discarded log batches exceeding configured bounds.
    pub discarded_log_batches: u64,
    /// Discarded metric records exceeding configured bounds.
    pub discarded_metric_records: u64,
    /// Discarded metric batches exceeding configured bounds.
    pub discarded_metric_batches: u64,
}

/// ASGI `RequestHooks` observation counters (`around_selection` + `on_exit`).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct COtelAsgiStats {
    /// Total HTTP requests traced by `OtelAsgiHook`.
    pub requests_traced: u64,
    /// Total HTTP request completions observed by `on_exit`.
    pub completions_observed: u64,
    /// Total completions whose response committed.
    pub committed_completions: u64,
    /// Total completions whose primary outcome did not succeed.
    pub failed_completions: u64,
    /// Total completions where cleanup failed.
    pub cleanup_failed_completions: u64,
    /// Total completions with an observed elapsed duration.
    pub elapsed_observed: u64,
    /// Most recently observed active trace ID.
    pub last_trace_id: [u8; OTEL_TRACE_ID_BYTES],
    /// Most recently observed active span ID.
    pub last_span_id: [u8; OTEL_SPAN_ID_BYTES],
}

/// Map `NativeError` into a stable C-ABI status code.
#[must_use]
pub const fn status_from_native_error(error: &NativeError) -> i32 {
    match error {
        NativeError::Memory(mem) => BridgeStatus::from_memory(*mem).as_i32(),
        NativeError::NoActiveSpan => OTEL_ERR_NO_ACTIVE_SPAN,
        NativeError::Parent(_) => OTEL_ERR_PARENT,
        NativeError::ProviderClosed => OTEL_ERR_PROVIDER_CLOSED,
        NativeError::Native(_) => BridgeStatus::Defect.as_i32(),
    }
}

/// Map `OtelMetricError` into a stable C-ABI status code.
#[must_use]
pub const fn status_from_metric_error(error: &OtelMetricError) -> i32 {
    match error {
        OtelMetricError::Memory(mem) => BridgeStatus::from_memory(*mem).as_i32(),
        OtelMetricError::ProviderClosed => OTEL_ERR_PROVIDER_CLOSED,
        OtelMetricError::InvalidDefinition => OTEL_ERR_INVALID_METRIC_DEF,
        OtelMetricError::ConflictingDefinition => OTEL_ERR_CONFLICTING_METRIC_DEF,
        OtelMetricError::CapacityReached => OTEL_ERR_METRIC_CAPACITY,
        OtelMetricError::WrongKind => OTEL_ERR_METRIC_WRONG_KIND,
        OtelMetricError::PrecisionLoss => OTEL_ERR_METRIC_PRECISION_LOSS,
        OtelMetricError::Native(_) => BridgeStatus::Defect.as_i32(),
    }
}

/// Map `ExportConfigurationError` into a stable C-ABI status code.
#[must_use]
pub const fn status_from_export_config(error: ExportConfigurationError) -> i32 {
    match error {
        ExportConfigurationError::Batch(_) => OTEL_ERR_EXPORT_CONFIG_BATCH,
        ExportConfigurationError::Metrics => OTEL_ERR_EXPORT_CONFIG_METRICS,
    }
}

/// Encode `Signal` into C-ABI signal code.
#[must_use]
pub const fn encode_signal(signal: Signal) -> u8 {
    match signal {
        Signal::Traces => OTEL_SIGNAL_TRACES,
        Signal::Metrics => OTEL_SIGNAL_METRICS,
        Signal::Logs => OTEL_SIGNAL_LOGS,
    }
}

/// Encode `LifecyclePhase` into C-ABI phase code.
#[must_use]
pub const fn encode_phase(phase: LifecyclePhase) -> u8 {
    match phase {
        LifecyclePhase::Acquire => OTEL_PHASE_ACQUIRE,
        LifecyclePhase::Flush => OTEL_PHASE_FLUSH,
        LifecyclePhase::Shutdown => OTEL_PHASE_SHUTDOWN,
    }
}

/// Encode `PreparedLifecycleCause` into C-ABI cause code.
#[must_use]
pub const fn encode_cause(cause: &PreparedLifecycleCause) -> u8 {
    match cause {
        PreparedLifecycleCause::Sdk(_) => OTEL_CAUSE_SDK,
        PreparedLifecycleCause::Native(_) => OTEL_CAUSE_NATIVE,
        PreparedLifecycleCause::BudgetExpired => OTEL_CAUSE_BUDGET_EXPIRED,
    }
}

/// Decode C-ABI `span_kind` (`0..=4`) into `opentelemetry::trace::SpanKind`.
#[must_use]
pub const fn decode_span_kind(code: u8) -> Option<SpanKind> {
    match code {
        OTEL_SPAN_KIND_INTERNAL => Some(SpanKind::Internal),
        OTEL_SPAN_KIND_SERVER => Some(SpanKind::Server),
        OTEL_SPAN_KIND_CLIENT => Some(SpanKind::Client),
        OTEL_SPAN_KIND_PRODUCER => Some(SpanKind::Producer),
        OTEL_SPAN_KIND_CONSUMER => Some(SpanKind::Consumer),
        _ => None,
    }
}

/// Decode C-ABI `span_level` (`1..=5`) into `effect_otel::Level` (`tracing::Level`).
///
/// Rejects `0` and unknown codes cleanly with `None` (ZERO hidden default level).
#[must_use]
pub const fn decode_span_level(code: u8) -> Option<Level> {
    match code {
        OTEL_SPAN_LEVEL_TRACE => Some(Level::TRACE),
        OTEL_SPAN_LEVEL_DEBUG => Some(Level::DEBUG),
        OTEL_SPAN_LEVEL_INFO => Some(Level::INFO),
        OTEL_SPAN_LEVEL_WARN => Some(Level::WARN),
        OTEL_SPAN_LEVEL_ERROR => Some(Level::ERROR),
        _ => None,
    }
}

/// Decode C-ABI `outcome_code` (`0..=4`) into `effect::SpanOutcome`.
#[must_use]
pub const fn decode_span_outcome(code: u8) -> Option<SpanOutcome> {
    match code {
        OTEL_SPAN_OUTCOME_SUCCEEDED => Some(SpanOutcome::Succeeded),
        OTEL_SPAN_OUTCOME_FAILED => Some(SpanOutcome::Failed),
        OTEL_SPAN_OUTCOME_DEFECTED => Some(SpanOutcome::Defected),
        OTEL_SPAN_OUTCOME_INTERRUPTED => Some(SpanOutcome::Interrupted),
        OTEL_SPAN_OUTCOME_ABANDONED => Some(SpanOutcome::Abandoned),
        _ => None,
    }
}

/// Decode C-ABI `level_code` (`0..=3`) into `effect::LogLevel`.
#[must_use]
pub const fn decode_log_level(code: u8) -> Option<LogLevel> {
    match code {
        OTEL_LOG_LEVEL_DEBUG => Some(LogLevel::Debug),
        OTEL_LOG_LEVEL_INFO => Some(LogLevel::Info),
        OTEL_LOG_LEVEL_WARN => Some(LogLevel::Warn),
        OTEL_LOG_LEVEL_ERROR => Some(LogLevel::Error),
        _ => None,
    }
}

/// Decode C-ABI `instrument_kind` (`0..=8`) into all 9 `NativeInstrumentKind` variants.
#[must_use]
pub const fn decode_native_instrument_kind(code: u8) -> Option<NativeInstrumentKind> {
    match code {
        OTEL_INSTRUMENT_COUNTER_U64 => Some(NativeInstrumentKind::CounterU64),
        OTEL_INSTRUMENT_COUNTER_F64 => Some(NativeInstrumentKind::CounterF64),
        OTEL_INSTRUMENT_UP_DOWN_I64 => Some(NativeInstrumentKind::UpDownI64),
        OTEL_INSTRUMENT_UP_DOWN_F64 => Some(NativeInstrumentKind::UpDownF64),
        OTEL_INSTRUMENT_GAUGE_I64 => Some(NativeInstrumentKind::GaugeI64),
        OTEL_INSTRUMENT_GAUGE_U64 => Some(NativeInstrumentKind::GaugeU64),
        OTEL_INSTRUMENT_GAUGE_F64 => Some(NativeInstrumentKind::GaugeF64),
        OTEL_INSTRUMENT_HISTOGRAM_U64 => Some(NativeInstrumentKind::HistogramU64),
        OTEL_INSTRUMENT_HISTOGRAM_F64 => Some(NativeInstrumentKind::HistogramF64),
        _ => None,
    }
}

/// Decode C-ABI `latency_unit` (`0=None, 1=ns, 2=us, 3=ms, 4=s`).
///
/// # Errors
/// Returns `OTEL_ERR_INVALID_METRIC_DEF` for unknown latency unit codes.
pub const fn decode_latency_unit(code: u8) -> Result<Option<LatencyUnit>, i32> {
    match code {
        OTEL_LATENCY_UNIT_NONE => Ok(None),
        OTEL_LATENCY_UNIT_NANOSECONDS => Ok(Some(LatencyUnit::Nanoseconds)),
        OTEL_LATENCY_UNIT_MICROSECONDS => Ok(Some(LatencyUnit::Microseconds)),
        OTEL_LATENCY_UNIT_MILLISECONDS => Ok(Some(LatencyUnit::Milliseconds)),
        OTEL_LATENCY_UNIT_SECONDS => Ok(Some(LatencyUnit::Seconds)),
        _ => Err(OTEL_ERR_INVALID_METRIC_DEF),
    }
}

/// Decode C-ABI `metric_kind` (`0=Counter, 1=Gauge, 2=Latency`).
#[must_use]
pub const fn decode_metric_kind(code: u8) -> Option<MetricKind> {
    match code {
        OTEL_METRIC_KIND_COUNTER => Some(MetricKind::Counter),
        OTEL_METRIC_KIND_GAUGE => Some(MetricKind::Gauge),
        OTEL_METRIC_KIND_LATENCY => Some(MetricKind::Latency),
        _ => None,
    }
}

/// Decode C-ABI `metric_domain` (`0=General, 1=Queue, 2=Retry, 3=Commit`).
#[must_use]
pub const fn decode_metric_domain(code: u8) -> Option<MetricDomain> {
    match code {
        OTEL_METRIC_DOMAIN_GENERAL => Some(MetricDomain::General),
        OTEL_METRIC_DOMAIN_QUEUE => Some(MetricDomain::Queue),
        OTEL_METRIC_DOMAIN_RETRY => Some(MetricDomain::Retry),
        OTEL_METRIC_DOMAIN_COMMIT => Some(MetricDomain::Commit),
        _ => None,
    }
}

/// Decode C-ABI `log_routing` (`0=EffectLogsOnly, 1=NativeEventsAsLogs`).
#[must_use]
pub const fn decode_log_routing(code: u8) -> Option<LogRouting> {
    match code {
        OTEL_LOG_ROUTING_EFFECT_LOGS_ONLY => Some(LogRouting::EffectLogsOnly),
        OTEL_LOG_ROUTING_NATIVE_EVENTS_AS_LOGS => Some(LogRouting::NativeEventsAsLogs),
        _ => None,
    }
}

/// Decode C-ABI `temporality` (`0=Cumulative, 1=Delta, 2=LowMemory`).
#[must_use]
pub const fn decode_temporality(code: u8) -> Option<Temporality> {
    match code {
        OTEL_TEMPORALITY_CUMULATIVE => Some(Temporality::Cumulative),
        OTEL_TEMPORALITY_DELTA => Some(Temporality::Delta),
        OTEL_TEMPORALITY_LOW_MEMORY => Some(Temporality::LowMemory),
        _ => None,
    }
}

/// Narrow a `usize` telemetry counter into a fixed-width `u32` ABI report field without panicking.
#[must_use]
pub fn saturating_u32(value: usize) -> u32 {
    u32::try_from(value).unwrap_or(u32::MAX)
}

const _: () = {
    let w = size_of::<usize>();
    assert!(size_of::<COtelCapacity>() == 33 * w);
    assert!(align_of::<COtelCapacity>() == align_of::<usize>());
    assert!(offset_of!(COtelCapacity, spans) == 0);
    assert!(offset_of!(COtelCapacity, controls_frames) == 20 * w);
    assert!(offset_of!(COtelCapacity, diagnostic_entries) == 21 * w);
    assert!(offset_of!(COtelCapacity, diagnostic_message_bytes) == 22 * w);
    assert!(offset_of!(COtelCapacity, diagnostic_snapshots) == 23 * w);
    assert!(offset_of!(COtelCapacity, lifecycle_additional_observers) == 24 * w);
    assert!(offset_of!(COtelCapacity, shutdown_workers) == 25 * w);
    assert!(offset_of!(COtelCapacity, shutdown_panic_bytes) == 26 * w);
    assert!(offset_of!(COtelCapacity, shutdown_worker_stack_bytes) == 27 * w);
    assert!(offset_of!(COtelCapacity, parker_slots) == 28 * w);
    assert!(offset_of!(COtelCapacity, run_frame_size) == 29 * w);
    assert!(offset_of!(COtelCapacity, blocking_queue_capacity) == 30 * w);
    assert!(offset_of!(COtelCapacity, blocking_workers) == 31 * w);
    assert!(offset_of!(COtelCapacity, context_slots) == 32 * w);

    assert!(size_of::<COtelExportLimits>() == 72 + 10 * w);
    assert!(align_of::<COtelExportLimits>() == align_of::<u64>());
    assert!(offset_of!(COtelExportLimits, trace_interval_ms) == 0);
    assert!(offset_of!(COtelExportLimits, log_interval_ms) == 8);
    assert!(offset_of!(COtelExportLimits, metric_interval_ms) == 16);
    assert!(offset_of!(COtelExportLimits, shutdown_budget_ms) == 24);
    assert!(offset_of!(COtelExportLimits, max_export_timeout_ms) == 32);
    assert!(offset_of!(COtelExportLimits, native_access) == 40);
    assert!(offset_of!(COtelExportLimits, max_concurrent_exports) == 40 + 9 * w);
    assert!(offset_of!(COtelExportLimits, max_events_per_span) == 40 + 10 * w);
    assert!(offset_of!(COtelExportLimits, log_nesting) == 64 + 10 * w);
    assert!(offset_of!(COtelExportLimits, temporality) == 65 + 10 * w);
    assert!(offset_of!(COtelExportLimits, log_routing) == 66 + 10 * w);
    assert!(offset_of!(COtelExportLimits, flush_before_shutdown) == 67 + 10 * w);
    assert!(offset_of!(COtelExportLimits, provider_mode) == 68 + 10 * w);
    assert!(offset_of!(COtelExportLimits, span_level) == 69 + 10 * w);
    assert!(offset_of!(COtelExportLimits, pad0) == 70 + 10 * w);
    assert!(offset_of!(COtelExportLimits, pad1) == 71 + 10 * w);

    assert!(size_of::<COtelDemand>() == size_of::<[usize; 8]>());
    assert!(align_of::<COtelDemand>() == align_of::<usize>());
    assert!(size_of::<COtelSegmentBudget>() == size_of::<[usize; 8]>());
    assert!(align_of::<COtelSegmentBudget>() == align_of::<usize>());
    assert!(size_of::<COtelMemoryReport>() == 5 * w + 6 * size_of::<MojoRegionUsage>());
    assert!(align_of::<COtelMemoryReport>() == align_of::<usize>());
    assert!(size_of::<COtelLifecycleReport>() == 32);
    assert!(align_of::<COtelLifecycleReport>() == 4);
    assert!(size_of::<COtelSpanContext>() == 32);
    assert!(align_of::<COtelSpanContext>() == 4);
    assert!(size_of::<COtelInMemoryStats>() == 88);
    assert!(align_of::<COtelInMemoryStats>() == 8);
    assert!(size_of::<COtelExportStats>() == 96);
    assert!(align_of::<COtelExportStats>() == 8);
    assert!(size_of::<COtelAsgiStats>() == 72);
    assert!(align_of::<COtelAsgiStats>() == 8);
};
