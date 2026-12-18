"""C-ABI structs, comptime layout locks, and thin `external_call` bindings for `effect_tracing`.

Every struct mirrors `mpkgs/effect_tracing/include/effect_tracing_bridge.h` and
`mpkgs/effect_tracing/rust/src/abi.rs` 1-for-1. `assert_tracing_c_abi_layouts()` enforces
exact size and alignment at compile time so ABI drift cannot compile.
"""

from std.ffi import c_size_t, external_call
from std.sys import align_of, size_of
from effect import LogLevel, SpanOutcome
from .config import (
    LogSeverity,
    SpanStatus,
    TRACING_SPAN_LEVEL_DEBUG,
    TRACING_SPAN_LEVEL_ERROR,
    TRACING_SPAN_LEVEL_INFO,
    TRACING_SPAN_LEVEL_TRACE,
    TRACING_SPAN_LEVEL_WARN,
    TracingCapacity,
    TracingSegmentBudget,
)
from .errors import TracingError, TracingErrorKind

# Comptime demand bridge selector matching `crates/mandrill_comptime/src/demand.rs::BRIDGE_TRACING`.
comptime BRIDGE_ID_TRACING = UInt64(2)

# Status codes matching `BridgeStatus` / `EffectTracingStatus`
comptime TRACING_OK = Int32(0)
comptime TRACING_ERR_INVALID = TracingError.Invalid
comptime TRACING_ERR_MEMORY_NO_SLOT = TracingError.MemoryNoSlot
comptime TRACING_ERR_MEMORY_TOO_LARGE = TracingError.MemoryTooLarge
comptime TRACING_ERR_MEMORY_BUDGET = TracingError.MemoryBudget
comptime TRACING_ERR_MEMORY_CLOSED = TracingError.MemoryClosed
comptime TRACING_ERR_MEMORY_BUSY = TracingError.MemoryBusy
comptime TRACING_ERR_DEFECT = TracingError.DefectCode
comptime TRACING_ERR_CONFIG = TracingError.Config

# Dispatch selector values
comptime TRACING_DISPATCH_NONE = UInt8(0)
comptime TRACING_DISPATCH_RECORDING_TEST = UInt8(1)
comptime TRACING_DISPATCH_CUSTOM = UInt8(2)

# Span outcome wire codes matching `rust/src/abi.rs` and `effect.SpanOutcome`
comptime TRACING_OUTCOME_SUCCEEDED = UInt8(0)
comptime TRACING_OUTCOME_FAILED = UInt8(1)
comptime TRACING_OUTCOME_DEFECTED = UInt8(2)
comptime TRACING_OUTCOME_INTERRUPTED = UInt8(3)
comptime TRACING_OUTCOME_ABANDONED = UInt8(4)

# Log level wire codes matching `rust/src/abi.rs` and `effect.LogLevel`
comptime TRACING_LEVEL_DEBUG = UInt8(0)
comptime TRACING_LEVEL_INFO = UInt8(1)
comptime TRACING_LEVEL_WARN = UInt8(2)
comptime TRACING_LEVEL_ERROR = UInt8(3)

# C function pointer aliases (thin C ABI)
comptime CTracingAllocFn = def(
    c_size_t, c_size_t, c_size_t, Pointer[Int32, MutUnsafeUntrackedOrigin]
) abi(.c) thin -> c_size_t
comptime CTracingDeallocFn = def(
    c_size_t, c_size_t, c_size_t, c_size_t
) abi(.c) thin -> None
comptime CTracingDropCtxFn = def(c_size_t) abi(.c) thin -> None


@fieldwise_init
struct CTracingSlice[
    mut: Bool = False, //, origin: Origin[mut=mut] = ImmUnsafeUntrackedOrigin
](Copyable, ImplicitlyCopyable, Movable):
    var data: Optional[Pointer[UInt8, Self.origin]]
    var len: c_size_t

    @staticmethod
    def empty() -> CTracingSlice[ImmStaticOrigin]:
        return CTracingSlice[ImmStaticOrigin](None, c_size_t(0))

    @staticmethod
    def from_span[
        span_mut: Bool, //, span_origin: Origin[mut=span_mut]
    ](span: Span[mut=span_mut, UInt8, span_origin]) -> CTracingSlice[
        span_origin
    ]:
        if len(span) == 0:
            return CTracingSlice[span_origin](None, c_size_t(0))
        return CTracingSlice[span_origin](
            span.unsafe_ptr(), c_size_t(len(span))
        )


