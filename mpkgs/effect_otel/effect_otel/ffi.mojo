"""C-ABI structs, comptime layout locks, and thin `external_call` bindings for `effect_otel`.

Every struct mirrors `mpkgs/effect_otel/include/effect_otel_bridge.h` and
`mpkgs/effect_otel/rust/src/abi.rs` 1-for-1. `assert_otel_c_abi_layouts()` enforces
exact size and alignment at compile time so ABI drift cannot compile.
"""

from std.collections import Array
from std.ffi import c_size_t, external_call
from std.sys import align_of, size_of
from .config import (
    ExportOutcome,
    OTEL_CAUSE_BUDGET_EXPIRED,
    OTEL_CAUSE_NATIVE,
    OTEL_CAUSE_REFUSAL,
    OTEL_CAUSE_SDK,
    OTEL_ORDER_SLOTS,
    OTEL_SPAN_ID_BYTES,
    OTEL_SPAN_LEVEL_DEBUG,
    OTEL_SPAN_LEVEL_ERROR,
    OTEL_SPAN_LEVEL_INFO,
    OTEL_SPAN_LEVEL_TRACE,
    OTEL_SPAN_LEVEL_WARN,
    OTEL_TRACE_ID_BYTES,
    OtelCapacity,
    OtelExportLimits,
    OtelSegmentBudget,
)

# Comptime demand bridge selector matching `crates/mandrill_comptime/src/demand.rs::BRIDGE_OTEL`.
comptime BRIDGE_ID_OTEL = UInt64(3)

# Status codes matching `BridgeStatus` + `effect_otel_bridge::abi`
comptime OTEL_OK = Int32(0)
comptime OTEL_ERR_INVALID = Int32(2)
comptime OTEL_ERR_MEMORY_NO_SLOT = Int32(3)
comptime OTEL_ERR_MEMORY_TOO_LARGE = Int32(4)
comptime OTEL_ERR_MEMORY_BUDGET = Int32(5)
comptime OTEL_ERR_MEMORY_CLOSED = Int32(6)
comptime OTEL_ERR_MEMORY_BUSY = Int32(7)
comptime OTEL_ERR_DEFECT = Int32(12)
comptime OTEL_ERR_CONFIG = Int32(13)
comptime OTEL_ERR_PROVIDER_CLOSED = Int32(100)
comptime OTEL_ERR_NO_ACTIVE_SPAN = Int32(101)
comptime OTEL_ERR_BUFFER_TOO_SMALL = Int32(114)

# C function pointer aliases (thin C ABI)
comptime COtelAllocFn = def(
    c_size_t, c_size_t, c_size_t, Pointer[Int32, MutUnsafeUntrackedOrigin]
) abi(.c) thin -> c_size_t
comptime COtelDeallocFn = def(
    c_size_t, c_size_t, c_size_t, c_size_t
) abi(.c) thin -> None
comptime COtelDropCtxFn = def(c_size_t) abi(.c) thin -> None


@fieldwise_init
struct COtelSlice[
    mut: Bool = False, //, origin: Origin[mut=mut] = ImmUnsafeUntrackedOrigin
](Copyable, ImplicitlyCopyable, Movable):
    """Origin-tracked C byte slice so `-O3` DSE preserves pointed-to writes."""

    var data: Optional[Pointer[UInt8, Self.origin]]
    var len: c_size_t

    @staticmethod
    def empty() -> COtelSlice[ImmStaticOrigin]:
        return COtelSlice[ImmStaticOrigin](None, c_size_t(0))

    @staticmethod
    def from_span[
        span_mut: Bool, //, span_origin: Origin[mut=span_mut]
    ](span: Span[mut=span_mut, UInt8, span_origin]) -> COtelSlice[span_origin]:
        if len(span) == 0:
            return COtelSlice[span_origin](None, c_size_t(0))
        return COtelSlice[span_origin](span.unsafe_ptr(), c_size_t(len(span)))

    @staticmethod
    def from_static(text: StaticString) -> COtelSlice[ImmStaticOrigin]:
        var b = text.as_bytes()
        if len(b) == 0:
            return COtelSlice[ImmStaticOrigin](None, c_size_t(0))
        return COtelSlice[ImmStaticOrigin](
            Pointer[UInt8, ImmStaticOrigin](
                unsafe_from_address=Int(b.unsafe_ptr())
            ),
            c_size_t(len(b)),
        )


