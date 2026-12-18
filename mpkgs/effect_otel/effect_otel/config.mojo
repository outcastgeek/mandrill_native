"""Caller-explicit OpenTelemetry capacities, export limits, and dedicated segment budgets.

ZERO library-chosen default memory budgets exist in this module: every bound is explicitly
supplied by the consumer executable and validated at compile time (`StaticOtelCapacity`,
`StaticBatchLimits`) or runtime (`validate()`).
"""

from std.ffi import c_size_t
from std.sys import size_of
from effect.core.capture import UnsafeAuditedCapture
from .errors import OtelError

# Provider backend modes
comptime OTEL_PROVIDER_NOOP = UInt8(0)
comptime OTEL_PROVIDER_IN_MEMORY = UInt8(1)
comptime OTEL_PROVIDER_PREPARED_EXPORT = UInt8(2)
comptime OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE = UInt8(3)

# Native span kinds matching `opentelemetry::trace::SpanKind`
comptime OTEL_SPAN_INTERNAL = UInt8(0)
comptime OTEL_SPAN_SERVER = UInt8(1)
comptime OTEL_SPAN_CLIENT = UInt8(2)
comptime OTEL_SPAN_PRODUCER = UInt8(3)
comptime OTEL_SPAN_CONSUMER = UInt8(4)

# Native span severity levels matching `effect_otel_bridge::abi::OTEL_SPAN_LEVEL_*`
# (`0` is rejected — ZERO hidden default span level).
comptime OTEL_SPAN_LEVEL_TRACE = UInt8(1)
comptime OTEL_SPAN_LEVEL_DEBUG = UInt8(2)
comptime OTEL_SPAN_LEVEL_INFO = UInt8(3)
comptime OTEL_SPAN_LEVEL_WARN = UInt8(4)
comptime OTEL_SPAN_LEVEL_ERROR = UInt8(5)

# Native span status codes matching `opentelemetry::trace::Status`
comptime OTEL_STATUS_UNSET = UInt8(0)
comptime OTEL_STATUS_OK = UInt8(1)
comptime OTEL_STATUS_ERROR = UInt8(2)

# Native log routing policies matching `effect_otel::LogRouting`
comptime OTEL_LOG_ROUTING_EFFECT_ONLY = UInt8(0)
comptime OTEL_LOG_ROUTING_NATIVE_EVENTS = UInt8(1)

# Metric aggregation temporality matching `opentelemetry_sdk::metrics::Temporality`
comptime OTEL_TEMPORALITY_CUMULATIVE = UInt8(0)
comptime OTEL_TEMPORALITY_DELTA = UInt8(1)
comptime OTEL_TEMPORALITY_LOW_MEMORY = UInt8(2)

# Signal identifiers used in ordered lifecycle flush/shutdown reports
comptime OTEL_SIGNAL_NONE = UInt8(0)
comptime OTEL_SIGNAL_TRACES = UInt8(1)
comptime OTEL_SIGNAL_METRICS = UInt8(2)
comptime OTEL_SIGNAL_LOGS = UInt8(3)

# Lifecycle phase identifiers
comptime OTEL_PHASE_NONE = UInt8(0)
comptime OTEL_PHASE_ACQUIRE = UInt8(1)
comptime OTEL_PHASE_FLUSH = UInt8(2)
comptime OTEL_PHASE_SHUTDOWN = UInt8(3)

# Lifecycle failure cause identifiers matching `effect_otel_bridge::abi::OTEL_CAUSE_*`
comptime OTEL_CAUSE_NONE = UInt8(0)
comptime OTEL_CAUSE_SDK = UInt8(1)
comptime OTEL_CAUSE_NATIVE = UInt8(2)
comptime OTEL_CAUSE_BUDGET_EXPIRED = UInt8(3)
comptime OTEL_CAUSE_REFUSAL = UInt8(4)