@fieldwise_init
struct CTracingAllocatorVTable(Copyable, ImplicitlyCopyable, Movable):
    var ctx: c_size_t
    var allocate: CTracingAllocFn
    var deallocate: CTracingDeallocFn
    var drop_ctx: CTracingDropCtxFn


@fieldwise_init
struct CTracingRegionUsage(Copyable, ImplicitlyCopyable, Movable):
    var capacity_bytes: c_size_t
    var active_bytes: c_size_t
    var peak_bytes: c_size_t
    var refusals: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(c_size_t(0), c_size_t(0), c_size_t(0), c_size_t(0))


@fieldwise_init
struct CTracingCapacity(Copyable, ImplicitlyCopyable, Movable):
    var spans: c_size_t
    var name_bytes: c_size_t
    var annotations: c_size_t
    var annotation_bytes: c_size_t
    var controls_frames: c_size_t
    var diagnostic_entries: c_size_t
    var diagnostic_message_bytes: c_size_t
    var diagnostic_snapshots: c_size_t
    var span_level: UInt8
    var pad0: UInt8
    var pad1: UInt16
    var pad2: UInt32

    @staticmethod
    def from_config(cap: TracingCapacity) -> Self:
        return Self(
            c_size_t(cap.spans),
            c_size_t(cap.name_bytes),
            c_size_t(cap.annotations),
            c_size_t(cap.annotation_bytes),
            c_size_t(cap.controls_frames),
            c_size_t(cap.diagnostic_entries),
            c_size_t(cap.diagnostic_message_bytes),
            c_size_t(cap.diagnostic_snapshots),
            cap.span_level,
            UInt8(0),
            UInt16(0),
            UInt32(0),
        )


@fieldwise_init
struct CTracingDemand(Copyable, ImplicitlyCopyable, Movable):
    var min_total_bytes: c_size_t
    var required_alignment: c_size_t
    var min_spans_bytes: c_size_t
    var min_controls_bytes: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(c_size_t(0), c_size_t(0), c_size_t(0), c_size_t(0))


@fieldwise_init
struct CTracingSegmentBudget(Copyable, ImplicitlyCopyable, Movable):
    var total_segment_bytes: c_size_t
    var alignment: c_size_t
    var spans_bytes: c_size_t
    var controls_bytes: c_size_t

    @staticmethod
    def from_config(budget: TracingSegmentBudget) -> Self:
        return Self(
            c_size_t(budget.total_segment_bytes),
            c_size_t(budget.alignment),
            c_size_t(budget.spans_bytes),
            c_size_t(budget.controls_bytes),
        )


@fieldwise_init
struct CTracingMemoryReport(Copyable, ImplicitlyCopyable, Movable):
    var committed_bytes: c_size_t
    var root_control_bytes: c_size_t
    var partition_storage_bytes: c_size_t
    var spans: CTracingRegionUsage
    var controls: CTracingRegionUsage
    var active_spans: c_size_t
    var active_control_frames: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            CTracingRegionUsage.zeroed(),
            CTracingRegionUsage.zeroed(),
            c_size_t(0),
            c_size_t(0),
        )


@fieldwise_init
struct CTracingRecordingStats(Copyable, ImplicitlyCopyable, Movable):
    var spans_created: UInt64
    var spans_closed: UInt64
    var span_records: UInt64
    var events_emitted: UInt64
    var events_debug: UInt64
    var events_info: UInt64
    var events_warn: UInt64
    var events_error: UInt64
    var parent_links_observed: UInt64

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
        )