@fieldwise_init
struct COtelAllocatorVTable(Copyable, ImplicitlyCopyable, Movable):
    var ctx: c_size_t
    var allocate: COtelAllocFn
    var deallocate: COtelDeallocFn
    var drop_ctx: COtelDropCtxFn


@fieldwise_init
struct COtelRegionUsage(Copyable, ImplicitlyCopyable, Movable):
    var capacity_bytes: c_size_t
    var active_bytes: c_size_t
    var peak_bytes: c_size_t
    var refusals: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(c_size_t(0), c_size_t(0), c_size_t(0), c_size_t(0))


@fieldwise_init
struct COtelCapacity(Copyable, ImplicitlyCopyable, Movable):
    var spans: c_size_t
    var name_bytes: c_size_t
    var annotations: c_size_t
    var annotation_bytes: c_size_t
    var signal_records: c_size_t
    var signal_record_bytes: c_size_t
    var event_name_bytes: c_size_t
    var signal_attributes: c_size_t
    var signal_links: c_size_t
    var metric_descriptors: c_size_t
    var metric_series_per_descriptor: c_size_t
    var metric_drafts: c_size_t
    var metric_labels_per_series: c_size_t
    var metric_label_bytes_per_series: c_size_t
    var propagation_carriers: c_size_t
    var propagation_fields: c_size_t
    var propagation_values: c_size_t
    var propagation_bytes: c_size_t
    var export_batches: c_size_t
    var export_bytes_per_batch: c_size_t
    var controls_frames: c_size_t
    var diagnostic_entries: c_size_t
    var diagnostic_message_bytes: c_size_t
    var diagnostic_snapshots: c_size_t
    var lifecycle_additional_observers: c_size_t
    var shutdown_workers: c_size_t
    var shutdown_panic_bytes: c_size_t
    var shutdown_worker_stack_bytes: c_size_t
    var parker_slots: c_size_t
    var run_frame_size: c_size_t
    var blocking_queue_capacity: c_size_t
    var blocking_workers: c_size_t
    var context_slots: c_size_t

    @staticmethod
    def from_config(cap: OtelCapacity) -> Self:
        return Self(
            c_size_t(cap.spans),
            c_size_t(cap.name_bytes),
            c_size_t(cap.annotations),
            c_size_t(cap.annotation_bytes),
            c_size_t(cap.signal_records),
            c_size_t(cap.signal_record_bytes),
            c_size_t(cap.event_name_bytes),
            c_size_t(cap.signal_attributes),
            c_size_t(cap.signal_links),
            c_size_t(cap.metric_descriptors),
            c_size_t(cap.metric_series_per_descriptor),
            c_size_t(cap.metric_drafts),
            c_size_t(cap.metric_labels_per_series),
            c_size_t(cap.metric_label_bytes_per_series),
            c_size_t(cap.propagation_carriers),
            c_size_t(cap.propagation_fields),
            c_size_t(cap.propagation_values),
            c_size_t(cap.propagation_bytes),
            c_size_t(cap.export_batches),
            c_size_t(cap.export_bytes_per_batch),
            c_size_t(cap.controls_frames),
            c_size_t(cap.diagnostic_entries),
            c_size_t(cap.diagnostic_message_bytes),
            c_size_t(cap.diagnostic_snapshots),
            c_size_t(cap.lifecycle_additional_observers),
            c_size_t(cap.shutdown_workers),
            c_size_t(cap.shutdown_panic_bytes),
            c_size_t(cap.shutdown_worker_stack_bytes),
            c_size_t(cap.parker_slots),
            c_size_t(cap.run_frame_size),
            c_size_t(cap.blocking_queue_capacity),
            c_size_t(cap.blocking_workers),
            c_size_t(cap.context_slots),
        )