enum ExportOutcome(
    Equatable,
    TrivialRegisterPassable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed Mojo 1.3 export / lifecycle settlement outcome mirroring `effect_otel_bridge::abi`."""

    case succeeded
    case sdk_error
    case native_defect
    case budget_expired
    case refused
    case provider_closed
    case failed

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_wire(self) -> UInt8:
        match self:
            case .succeeded:
                return UInt8(0)
            case .sdk_error:
                return OTEL_CAUSE_SDK
            case .native_defect:
                return OTEL_CAUSE_NATIVE
            case .budget_expired:
                return OTEL_CAUSE_BUDGET_EXPIRED
            case .refused:
                return OTEL_CAUSE_REFUSAL
            case .provider_closed:
                return UInt8(5)
            case .failed:
                return UInt8(6)

    @staticmethod
    def from_wire(code: UInt8) -> Optional[Self]:
        match code:
            case 0:
                return Self.succeeded
            case == OTEL_CAUSE_SDK:
                return Self.sdk_error
            case == OTEL_CAUSE_NATIVE:
                return Self.native_defect
            case == OTEL_CAUSE_BUDGET_EXPIRED:
                return Self.budget_expired
            case == OTEL_CAUSE_REFUSAL:
                return Self.refused
            case 5:
                return Self.provider_closed
            case 6:
                return Self.failed
            case _:
                return None

    def is_ok(self) -> Bool:
        match self:
            case .succeeded:
                return True
            case .sdk_error | .native_defect | .budget_expired | .refused | .provider_closed | .failed:
                return False

    def __eq__(self, other: Self) -> Bool:
        return self.to_wire() == other.to_wire()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .succeeded:
                writer.write("ExportOutcome.succeeded")
            case .sdk_error:
                writer.write("ExportOutcome.sdk_error")
            case .native_defect:
                writer.write("ExportOutcome.native_defect")
            case .budget_expired:
                writer.write("ExportOutcome.budget_expired")
            case .refused:
                writer.write("ExportOutcome.refused")
            case .provider_closed:
                writer.write("ExportOutcome.provider_closed")
            case .failed:
                writer.write("ExportOutcome.failed")

# Packed typed attribute value tags
comptime OTEL_ATTR_BOOL = UInt8(0)
comptime OTEL_ATTR_I64 = UInt8(1)
comptime OTEL_ATTR_F64 = UInt8(2)
comptime OTEL_ATTR_STRING = UInt8(3)

# W3C Trace Context and C-ABI wire layout constants matching `effect_otel_bridge::abi` / `demand`
comptime OTEL_TRACE_ID_BYTES = 16
comptime OTEL_SPAN_ID_BYTES = 8
comptime OTEL_ORDER_SLOTS = 4
comptime OTEL_MIN_ANNOTATION_PAIR_BYTES = 2 * size_of[c_size_t]()
# Exact minimum `controls_frames` required to bootstrap standalone `OtelBackend` + framed close:
# 3 permanent (`PreparedSignals` + `Spans::Prepared` + `tracer`) + 2 transient for framed close.
comptime OTEL_MIN_CONTROL_FRAMES = 5
# Exact minimum `controls_frames` when installing `OtelAsgiHook`:
# 3 permanent standalone + 1 `OtelAsgiObserverState` + 1 `RequestHooks::new_prepared`
# + 8 transient frames for 1 concurrent framed `around_selection` / `on_exit` request.
comptime OTEL_ASGI_MIN_CONTROL_FRAMES = 13


@fieldwise_init
struct OtelBatchLimits(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Caller-explicit finite batch processor limits matching `PreparedBatchLimits`.
    """

    var queue: Int
    var batch: Int
    var record_bytes: Int
    var interval_ms: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def validate(self) raises OtelError:
        if (
            self.queue <= 0
            or self.batch <= 0
            or self.batch > self.queue
            or self.record_bytes <= 0
            or self.interval_ms == UInt64(0)
        ):
            raise OtelError.from_status(OtelError.ExportConfigBatch)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.queue == other.queue
            and self.batch == other.batch
            and self.record_bytes == other.record_bytes
            and self.interval_ms == other.interval_ms
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "OtelBatchLimits(queue=",
            self.queue,
            ", batch=",
            self.batch,
            ", record_bytes=",
            self.record_bytes,
            ", interval_ms=",
            self.interval_ms,
            ")",
        )