def assert_tracing_c_abi_layouts():
    """Compile-time C-ABI size and alignment locks matching `rust/src/abi.rs`.
    """
    comptime W = size_of[c_size_t]()
    comptime A = align_of[c_size_t]()
    comptime assert size_of[CTracingSlice[ImmUnsafeUntrackedOrigin]]() == 2 * W
    comptime assert align_of[CTracingSlice[ImmUnsafeUntrackedOrigin]]() == A
    comptime assert size_of[CTracingAllocatorVTable]() == 4 * W
    comptime assert align_of[CTracingAllocatorVTable]() == A
    comptime assert size_of[CTracingRegionUsage]() == 4 * W
    comptime assert align_of[CTracingRegionUsage]() == A
    comptime assert size_of[CTracingCapacity]() == 8 * W + 8
    comptime assert align_of[CTracingCapacity]() == A
    comptime assert size_of[CTracingDemand]() == 4 * W
    comptime assert align_of[CTracingDemand]() == A
    comptime assert size_of[CTracingSegmentBudget]() == 4 * W
    comptime assert align_of[CTracingSegmentBudget]() == A
    comptime assert (
        size_of[CTracingMemoryReport]()
        == 5 * W + 2 * size_of[CTracingRegionUsage]()
    )
    comptime assert align_of[CTracingMemoryReport]() == A
    comptime assert size_of[CTracingRecordingStats]() == 9 * size_of[UInt64]()
    comptime assert align_of[CTracingRecordingStats]() == align_of[UInt64]()
    comptime assert (
        UInt8(SpanOutcome.succeeded.code) == TRACING_OUTCOME_SUCCEEDED
    )
    comptime assert UInt8(SpanOutcome.failed.code) == TRACING_OUTCOME_FAILED
    comptime assert UInt8(SpanOutcome.defected.code) == TRACING_OUTCOME_DEFECTED
    comptime assert (
        UInt8(SpanOutcome.interrupted.code) == TRACING_OUTCOME_INTERRUPTED
    )
    comptime assert (
        UInt8(SpanOutcome.abandoned.code) == TRACING_OUTCOME_ABANDONED
    )
    comptime assert UInt8(LogLevel.debug.code) == TRACING_LEVEL_DEBUG
    comptime assert UInt8(LogLevel.info.code) == TRACING_LEVEL_INFO
    comptime assert UInt8(LogLevel.warn.code) == TRACING_LEVEL_WARN
    comptime assert UInt8(LogLevel.error.code) == TRACING_LEVEL_ERROR
    comptime assert TRACING_SPAN_LEVEL_TRACE == UInt8(1)
    comptime assert TRACING_SPAN_LEVEL_DEBUG == UInt8(2)
    comptime assert TRACING_SPAN_LEVEL_INFO == UInt8(3)
    comptime assert TRACING_SPAN_LEVEL_WARN == UInt8(4)
    comptime assert TRACING_SPAN_LEVEL_ERROR == UInt8(5)
    comptime assert SpanStatus.succeeded.to_wire() == TRACING_OUTCOME_SUCCEEDED
    comptime assert SpanStatus.failed.to_wire() == TRACING_OUTCOME_FAILED
    comptime assert SpanStatus.defected.to_wire() == TRACING_OUTCOME_DEFECTED
    comptime assert (
        SpanStatus.interrupted.to_wire() == TRACING_OUTCOME_INTERRUPTED
    )
    comptime assert SpanStatus.abandoned.to_wire() == TRACING_OUTCOME_ABANDONED
    comptime assert LogSeverity.trace.to_span_level_wire() == TRACING_SPAN_LEVEL_TRACE
    comptime assert LogSeverity.debug.to_span_level_wire() == TRACING_SPAN_LEVEL_DEBUG
    comptime assert LogSeverity.info.to_span_level_wire() == TRACING_SPAN_LEVEL_INFO
    comptime assert LogSeverity.warn.to_span_level_wire() == TRACING_SPAN_LEVEL_WARN
    comptime assert LogSeverity.error.to_span_level_wire() == TRACING_SPAN_LEVEL_ERROR
    comptime assert LogSeverity.debug.to_log_level_wire() == TRACING_LEVEL_DEBUG
    comptime assert LogSeverity.info.to_log_level_wire() == TRACING_LEVEL_INFO
    comptime assert LogSeverity.warn.to_log_level_wire() == TRACING_LEVEL_WARN
    comptime assert LogSeverity.error.to_log_level_wire() == TRACING_LEVEL_ERROR
    comptime assert TracingErrorKind.invalid.to_status() == TRACING_ERR_INVALID
    comptime assert TracingErrorKind.config.to_status() == TRACING_ERR_CONFIG
    comptime assert TracingErrorKind.defect.to_status() == TRACING_ERR_DEFECT