@fieldwise_init
struct COtelExportLimits(Copyable, ImplicitlyCopyable, Movable):
    var trace_interval_ms: UInt64
    var log_interval_ms: UInt64
    var metric_interval_ms: UInt64
    var shutdown_budget_ms: UInt64
    var max_export_timeout_ms: UInt64
    var native_access: c_size_t
    var trace_queue: c_size_t
    var trace_batch: c_size_t
    var trace_record_bytes: c_size_t
    var log_queue: c_size_t
    var log_batch: c_size_t
    var log_record_bytes: c_size_t
    var metric_series_limit: c_size_t
    var metrics_per_export: c_size_t
    var max_concurrent_exports: c_size_t
    var max_events_per_span: UInt32
    var max_attributes_per_span: UInt32
    var max_links_per_span: UInt32
    var max_attributes_per_event: UInt32
    var max_attributes_per_link: UInt32
    var reserved_u32: UInt32
    var log_nesting: UInt8
    var temporality: UInt8
    var log_routing: UInt8
    var flush_before_shutdown: UInt8
    var provider_mode: UInt8
    var span_level: UInt8
    var pad0: UInt8
    var pad1: UInt8

    @staticmethod
    def from_config(lim: OtelExportLimits) -> Self:
        return Self(
            lim.traces.interval_ms,
            lim.logs.interval_ms,
            lim.metric_interval_ms,
            lim.shutdown_budget_ms,
            lim.max_export_timeout_ms,
            c_size_t(lim.native_access),
            c_size_t(lim.traces.queue),
            c_size_t(lim.traces.batch),
            c_size_t(lim.traces.record_bytes),
            c_size_t(lim.logs.queue),
            c_size_t(lim.logs.batch),
            c_size_t(lim.logs.record_bytes),
            c_size_t(lim.metric_series_limit),
            c_size_t(lim.metrics_per_export),
            c_size_t(lim.max_concurrent_exports),
            lim.max_events_per_span,
            lim.max_attributes_per_span,
            lim.max_links_per_span,
            lim.max_attributes_per_event,
            lim.max_attributes_per_link,
            UInt32(0),
            lim.log_nesting,
            lim.temporality,
            lim.log_routing,
            UInt8(1) if lim.flush_before_shutdown else UInt8(0),
            lim.provider_mode,
            lim.span_level,
            UInt8(0),
            UInt8(0),
        )


@fieldwise_init
struct COtelDemand(Copyable, ImplicitlyCopyable, Movable):
    var min_total_bytes: c_size_t
    var required_alignment: c_size_t
    var min_signals_bytes: c_size_t
    var min_metrics_bytes: c_size_t
    var min_carriers_bytes: c_size_t
    var min_export_bytes: c_size_t
    var min_lifecycle_bytes: c_size_t
    var min_shutdown_bytes: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
        )


@fieldwise_init
struct COtelSegmentBudget(Copyable, ImplicitlyCopyable, Movable):
    var total_segment_bytes: c_size_t
    var alignment: c_size_t
    var signals_bytes: c_size_t
    var metrics_bytes: c_size_t
    var carriers_bytes: c_size_t
    var export_bytes: c_size_t
    var lifecycle_bytes: c_size_t
    var shutdown_bytes: c_size_t

    @staticmethod
    def from_config(budget: OtelSegmentBudget) -> Self:
        return Self(
            c_size_t(budget.total_segment_bytes),
            c_size_t(budget.alignment),
            c_size_t(budget.signals_bytes),
            c_size_t(budget.metrics_bytes),
            c_size_t(budget.carriers_bytes),
            c_size_t(budget.export_bytes),
            c_size_t(budget.lifecycle_bytes),
            c_size_t(budget.shutdown_bytes),
        )


@fieldwise_init
struct COtelMemoryReport(Copyable, ImplicitlyCopyable, Movable):
    var committed_bytes: c_size_t
    var root_control_bytes: c_size_t
    var partition_storage_bytes: c_size_t
    var signals: COtelRegionUsage
    var metrics: COtelRegionUsage
    var carriers: COtelRegionUsage
    var export_part: COtelRegionUsage
    var lifecycle: COtelRegionUsage
    var shutdown: COtelRegionUsage
    var active_spans: c_size_t
    var active_control_frames: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            COtelRegionUsage.zeroed(),
            COtelRegionUsage.zeroed(),
            COtelRegionUsage.zeroed(),
            COtelRegionUsage.zeroed(),
            COtelRegionUsage.zeroed(),
            COtelRegionUsage.zeroed(),
            c_size_t(0),
            c_size_t(0),
        )