struct StaticBatchLimits[
    queue: Int,
    batch: Int,
    record_bytes: Int,
    interval_ms: Int,
](Copyable, ImplicitlyCopyable, Movable):
    """Compile-time validated `PreparedBatchLimits` specification (Pit of Success).
    """

    comptime Queue = Self.queue
    comptime Batch = Self.batch
    comptime RecordBytes = Self.record_bytes
    comptime IntervalMs = Self.interval_ms

    def __init__(out self):
        comptime assert Self.queue > 0, "StaticBatchLimits requires queue > 0"
        comptime assert Self.batch > 0, "StaticBatchLimits requires batch > 0"
        comptime assert (
            Self.batch <= Self.queue
        ), "StaticBatchLimits requires batch <= queue"
        comptime assert (
            Self.record_bytes > 0
        ), "StaticBatchLimits requires record_bytes > 0"
        comptime assert (
            Self.interval_ms > 0
        ), "StaticBatchLimits requires interval_ms > 0"

    def to_limits(self) -> OtelBatchLimits:
        return OtelBatchLimits(
            Self.queue,
            Self.batch,
            Self.record_bytes,
            UInt64(Self.interval_ms),
        )


@fieldwise_init
struct OtelCapacity(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Caller-explicit physical capacities across all 6 `Region[OtelSeg]` partitions.
    """

    var spans: Int
    var name_bytes: Int
    var annotations: Int
    var annotation_bytes: Int
    var signal_records: Int
    var signal_record_bytes: Int
    var event_name_bytes: Int
    var signal_attributes: Int
    var signal_links: Int
    var metric_descriptors: Int
    var metric_series_per_descriptor: Int
    var metric_drafts: Int
    var metric_labels_per_series: Int
    var metric_label_bytes_per_series: Int
    var propagation_carriers: Int
    var propagation_fields: Int
    var propagation_values: Int
    var propagation_bytes: Int
    var export_batches: Int
    var export_bytes_per_batch: Int
    var controls_frames: Int
    var diagnostic_entries: Int
    var diagnostic_message_bytes: Int
    var diagnostic_snapshots: Int
    var lifecycle_additional_observers: Int
    var shutdown_workers: Int
    var shutdown_panic_bytes: Int
    var shutdown_worker_stack_bytes: Int
    var parker_slots: Int
    var run_frame_size: Int
    var blocking_queue_capacity: Int
    var blocking_workers: Int
    var context_slots: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def validate(self) raises OtelError:
        if (
            self.spans <= 0
            or self.name_bytes <= 0
            or self.annotations < 0
            or self.annotation_bytes < 0
            or (
                self.annotations > 0
                and self.annotation_bytes < OTEL_MIN_ANNOTATION_PAIR_BYTES
            )
            or self.signal_records <= 0
            or self.signal_record_bytes <= 0
            or self.event_name_bytes <= 0
            or self.signal_attributes < 0
            or self.signal_links < 0
            or self.metric_descriptors <= 0
            or self.metric_series_per_descriptor <= 0
            or self.metric_drafts <= 0
            or self.metric_labels_per_series <= 0
            or self.metric_label_bytes_per_series <= 0
            or self.propagation_carriers <= 0
            or self.propagation_fields <= 0
            or self.propagation_values <= 0
            or self.propagation_bytes <= 0
            or self.export_batches <= 0
            or self.export_bytes_per_batch <= 0
            or self.controls_frames < OTEL_MIN_CONTROL_FRAMES
            or self.diagnostic_entries <= 0
            or self.diagnostic_message_bytes <= 0
            or self.diagnostic_snapshots <= 0
            or self.lifecycle_additional_observers < 0
            or self.shutdown_workers <= 0
            or self.shutdown_panic_bytes <= 0
            or self.shutdown_worker_stack_bytes <= 0
            or self.parker_slots <= 0
            or self.run_frame_size <= 0
            or self.blocking_queue_capacity <= 0
            or self.blocking_workers <= 0
            or self.context_slots <= 0
        ):
            raise OtelError.invalid()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.spans == other.spans
            and self.name_bytes == other.name_bytes
            and self.annotations == other.annotations
            and self.annotation_bytes == other.annotation_bytes
            and self.signal_records == other.signal_records
            and self.signal_record_bytes == other.signal_record_bytes
            and self.event_name_bytes == other.event_name_bytes
            and self.signal_attributes == other.signal_attributes
            and self.signal_links == other.signal_links
            and self.metric_descriptors == other.metric_descriptors
            and self.metric_series_per_descriptor
            == other.metric_series_per_descriptor
            and self.metric_drafts == other.metric_drafts
            and self.metric_labels_per_series == other.metric_labels_per_series
            and self.metric_label_bytes_per_series
            == other.metric_label_bytes_per_series
            and self.propagation_carriers == other.propagation_carriers
            and self.propagation_fields == other.propagation_fields
            and self.propagation_values == other.propagation_values
            and self.propagation_bytes == other.propagation_bytes
            and self.export_batches == other.export_batches
            and self.export_bytes_per_batch == other.export_bytes_per_batch
            and self.controls_frames == other.controls_frames
            and self.diagnostic_entries == other.diagnostic_entries
            and self.diagnostic_message_bytes == other.diagnostic_message_bytes
            and self.diagnostic_snapshots == other.diagnostic_snapshots
            and self.lifecycle_additional_observers
            == other.lifecycle_additional_observers
            and self.shutdown_workers == other.shutdown_workers
            and self.shutdown_panic_bytes == other.shutdown_panic_bytes
            and self.shutdown_worker_stack_bytes
            == other.shutdown_worker_stack_bytes
            and self.parker_slots == other.parker_slots
            and self.run_frame_size == other.run_frame_size
            and self.blocking_queue_capacity == other.blocking_queue_capacity
            and self.blocking_workers == other.blocking_workers
            and self.context_slots == other.context_slots
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "OtelCapacity(spans=",
            self.spans,
            ", metrics=",
            self.metric_descriptors,
            ", carriers=",
            self.propagation_carriers,
            ", export_batches=",
            self.export_batches,
            ", shutdown_workers=",
            self.shutdown_workers,
            ", context_slots=",
            self.context_slots,
            ")",
        )


struct StaticOtelCapacity[
    spans: Int,
    name_bytes: Int,
    annotations: Int,
    annotation_bytes: Int,
    signal_records: Int,
    signal_record_bytes: Int,
    event_name_bytes: Int,
    signal_attributes: Int,
    signal_links: Int,
    metric_descriptors: Int,
    metric_series_per_descriptor: Int,
    metric_drafts: Int,
    metric_labels_per_series: Int,
    metric_label_bytes_per_series: Int,
    propagation_carriers: Int,
    propagation_fields: Int,
    propagation_values: Int,
    propagation_bytes: Int,
    export_batches: Int,
    export_bytes_per_batch: Int,
    controls_frames: Int,
    diagnostic_entries: Int,
    diagnostic_message_bytes: Int,
    diagnostic_snapshots: Int,
    lifecycle_additional_observers: Int,
    shutdown_workers: Int,
    shutdown_panic_bytes: Int,
    shutdown_worker_stack_bytes: Int,
    parker_slots: Int,
    run_frame_size: Int,
    blocking_queue_capacity: Int,
    blocking_workers: Int,
    context_slots: Int,
](Copyable, ImplicitlyCopyable, Movable):
    """Compile-time validated OpenTelemetry capacity specification."""

    def __init__(out self):
        comptime assert Self.spans > 0, "StaticOtelCapacity requires spans > 0"
        comptime assert (
            Self.name_bytes > 0
        ), "StaticOtelCapacity requires name_bytes > 0"
        comptime assert (
            Self.annotations >= 0
        ), "StaticOtelCapacity requires annotations >= 0"
        comptime assert (
            Self.annotation_bytes >= 0
        ), "StaticOtelCapacity requires annotation_bytes >= 0"
        comptime assert (
            Self.annotations == 0
            or Self.annotation_bytes >= OTEL_MIN_ANNOTATION_PAIR_BYTES
        ), (
            "StaticOtelCapacity with annotations > 0 requires annotation_bytes"
            " >= 2 * sizeof(usize)"
        )
        comptime assert (
            Self.signal_records > 0
        ), "StaticOtelCapacity requires signal_records > 0"
        comptime assert (
            Self.signal_record_bytes > 0
        ), "StaticOtelCapacity requires signal_record_bytes > 0"
        comptime assert (
            Self.event_name_bytes > 0
        ), "StaticOtelCapacity requires event_name_bytes > 0"
        comptime assert (
            Self.signal_attributes >= 0 and Self.signal_links >= 0
        ), "StaticOtelCapacity requires non-negative attributes and links"
        comptime assert (
            Self.metric_descriptors > 0
            and Self.metric_series_per_descriptor > 0
            and Self.metric_drafts > 0
            and Self.metric_labels_per_series > 0
            and Self.metric_label_bytes_per_series > 0
        ), "StaticOtelCapacity requires positive metric bounds"
        comptime assert (
            Self.propagation_carriers > 0
            and Self.propagation_fields > 0
            and Self.propagation_values > 0
            and Self.propagation_bytes > 0
        ), "StaticOtelCapacity requires positive propagation carrier bounds"
        comptime assert (
            Self.export_batches > 0 and Self.export_bytes_per_batch > 0
        ), "StaticOtelCapacity requires positive export buffer bounds"
        comptime assert Self.controls_frames >= OTEL_MIN_CONTROL_FRAMES, (
            "StaticOtelCapacity requires controls_frames >="
            " OTEL_MIN_CONTROL_FRAMES"
        )
        comptime assert (
            Self.diagnostic_entries > 0
            and Self.diagnostic_message_bytes > 0
            and Self.diagnostic_snapshots > 0
        ), (
            "StaticOtelCapacity requires positive diagnostic_entries,"
            " diagnostic_message_bytes, and diagnostic_snapshots"
        )
        comptime assert Self.lifecycle_additional_observers >= 0, (
            "StaticOtelCapacity requires non-negative"
            " lifecycle_additional_observers"
        )
        comptime assert (
            Self.shutdown_workers > 0
            and Self.shutdown_panic_bytes > 0
            and Self.shutdown_worker_stack_bytes > 0
        ), (
            "StaticOtelCapacity requires shutdown_workers > 0,"
            " shutdown_panic_bytes > 0, and shutdown_worker_stack_bytes > 0"
        )
        comptime assert (
            Self.parker_slots > 0
            and Self.run_frame_size > 0
            and Self.blocking_queue_capacity > 0
            and Self.blocking_workers > 0
            and Self.context_slots > 0
        ), (
            "StaticOtelCapacity requires positive parker_slots, run_frame_size,"
            " blocking_queue_capacity, blocking_workers, and context_slots"
        )

    def to_capacity(self) -> OtelCapacity:
        return OtelCapacity(
            Self.spans,
            Self.name_bytes,
            Self.annotations,
            Self.annotation_bytes,
            Self.signal_records,
            Self.signal_record_bytes,
            Self.event_name_bytes,
            Self.signal_attributes,
            Self.signal_links,
            Self.metric_descriptors,
            Self.metric_series_per_descriptor,
            Self.metric_drafts,
            Self.metric_labels_per_series,
            Self.metric_label_bytes_per_series,
            Self.propagation_carriers,
            Self.propagation_fields,
            Self.propagation_values,
            Self.propagation_bytes,
            Self.export_batches,
            Self.export_bytes_per_batch,
            Self.controls_frames,
            Self.diagnostic_entries,
            Self.diagnostic_message_bytes,
            Self.diagnostic_snapshots,
            Self.lifecycle_additional_observers,
            Self.shutdown_workers,
            Self.shutdown_panic_bytes,
            Self.shutdown_worker_stack_bytes,
            Self.parker_slots,
            Self.run_frame_size,
            Self.blocking_queue_capacity,
            Self.blocking_workers,
            Self.context_slots,
        )


@fieldwise_init
struct OtelExportLimits(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Caller-explicit SDK processor, reader, span-limit, and shutdown configuration.
    """

    var native_access: Int
    var traces: OtelBatchLimits
    var logs: OtelBatchLimits
    var log_nesting: UInt8
    var metric_series_limit: Int
    var metrics_per_export: Int
    var metric_interval_ms: UInt64
    var temporality: UInt8
    var log_routing: UInt8
    var shutdown_budget_ms: UInt64
    var max_export_timeout_ms: UInt64
    var max_concurrent_exports: Int
    var flush_before_shutdown: Bool
    var provider_mode: UInt8
    var span_level: UInt8
    var max_events_per_span: UInt32
    var max_attributes_per_span: UInt32
    var max_links_per_span: UInt32
    var max_attributes_per_event: UInt32
    var max_attributes_per_link: UInt32

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def validate(self) raises OtelError:
        if self.native_access <= 0 or self.shutdown_budget_ms == UInt64(0):
            raise OtelError.config()
        self.traces.validate()
        self.logs.validate()
        if (
            self.max_export_timeout_ms == UInt64(0)
            or self.max_concurrent_exports <= 0
        ):
            raise OtelError.from_status(OtelError.ExportConfigBatch)
        if (
            self.metric_series_limit <= 0
            or self.metrics_per_export <= 0
            or self.metric_interval_ms == UInt64(0)
        ):
            raise OtelError.from_status(OtelError.ExportConfigMetrics)
        if self.temporality > OTEL_TEMPORALITY_LOW_MEMORY:
            raise OtelError.from_status(OtelError.ExportConfigMetrics)
        if self.log_routing > OTEL_LOG_ROUTING_NATIVE_EVENTS:
            raise OtelError.config()
        if self.provider_mode > OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE:
            raise OtelError.config()
        if (
            self.span_level < OTEL_SPAN_LEVEL_TRACE
            or self.span_level > OTEL_SPAN_LEVEL_ERROR
        ):
            raise OtelError.config()
        if (
            self.max_events_per_span == UInt32(0)
            or self.max_attributes_per_span == UInt32(0)
            or self.max_links_per_span == UInt32(0)
            or self.max_attributes_per_event == UInt32(0)
            or self.max_attributes_per_link == UInt32(0)
        ):
            raise OtelError.config()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.native_access == other.native_access
            and self.traces == other.traces
            and self.logs == other.logs
            and self.log_nesting == other.log_nesting
            and self.metric_series_limit == other.metric_series_limit
            and self.metrics_per_export == other.metrics_per_export
            and self.metric_interval_ms == other.metric_interval_ms
            and self.temporality == other.temporality
            and self.log_routing == other.log_routing
            and self.shutdown_budget_ms == other.shutdown_budget_ms
            and self.max_export_timeout_ms == other.max_export_timeout_ms
            and self.max_concurrent_exports == other.max_concurrent_exports
            and self.flush_before_shutdown == other.flush_before_shutdown
            and self.provider_mode == other.provider_mode
            and self.span_level == other.span_level
            and self.max_events_per_span == other.max_events_per_span
            and self.max_attributes_per_span == other.max_attributes_per_span
            and self.max_links_per_span == other.max_links_per_span
            and self.max_attributes_per_event == other.max_attributes_per_event
            and self.max_attributes_per_link == other.max_attributes_per_link
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "OtelExportLimits(mode=",
            self.provider_mode,
            ", span_level=",
            Int(self.span_level),
            ", native_access=",
            self.native_access,
            ", shutdown_ms=",
            self.shutdown_budget_ms,
            ", max_export_timeout_ms=",
            self.max_export_timeout_ms,
            ", max_concurrent_exports=",
            self.max_concurrent_exports,
            ")",
        )