def ffi_tracing_query_demand(
    capacity: CTracingCapacity, mut out_demand: CTracingDemand
) -> Int32:
    var cap = capacity
    return external_call["effect_tracing_query_demand", Int32](
        Pointer(to=cap), Pointer(to=out_demand)
    )


def ffi_tracing_backend_create(
    allocator: CTracingAllocatorVTable,
    budget: CTracingSegmentBudget,
    capacity: CTracingCapacity,
    dispatch_kind: UInt8,
    custom_dispatch: c_size_t,
    mut out_status: Int32,
) -> c_size_t:
    var vt = allocator
    var seg = budget
    var cap = capacity
    return external_call["effect_tracing_backend_create", c_size_t](
        Pointer(to=vt),
        Pointer(to=seg),
        Pointer(to=cap),
        dispatch_kind,
        custom_dispatch,
        Pointer(to=out_status),
    )


def ffi_tracing_backend_destroy(handle: c_size_t):
    external_call["effect_tracing_backend_destroy", NoneType](handle)


@inline(.always)
def ffi_tracing_span_start[
    name_mut: Bool,
    ann_mut: Bool,
    //,
    name_origin: Origin[mut=name_mut],
    ann_origin: Origin[mut=ann_mut],
](
    handle: c_size_t,
    name: CTracingSlice[name_origin],
    parent_span_id: UInt64,
    packed_annotations: CTracingSlice[ann_origin],
    started_ns: UInt64,
    mut out_span_id: UInt64,
) -> Int32:
    var n = name
    var a = packed_annotations
    return external_call["effect_tracing_span_start", Int32](
        handle,
        Pointer(to=n),
        parent_span_id,
        Pointer(to=a),
        started_ns,
        Pointer(to=out_span_id),
    )


@inline(.always)
def ffi_tracing_span_finish(
    handle: c_size_t,
    span_id: UInt64,
    outcome_code: UInt8,
    cleanup_failed: Bool,
    finished_ns: UInt64,
) -> Int32:
    return external_call["effect_tracing_span_finish", Int32](
        handle,
        span_id,
        outcome_code,
        UInt8(1) if cleanup_failed else UInt8(0),
        finished_ns,
    )


@inline(.always)
def ffi_tracing_log_emit[
    msg_mut: Bool,
    ann_mut: Bool,
    //,
    msg_origin: Origin[mut=msg_mut],
    ann_origin: Origin[mut=ann_mut],
](
    handle: c_size_t,
    level_code: UInt8,
    message: CTracingSlice[msg_origin],
    parent_span_id: UInt64,
    packed_annotations: CTracingSlice[ann_origin],
) -> Int32:
    var m = message
    var a = packed_annotations
    return external_call["effect_tracing_log_emit", Int32](
        handle, level_code, Pointer(to=m), parent_span_id, Pointer(to=a)
    )


@inline(.always)
def ffi_tracing_active_spans(handle: c_size_t) -> Int:
    return Int(external_call["effect_tracing_active_spans", c_size_t](handle))


def ffi_tracing_memory_usage(
    handle: c_size_t, mut out_report: CTracingMemoryReport
) -> Int32:
    return external_call["effect_tracing_memory_usage", Int32](
        handle, Pointer(to=out_report)
    )


def ffi_tracing_recording_stats(
    handle: c_size_t, mut out_stats: CTracingRecordingStats
) -> Int32:
    return external_call["effect_tracing_recording_stats", Int32](
        handle, Pointer(to=out_stats)
    )