@fieldwise_init
struct COtelLifecycleReport(Copyable, Movable):
    var outcome_code: Int32
    var failure_count: UInt32
    var discarded_failures: UInt32
    var worker_panics: UInt32
    var diagnostic_deliveries: UInt32
    var closed: UInt8
    var first_signal: UInt8
    var first_phase: UInt8
    var first_cause: UInt8
    var flush_order: Array[UInt8, OTEL_ORDER_SLOTS]
    var shutdown_order: Array[UInt8, OTEL_ORDER_SLOTS]

    @staticmethod
    def zeroed() -> Self:
        return Self(
            Int32(0),
            UInt32(0),
            UInt32(0),
            UInt32(0),
            UInt32(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            Array[UInt8, OTEL_ORDER_SLOTS](fill=UInt8(0)),
            Array[UInt8, OTEL_ORDER_SLOTS](fill=UInt8(0)),
        )


@fieldwise_init
struct COtelSpanContext(Copyable, Movable):
    var trace_id: Array[UInt8, OTEL_TRACE_ID_BYTES]
    var span_id: Array[UInt8, OTEL_SPAN_ID_BYTES]
    var trace_flags: UInt8
    var is_remote: UInt8
    var is_valid: UInt8
    var pad: UInt8
    var baggage_count: UInt32

    @staticmethod
    def zeroed() -> Self:
        return Self(
            Array[UInt8, OTEL_TRACE_ID_BYTES](fill=UInt8(0)),
            Array[UInt8, OTEL_SPAN_ID_BYTES](fill=UInt8(0)),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt32(0),
        )


@fieldwise_init
struct COtelInMemoryStats(Copyable, Movable):
    var finished_spans: UInt64
    var exported_log_records: UInt64
    var exported_metric_batches: UInt64
    var exported_metric_points: UInt64
    var span_events_total: UInt64
    var span_links_total: UInt64
    var span_attributes_total: UInt64
    var error_spans_total: UInt64
    var ok_spans_total: UInt64
    var logs_with_trace_id: UInt64
    var trace_shutdown_called: UInt8
    var metric_shutdown_called: UInt8
    var log_shutdown_called: UInt8
    var pad: Array[UInt8, 5]

    @staticmethod
    def zeroed() -> Self:
        return Self(
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            Array[UInt8, 5](fill=UInt8(0)),
        )


@fieldwise_init
struct COtelExportStats(Copyable, ImplicitlyCopyable, Movable):
    var trace_batches_sent: UInt64
    var log_batches_sent: UInt64
    var metric_batches_sent: UInt64
    var trace_bytes_sent: UInt64
    var log_bytes_sent: UInt64
    var metric_bytes_sent: UInt64
    var discarded_trace_records: UInt64
    var discarded_trace_batches: UInt64
    var discarded_log_records: UInt64
    var discarded_log_batches: UInt64
    var discarded_metric_records: UInt64
    var discarded_metric_batches: UInt64

    @staticmethod
    def zeroed() -> Self:
        return Self(
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
        )


@fieldwise_init
struct COtelAsgiStats(Copyable, Movable):
    var requests_traced: UInt64
    var completions_observed: UInt64
    var committed_completions: UInt64
    var failed_completions: UInt64
    var cleanup_failed_completions: UInt64
    var elapsed_observed: UInt64
    var last_trace_id: Array[UInt8, OTEL_TRACE_ID_BYTES]
    var last_span_id: Array[UInt8, OTEL_SPAN_ID_BYTES]

    @staticmethod
    def zeroed() -> Self:
        return Self(
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            Array[UInt8, OTEL_TRACE_ID_BYTES](fill=UInt8(0)),
            Array[UInt8, OTEL_SPAN_ID_BYTES](fill=UInt8(0)),
        )


def assert_otel_c_abi_layouts():
    """Compile-time C-ABI size and alignment locks matching `rust/src/abi.rs`.
    """
    comptime W = size_of[c_size_t]()
    comptime A = align_of[c_size_t]()
    comptime assert size_of[COtelSlice[ImmUnsafeUntrackedOrigin]]() == 2 * W
    comptime assert align_of[COtelSlice[ImmUnsafeUntrackedOrigin]]() == A
    comptime assert size_of[COtelAllocatorVTable]() == 4 * W
    comptime assert align_of[COtelAllocatorVTable]() == A
    comptime assert size_of[COtelRegionUsage]() == 4 * W
    comptime assert align_of[COtelRegionUsage]() == A
    comptime assert size_of[COtelCapacity]() == 33 * W
    comptime assert align_of[COtelCapacity]() == A
    comptime assert size_of[COtelExportLimits]() == 72 + 10 * W
    comptime assert align_of[COtelExportLimits]() == align_of[UInt64]()
    comptime assert size_of[COtelDemand]() == 8 * W
    comptime assert align_of[COtelDemand]() == A
    comptime assert size_of[COtelSegmentBudget]() == 8 * W
    comptime assert align_of[COtelSegmentBudget]() == A
    comptime assert (
        size_of[COtelMemoryReport]() == 5 * W + 6 * size_of[COtelRegionUsage]()
    )
    comptime assert align_of[COtelMemoryReport]() == A
    comptime assert size_of[COtelLifecycleReport]() == 32
    comptime assert align_of[COtelLifecycleReport]() == 4
    comptime assert size_of[COtelSpanContext]() == 32
    comptime assert align_of[COtelSpanContext]() == 4
    comptime assert size_of[COtelInMemoryStats]() == 88
    comptime assert align_of[COtelInMemoryStats]() == 8
    comptime assert size_of[COtelExportStats]() == 96
    comptime assert align_of[COtelExportStats]() == 8
    comptime assert size_of[COtelAsgiStats]() == 72
    comptime assert align_of[COtelAsgiStats]() == 8
    comptime assert OTEL_SPAN_LEVEL_TRACE == UInt8(1)
    comptime assert OTEL_SPAN_LEVEL_DEBUG == UInt8(2)
    comptime assert OTEL_SPAN_LEVEL_INFO == UInt8(3)
    comptime assert OTEL_SPAN_LEVEL_WARN == UInt8(4)
    comptime assert OTEL_SPAN_LEVEL_ERROR == UInt8(5)
    comptime assert ExportOutcome.succeeded.to_wire() == UInt8(0)
    comptime assert ExportOutcome.sdk_error.to_wire() == OTEL_CAUSE_SDK
    comptime assert ExportOutcome.native_defect.to_wire() == OTEL_CAUSE_NATIVE
    comptime assert (
        ExportOutcome.budget_expired.to_wire() == OTEL_CAUSE_BUDGET_EXPIRED
    )
    comptime assert ExportOutcome.refused.to_wire() == OTEL_CAUSE_REFUSAL


# ---------------------------------------------------------------------------
# Demand & Provider Lifecycle FFI
# ---------------------------------------------------------------------------


def ffi_otel_query_demand(
    capacity: COtelCapacity, mut out_demand: COtelDemand
) -> Int32:
    var cap = capacity
    return external_call["effect_otel_query_demand", Int32](
        Pointer(to=cap), Pointer(to=out_demand)
    )


def ffi_otel_create[
    scope_mut: Bool,
    svc_mut: Bool,
    //,
    scope_origin: Origin[mut=scope_mut],
    svc_origin: Origin[mut=svc_mut],
](
    allocator: COtelAllocatorVTable,
    budget: COtelSegmentBudget,
    capacity: COtelCapacity,
    limits: COtelExportLimits,
    scope_name: COtelSlice[scope_origin],
    service_name: COtelSlice[svc_origin],
    mut out_status: Int32,
) -> c_size_t:
    var vt = allocator
    var seg = budget
    var cap = capacity
    var lim = limits
    var sn = scope_name
    var sv = service_name
    return external_call["effect_otel_create", c_size_t](
        Pointer(to=vt),
        Pointer(to=seg),
        Pointer(to=cap),
        Pointer(to=lim),
        Pointer(to=sn),
        Pointer(to=sv),
        Pointer(to=out_status),
    )


def ffi_otel_destroy(handle: c_size_t):
    external_call["effect_otel_destroy", NoneType](handle)


def ffi_otel_providers_ensure_open(handle: c_size_t) -> Int32:
    return external_call["effect_otel_providers_ensure_open", Int32](handle)


def ffi_otel_providers_flush(handle: c_size_t) -> Int32:
    return external_call["effect_otel_providers_flush", Int32](handle)


def ffi_otel_providers_close(
    handle: c_size_t,
    fail_if_active_spans: Bool,
    mut out_report: COtelLifecycleReport,
) -> Int32:
    return external_call["effect_otel_providers_close", Int32](
        handle,
        UInt8(1) if fail_if_active_spans else UInt8(0),
        Pointer(to=out_report),
    )


# ---------------------------------------------------------------------------
# Spans & Logs FFI
# ---------------------------------------------------------------------------


def ffi_otel_span_start[
    name_mut: Bool,
    ann_mut: Bool,
    attr_mut: Bool,
    link_mut: Bool,
    //,
    name_origin: Origin[mut=name_mut],
    ann_origin: Origin[mut=ann_mut],
    attr_origin: Origin[mut=attr_mut],
    link_origin: Origin[mut=link_mut],
](
    handle: c_size_t,
    name: COtelSlice[name_origin],
    span_kind: UInt8,
    parent_span_handle: UInt64,
    parent_ctx: c_size_t,
    packed_annotations: COtelSlice[ann_origin],
    packed_attributes: COtelSlice[attr_origin],
    packed_links: COtelSlice[link_origin],
    mut out_span_handle: UInt64,
    mut out_context: COtelSpanContext,
) -> Int32:
    var n = name
    var an = packed_annotations
    var at = packed_attributes
    var lk = packed_links
    return external_call["effect_otel_span_start", Int32](
        handle,
        Pointer(to=n),
        span_kind,
        parent_span_handle,
        parent_ctx,
        Pointer(to=an),
        Pointer(to=at),
        Pointer(to=lk),
        Pointer(to=out_span_handle),
        Pointer(to=out_context),
    )


def ffi_otel_span_finish(
    handle: c_size_t,
    span_handle: UInt64,
    outcome_code: UInt8,
    cleanup_failed: Bool,
) -> Int32:
    return external_call["effect_otel_span_finish", Int32](
        handle,
        span_handle,
        outcome_code,
        UInt8(1) if cleanup_failed else UInt8(0),
    )


def ffi_otel_span_attribute[
    k_mut: Bool,
    s_mut: Bool,
    //,
    k_origin: Origin[mut=k_mut],
    s_origin: Origin[mut=s_mut],
](
    handle: c_size_t,
    span_handle: UInt64,
    key: COtelSlice[k_origin],
    value_tag: UInt8,
    bool_val: Bool,
    i64_val: Int64,
    f64_val: Float64,
    str_val: COtelSlice[s_origin],
) -> Int32:
    var k = key
    var s = str_val
    return external_call["effect_otel_span_attribute", Int32](
        handle,
        span_handle,
        Pointer(to=k),
        value_tag,
        UInt8(1) if bool_val else UInt8(0),
        i64_val,
        f64_val,
        Pointer(to=s),
    )


def ffi_otel_span_event[
    n_mut: Bool,
    a_mut: Bool,
    //,
    n_origin: Origin[mut=n_mut],
    a_origin: Origin[mut=a_mut],
](
    handle: c_size_t,
    span_handle: UInt64,
    event_name: COtelSlice[n_origin],
    packed_attributes: COtelSlice[a_origin],
) -> Int32:
    var n = event_name
    var a = packed_attributes
    return external_call["effect_otel_span_event", Int32](
        handle, span_handle, Pointer(to=n), Pointer(to=a)
    )


def ffi_otel_span_status[
    d_mut: Bool, //, d_origin: Origin[mut=d_mut]
](
    handle: c_size_t,
    span_handle: UInt64,
    status_code: UInt8,
    description: COtelSlice[d_origin],
) -> Int32:
    var d = description
    return external_call["effect_otel_span_status", Int32](
        handle, span_handle, status_code, Pointer(to=d)
    )


def ffi_otel_span_link[
    a_mut: Bool, //, a_origin: Origin[mut=a_mut]
](
    handle: c_size_t,
    span_handle: UInt64,
    trace_id_ptr: Pointer[UInt8, _],
    span_id_ptr: Pointer[UInt8, _],
    trace_flags: UInt8,
    is_remote: Bool,
    packed_attributes: COtelSlice[a_origin],
) -> Int32:
    var a = packed_attributes
    return external_call["effect_otel_span_link", Int32](
        handle,
        span_handle,
        trace_id_ptr,
        span_id_ptr,
        trace_flags,
        UInt8(1) if is_remote else UInt8(0),
        Pointer(to=a),
    )


def ffi_otel_span_current_context(
    handle: c_size_t, span_handle: UInt64, mut out_status: Int32
) -> c_size_t:
    return external_call["effect_otel_span_current_context", c_size_t](
        handle, span_handle, Pointer(to=out_status)
    )


def ffi_otel_log_emit[
    m_mut: Bool,
    a_mut: Bool,
    //,
    m_origin: Origin[mut=m_mut],
    a_origin: Origin[mut=a_mut],
](
    handle: c_size_t,
    level_code: UInt8,
    message: COtelSlice[m_origin],
    span_handle: UInt64,
    envelope_ctx: c_size_t,
    packed_annotations: COtelSlice[a_origin],
) -> Int32:
    var m = message
    var a = packed_annotations
    return external_call["effect_otel_log_emit", Int32](
        handle,
        level_code,
        Pointer(to=m),
        span_handle,
        envelope_ctx,
        Pointer(to=a),
    )


# ---------------------------------------------------------------------------
# Metrics FFI
# ---------------------------------------------------------------------------


def ffi_otel_metric_register[
    n_mut: Bool,
    u_mut: Bool,
    //,
    n_origin: Origin[mut=n_mut],
    u_origin: Origin[mut=u_mut],
](
    handle: c_size_t,
    name: COtelSlice[n_origin],
    instrument_kind: UInt8,
    unit: COtelSlice[u_origin],
    latency_unit_code: UInt8,
) -> Int32:
    var n = name
    var u = unit
    return external_call["effect_otel_metric_register", Int32](
        handle, Pointer(to=n), instrument_kind, Pointer(to=u), latency_unit_code
    )


def ffi_otel_metric_record_portable[
    n_mut: Bool,
    l_mut: Bool,
    //,
    n_origin: Origin[mut=n_mut],
    l_origin: Origin[mut=l_mut],
](
    handle: c_size_t,
    name: COtelSlice[n_origin],
    metric_kind_code: UInt8,
    metric_domain_code: UInt8,
    packed_labels: COtelSlice[l_origin],
    gauge_is_float: Bool,
    counter_u64: UInt64,
    gauge_i64: Int64,
    gauge_f64: Float64,
    latency_secs: UInt64,
    latency_subsec_nanos: UInt32,
) -> Int32:
    var n = name
    var l = packed_labels
    return external_call["effect_otel_metric_record_portable", Int32](
        handle,
        Pointer(to=n),
        metric_kind_code,
        metric_domain_code,
        Pointer(to=l),
        UInt8(1) if gauge_is_float else UInt8(0),
        counter_u64,
        gauge_i64,
        gauge_f64,
        latency_secs,
        latency_subsec_nanos,
    )


def ffi_otel_metric_record_native[
    n_mut: Bool,
    u_mut: Bool,
    l_mut: Bool,
    //,
    n_origin: Origin[mut=n_mut],
    u_origin: Origin[mut=u_mut],
    l_origin: Origin[mut=l_mut],
](
    handle: c_size_t,
    name: COtelSlice[n_origin],
    instrument_kind: UInt8,
    unit: COtelSlice[u_origin],
    latency_unit_code: UInt8,
    packed_labels: COtelSlice[l_origin],
    u64_val: UInt64,
    i64_val: Int64,
    f64_val: Float64,
) -> Int32:
    var n = name
    var u = unit
    var l = packed_labels
    return external_call["effect_otel_metric_record_native", Int32](
        handle,
        Pointer(to=n),
        instrument_kind,
        Pointer(to=u),
        latency_unit_code,
        Pointer(to=l),
        u64_val,
        i64_val,
        f64_val,
    )


# ---------------------------------------------------------------------------
# Context & W3C Propagation FFI
# ---------------------------------------------------------------------------


def ffi_otel_swap_thread_envelope(next_ctx: c_size_t) -> c_size_t:
    return external_call["effect_otel_swap_thread_envelope", c_size_t](next_ctx)


def ffi_otel_current_thread_envelope() -> c_size_t:
    return external_call["effect_otel_current_thread_envelope", c_size_t]()


def ffi_otel_context_empty(handle: c_size_t, mut out_status: Int32) -> c_size_t:
    return external_call["effect_otel_context_empty", c_size_t](
        handle, Pointer(to=out_status)
    )


def ffi_otel_context_clone(
    handle: c_size_t, ctx: c_size_t, mut out_status: Int32
) -> c_size_t:
    return external_call["effect_otel_context_clone", c_size_t](
        handle, ctx, Pointer(to=out_status)
    )


def ffi_otel_context_destroy(handle: c_size_t, ctx: c_size_t):
    external_call["effect_otel_context_destroy", NoneType](handle, ctx)


def ffi_otel_context_inspect(
    ctx: c_size_t, mut out_ctx: COtelSpanContext
) -> Int32:
    return external_call["effect_otel_context_inspect", Int32](
        ctx, Pointer(to=out_ctx)
    )


def ffi_otel_context_with_baggage[
    e_mut: Bool, //, e_origin: Origin[mut=e_mut]
](
    handle: c_size_t,
    base_ctx: c_size_t,
    packed_entries: COtelSlice[e_origin],
    mut out_status: Int32,
) -> c_size_t:
    var e = packed_entries
    return external_call["effect_otel_context_with_baggage", c_size_t](
        handle, base_ctx, Pointer(to=e), Pointer(to=out_status)
    )


def ffi_otel_context_baggage_get[
    k_mut: Bool, //, k_origin: Origin[mut=k_mut]
](
    ctx: c_size_t,
    key: COtelSlice[k_origin],
    out_buf: MutPointer[UInt8, _],
    out_cap: c_size_t,
    mut out_len: c_size_t,
    mut out_found: UInt8,
) -> Int32:
    var k = key
    return external_call["effect_otel_context_baggage_get", Int32](
        ctx,
        Pointer(to=k),
        out_buf,
        out_cap,
        Pointer(to=out_len),
        Pointer(to=out_found),
    )


def ffi_otel_propagation_extract[
    h_mut: Bool, //, h_origin: Origin[mut=h_mut]
](
    handle: c_size_t,
    base_ctx: c_size_t,
    packed_headers: COtelSlice[h_origin],
    mut out_status: Int32,
) -> c_size_t:
    var h = packed_headers
    return external_call["effect_otel_propagation_extract", c_size_t](
        handle, base_ctx, Pointer(to=h), Pointer(to=out_status)
    )


def ffi_otel_propagation_inject(
    handle: c_size_t,
    ctx: c_size_t,
    out_buf: MutPointer[UInt8, _],
    out_cap: c_size_t,
    mut out_len: c_size_t,
) -> Int32:
    return external_call["effect_otel_propagation_inject", Int32](
        handle, ctx, out_buf, out_cap, Pointer(to=out_len)
    )


# ---------------------------------------------------------------------------
# Telemetry & Inspection FFI
# ---------------------------------------------------------------------------


def ffi_otel_active_spans(handle: c_size_t) -> Int:
    return Int(external_call["effect_otel_active_spans", c_size_t](handle))


def ffi_otel_memory_usage(
    handle: c_size_t, mut out_report: COtelMemoryReport
) -> Int32:
    return external_call["effect_otel_memory_usage", Int32](
        handle, Pointer(to=out_report)
    )


def ffi_otel_in_memory_stats(
    handle: c_size_t, mut out_stats: COtelInMemoryStats
) -> Int32:
    return external_call["effect_otel_in_memory_stats", Int32](
        handle, Pointer(to=out_stats)
    )


def ffi_otel_in_memory_has_span[
    n_mut: Bool, //, n_origin: Origin[mut=n_mut]
](handle: c_size_t, name: COtelSlice[n_origin]) -> Bool:
    var n = name
    return external_call["effect_otel_in_memory_has_span", UInt8](
        handle, Pointer(to=n)
    ) != UInt8(0)


def ffi_otel_in_memory_has_metric[
    n_mut: Bool, //, n_origin: Origin[mut=n_mut]
](handle: c_size_t, name: COtelSlice[n_origin]) -> Bool:
    var n = name
    return external_call["effect_otel_in_memory_has_metric", UInt8](
        handle, Pointer(to=n)
    ) != UInt8(0)


def ffi_otel_export_stats(
    handle: c_size_t, mut out_stats: COtelExportStats
) -> Int32:
    return external_call["effect_otel_export_stats", Int32](
        handle, Pointer(to=out_stats)
    )


# ---------------------------------------------------------------------------
# Optional ASGI RequestHooks FFI (linked when `server` feature is bundled)
# ---------------------------------------------------------------------------


def ffi_otel_install_asgi_hook[
    p_mut: Bool, //, p_origin: Origin[mut=p_mut]
](
    extensions_ptr: c_size_t,
    otel_handle_ptr: c_size_t,
    span_prefix: COtelSlice[p_origin],
    emit_completion_logs: Bool,
    mut out_stats_handle: c_size_t,
) -> Int32:
    var p = span_prefix
    return external_call["effect_otel_install_asgi_hook", Int32](
        extensions_ptr,
        otel_handle_ptr,
        Pointer(to=p),
        UInt8(1) if emit_completion_logs else UInt8(0),
        Pointer(to=out_stats_handle),
    )


def ffi_otel_asgi_stats(
    stats_handle: c_size_t, mut out_stats: COtelAsgiStats
) -> Int32:
    return external_call["effect_otel_asgi_stats", Int32](
        stats_handle, Pointer(to=out_stats)
    )


def ffi_otel_asgi_stats_destroy(
    otel_handle_ptr: c_size_t, stats_handle: c_size_t
):
    external_call["effect_otel_asgi_stats_destroy", NoneType](
        otel_handle_ptr, stats_handle
    )