@fieldwise_init
struct OtelSegmentBudget(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Consumer-assigned dedicated `Region[OtelSeg]` budget split into 6 disjoint partitions.
    """

    var total_segment_bytes: Int
    var alignment: Int
    var signals_bytes: Int
    var metrics_bytes: Int
    var carriers_bytes: Int
    var export_bytes: Int
    var lifecycle_bytes: Int
    var shutdown_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def sub_partition_sum(self) -> Int:
        return (
            self.signals_bytes
            + self.metrics_bytes
            + self.carriers_bytes
            + self.export_bytes
            + self.lifecycle_bytes
            + self.shutdown_bytes
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.total_segment_bytes == other.total_segment_bytes
            and self.alignment == other.alignment
            and self.signals_bytes == other.signals_bytes
            and self.metrics_bytes == other.metrics_bytes
            and self.carriers_bytes == other.carriers_bytes
            and self.export_bytes == other.export_bytes
            and self.lifecycle_bytes == other.lifecycle_bytes
            and self.shutdown_bytes == other.shutdown_bytes
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "OtelSegmentBudget(total=",
            self.total_segment_bytes,
            ", align=",
            self.alignment,
            ", signals=",
            self.signals_bytes,
            ", metrics=",
            self.metrics_bytes,
            ", carriers=",
            self.carriers_bytes,
            ", export=",
            self.export_bytes,
            ", lifecycle=",
            self.lifecycle_bytes,
            ", shutdown=",
            self.shutdown_bytes,
            ")",
        )
