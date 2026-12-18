"""Rust-backed `Tracing` and `Logging` adapters for `mpkgs/effect`, plus `Effect` span helpers.

Consumer owns ONE root `MemoryPlan`, carves a dedicated `Region[TracingSeg]`, and prepares
`RustTracingBackend` inside that segment. `RustTracingAdapter` conforms directly to
`effect.Tracing` and `RustLoggingAdapter` conforms directly to `effect.Logging`, so consumers
construct real `effect.Tracer[RustTracingAdapter]` and `effect.Logger[RustLoggingAdapter]`.
"""

from std.collections import Array
from std.ffi import c_size_t
from std.memory import unsafe_memcpy
from std.sys import size_of
from effect import (
    Annotations,
    BufferLease,
    Defect,
    Diagnostics,
    Duration,
    Effect,
    EffectConstruction,
    HasClock,
    HasMemory,
    HasTracer,
    LibraryDefect,
    LogEvent,
    LogLevel,
    Logger,
    Logging,
    MemoryError,
    PreparedLogEvent,
    PreparedMemory,
    PreparedSpanStart,
    PreparedTraceAnnotations,
    PreparedTraceContext,
    PreparedTracePool,
    RegionAllocator,
    SharedAnnotations,
    SharedSlot,
    SpanFinish,
    SpanId,
    SpanStart,
    TelemetryText,
    Tracer,
    Tracing,
    with_span,
    with_span_with_storage,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.ffi_bridge import export_ffi_region_allocator
from .config import LogSeverity, SpanStatus, TracingCapacity, TracingSegmentBudget
from .errors import TracingError
from .ffi import (
    CTracingAllocatorVTable,
    CTracingCapacity,
    CTracingMemoryReport,
    CTracingRecordingStats,
    CTracingRegionUsage,
    CTracingSegmentBudget,
    CTracingSlice,
    TRACING_DISPATCH_CUSTOM,
    TRACING_DISPATCH_NONE,
    TRACING_DISPATCH_RECORDING_TEST,
    TRACING_ERR_MEMORY_BUDGET,
    TRACING_ERR_MEMORY_CLOSED,
    TRACING_ERR_MEMORY_NO_SLOT,
    TRACING_ERR_MEMORY_TOO_LARGE,
    TRACING_OK,
    assert_tracing_c_abi_layouts,
    ffi_tracing_active_spans,
    ffi_tracing_backend_create,
    ffi_tracing_backend_destroy,
    ffi_tracing_log_emit,
    ffi_tracing_memory_usage,
    ffi_tracing_recording_stats,
    ffi_tracing_span_finish,
    ffi_tracing_span_start,
)

# ---------------------------------------------------------------------------
# 1. Zero-heap R-backed FFI allocator export for consumer's `Region[TracingSeg]`
# ---------------------------------------------------------------------------

# `effect_tracing/rust` allocates exactly 1 contiguous `MemoryPlan` slab from `MojoRegionAllocator`.
comptime _TRACING_SEGMENT_SLABS = 1


def _export_tracing_allocator(
    tracing_segment_allocator: RegionAllocator,
    control_memory: PreparedMemory,
) raises MemoryError -> CTracingAllocatorVTable:
    var vt = export_ffi_region_allocator[
        _TRACING_SEGMENT_SLABS,
        TRACING_OK,
        TRACING_ERR_MEMORY_BUDGET,
        TRACING_ERR_MEMORY_NO_SLOT,
        TRACING_ERR_MEMORY_TOO_LARGE,
        TRACING_ERR_MEMORY_CLOSED,
    ](tracing_segment_allocator, control_memory)
    return CTracingAllocatorVTable(
        vt.ctx, vt.allocate, vt.deallocate, vt.drop_ctx
    )


# ---------------------------------------------------------------------------
# 2. Telemetry conversion & zero-heap single-call packed annotation encoding
# ---------------------------------------------------------------------------


def _optional_span_id_to_u64(opt: Optional[SpanId]) -> UInt64:
    if case .some(ref span_id) = opt:
        return span_id.try_to_u64().or_else(UInt64(0))
    return UInt64(0)


def _optional_span_str_to_u64[
    origin: ImmOrigin
](opt: Optional[StringSpan[origin]]) -> UInt64:
    if case .some(span_text) = opt:
        var bytes = span_text.as_bytes()
        if len(bytes) == 0 or len(bytes) > 16:
            return UInt64(0)
        var acc = UInt64(0)
        for i in range(len(bytes)):
            var b = bytes[i]
            var digit: UInt64
            if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
                digit = UInt64(b - UInt8(ord("0")))
            elif b >= UInt8(ord("a")) and b <= UInt8(ord("f")):
                digit = UInt64(b - UInt8(ord("a"))) + UInt64(10)
            elif b >= UInt8(ord("A")) and b <= UInt8(ord("F")):
                digit = UInt64(b - UInt8(ord("A"))) + UInt64(10)
            else:
                return UInt64(0)
            acc = (acc << UInt64(4)) | digit
        return acc
    return UInt64(0)


def _write_ne_word_span(
    dst: Span[mut=True, UInt8, _], offset: Int, value: Int
) -> Int:
    comptime WORD = size_of[c_size_t]()
    var word = c_size_t(value)
    var src = Pointer(to=word).unsafe_bitcast[UInt8]()
    var out = dst.unsafe_ptr().unsafe_offset(offset)
    unsafe_memcpy(dest=out, src=src, count=WORD)
    return offset + WORD


def _write_bytes_span(
    dst: Span[mut=True, UInt8, _],
    offset: Int,
    data: Span[mut=False, UInt8, _],
) -> Int:
    var n = len(data)
    if n > 0:
        var out = dst.unsafe_ptr().unsafe_offset(offset)
        unsafe_memcpy(dest=out, src=data.unsafe_ptr(), count=n)
    return offset + n


def _encoded_shared_annotations_bytes(
    annotations: SharedAnnotations, max_bytes: Int
) raises Defect -> Int:
    comptime WORD = size_of[c_size_t]()
    if max_bytes < 0:
        raise Defect.from_memory(
            MemoryError(MemoryError.InvalidLayout, max_bytes, 0)
        )
    var count = annotations.count()
    var total = 0
    for idx in range(count):
        guard case .some((key_span, val_span)) = annotations.entry(idx) else:
            continue
        var key_bytes = key_span.as_bytes()
        var val_bytes = val_span.as_bytes()
        var needed = 2 * WORD + len(key_bytes) + len(val_bytes)
        if needed > max_bytes - total:
            raise Defect.library(LibraryDefect.ProviderCapacityFull)
        total += needed
    return total


def _pack_shared_annotations_into(
    annotations: SharedAnnotations,
    dst: Span[mut=True, UInt8, _],
    max_bytes: Int,
) raises Defect -> Int:
    comptime WORD = size_of[c_size_t]()
    var dst_len = len(dst)
    if max_bytes < 0:
        raise Defect.from_memory(
            MemoryError(MemoryError.InvalidLayout, max_bytes, dst_len)
        )
    var count = annotations.count()
    var offset = 0
    for idx in range(count):
        guard case .some((key_span, val_span)) = annotations.entry(idx) else:
            continue
        var key_bytes = key_span.as_bytes()
        var val_bytes = val_span.as_bytes()
        var needed = 2 * WORD + len(key_bytes) + len(val_bytes)
        if needed > max_bytes - offset:
            raise Defect.library(LibraryDefect.ProviderCapacityFull)
        if needed > dst_len - offset:
            raise Defect.from_memory(
                MemoryError(MemoryError.ValueTooLarge, offset + needed, dst_len)
            )
        offset = _write_ne_word_span(dst, offset, len(key_bytes))
        offset = _write_bytes_span(dst, offset, key_bytes)
        offset = _write_ne_word_span(dst, offset, len(val_bytes))
        offset = _write_bytes_span(dst, offset, val_bytes)
    return offset


def _encoded_prepared_annotations_bytes(
    context: PreparedTraceContext, max_bytes: Int
) raises Defect -> Int:
    comptime WORD = size_of[c_size_t]()
    if max_bytes < 0:
        raise Defect.from_memory(
            MemoryError(MemoryError.InvalidLayout, max_bytes, 0)
        )
    var count = context.count()
    var total = 0
    for idx in range(count):
        guard case .some((key_span, val_span)) = context.entry(idx) else:
            continue
        var key_bytes = key_span.as_bytes()
        var val_bytes = val_span.as_bytes()
        var needed = 2 * WORD + len(key_bytes) + len(val_bytes)
        if needed > max_bytes - total:
            raise Defect.library(LibraryDefect.ProviderCapacityFull)
        total += needed
    return total


def _pack_prepared_annotations_into(
    context: PreparedTraceContext,
    dst: Span[mut=True, UInt8, _],
    max_bytes: Int,
) raises Defect -> Int:
    comptime WORD = size_of[c_size_t]()
    var dst_len = len(dst)
    if max_bytes < 0:
        raise Defect.from_memory(
            MemoryError(MemoryError.InvalidLayout, max_bytes, dst_len)
        )
    var count = context.count()
    var offset = 0
    for idx in range(count):
        guard case .some((key_span, val_span)) = context.entry(idx) else:
            continue
        var key_bytes = key_span.as_bytes()
        var val_bytes = val_span.as_bytes()
        var needed = 2 * WORD + len(key_bytes) + len(val_bytes)
        if needed > max_bytes - offset:
            raise Defect.library(LibraryDefect.ProviderCapacityFull)
        if needed > dst_len - offset:
            raise Defect.from_memory(
                MemoryError(MemoryError.ValueTooLarge, offset + needed, dst_len)
            )
        offset = _write_ne_word_span(dst, offset, len(key_bytes))
        offset = _write_bytes_span(dst, offset, key_bytes)
        offset = _write_ne_word_span(dst, offset, len(val_bytes))
        offset = _write_bytes_span(dst, offset, val_bytes)
    return offset


def pack_shared_annotations[
    Cap: Int
](
    annotations: SharedAnnotations,
    mut buf: Array[UInt8, Cap],
    max_bytes: Int,
) raises Defect -> Int:
    """Pack `SharedAnnotations` into `[key_len: usize][key][val_len: usize][val]` in one pass.

    Refuses `max_bytes > Cap` explicitly with `MemoryError.ValueTooLarge` (never silently clamps).
    Shared by `effect_tracing` and `effect_otel` (zero duplication).
    """
    if max_bytes > Cap:
        raise Defect.from_memory(
            MemoryError(MemoryError.ValueTooLarge, max_bytes, Cap)
        )
    return _pack_shared_annotations_into(annotations, Span(buf), max_bytes)


def pack_prepared_annotations[
    Cap: Int
](
    context: PreparedTraceContext,
    mut buf: Array[UInt8, Cap],
    max_bytes: Int,
) raises Defect -> Int:
    """Pack `PreparedTraceContext` into `[key_len: usize][key][val_len: usize][val]` with zero heap.

    Refuses `max_bytes > Cap` explicitly with `MemoryError.ValueTooLarge` (never silently clamps).
    """
    if max_bytes > Cap:
        raise Defect.from_memory(
            MemoryError(MemoryError.ValueTooLarge, max_bytes, Cap)
        )
    return _pack_prepared_annotations_into(context, Span(buf), max_bytes)


# ---------------------------------------------------------------------------
# 3. Telemetry snapshots
# ---------------------------------------------------------------------------


@fieldwise_init
struct TracingPartitionUsage(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    var capacity_bytes: Int
    var active_bytes: Int
    var peak_bytes: Int
    var refusals: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CTracingRegionUsage) -> Self:
        return Self(
            Int(raw.capacity_bytes),
            Int(raw.active_bytes),
            Int(raw.peak_bytes),
            Int(raw.refusals),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.capacity_bytes == other.capacity_bytes
            and self.active_bytes == other.active_bytes
            and self.peak_bytes == other.peak_bytes
            and self.refusals == other.refusals
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "TracingPartitionUsage(cap=",
            self.capacity_bytes,
            ", active=",
            self.active_bytes,
            ", peak=",
            self.peak_bytes,
            ", refusals=",
            self.refusals,
            ")",
        )


@fieldwise_init
struct TracingMemoryReport(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Per-partition memory telemetry inside consumer's dedicated `Region[TracingSeg]`.
    """

    var committed_bytes: Int
    var root_control_bytes: Int
    var partition_storage_bytes: Int
    var spans: TracingPartitionUsage
    var controls: TracingPartitionUsage
    var active_spans: Int
    var active_control_frames: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CTracingMemoryReport) -> Self:
        return Self(
            Int(raw.committed_bytes),
            Int(raw.root_control_bytes),
            Int(raw.partition_storage_bytes),
            TracingPartitionUsage.from_c(raw.spans),
            TracingPartitionUsage.from_c(raw.controls),
            Int(raw.active_spans),
            Int(raw.active_control_frames),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.committed_bytes == other.committed_bytes
            and self.root_control_bytes == other.root_control_bytes
            and self.partition_storage_bytes == other.partition_storage_bytes
            and self.spans == other.spans
            and self.controls == other.controls
            and self.active_spans == other.active_spans
            and self.active_control_frames == other.active_control_frames
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "TracingMemoryReport(committed=",
            self.committed_bytes,
            ", active_spans=",
            self.active_spans,
            ", active_frames=",
            self.active_control_frames,
            ")",
        )


@fieldwise_init
struct TracingRecordingStats(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Contract-verification counters from the built-in zero-allocation recording subscriber.
    """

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
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CTracingRecordingStats) -> Self:
        return Self(
            raw.spans_created,
            raw.spans_closed,
            raw.span_records,
            raw.events_emitted,
            raw.events_debug,
            raw.events_info,
            raw.events_warn,
            raw.events_error,
            raw.parent_links_observed,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.spans_created == other.spans_created
            and self.spans_closed == other.spans_closed
            and self.span_records == other.span_records
            and self.events_emitted == other.events_emitted
            and self.events_debug == other.events_debug
            and self.events_info == other.events_info
            and self.events_warn == other.events_warn
            and self.events_error == other.events_error
            and self.parent_links_observed == other.parent_links_observed
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "TracingRecordingStats(created=",
            self.spans_created,
            ", closed=",
            self.spans_closed,
            ", events=",
            self.events_emitted,
            ", parents=",
            self.parent_links_observed,
            ")",
        )


# ---------------------------------------------------------------------------
# 4. Shared owner, RustTracingBackend, RustTracingAdapter, RustLoggingAdapter
# ---------------------------------------------------------------------------


struct _TracingBackendOwner(Movable, UnsafeAuditedCapture):
    var ptr: c_size_t
    var max_annotation_bytes: Int
    var control_memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        ptr: c_size_t,
        max_annotation_bytes: Int,
        var control_memory: PreparedMemory,
    ):
        self.ptr = ptr
        self.max_annotation_bytes = max_annotation_bytes
        self.control_memory = control_memory^

    def __deinit__(deinit self):
        if self.ptr != c_size_t(0):
            ffi_tracing_backend_destroy(self.ptr)


struct RustTracingAdapter(Tracing, UnsafeAuditedCapture):
    """Genuine `effect.Tracing` implementation delegating to `crates/effect_tracing`.
    """

    comptime redacts = False
    comptime prepared = False
    var _owner: SharedSlot[_TracingBackendOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_TracingBackendOwner]):
        self._owner = owner^

    def redact_prepared(
        self, source: PreparedTraceContext, mut output: PreparedTraceAnnotations
    ) raises Defect:
        for idx in range(source.count()):
            if case .some((key_span, val_span)) = source.entry(idx):
                try:
                    output.push(key_span, val_span)
                except:
                    raise Defect.library(LibraryDefect.ProviderCapacityFull)

    def _start_with_packed_slice[
        ann_mut: Bool, //, ann_origin: Origin[mut=ann_mut]
    ](
        self,
        event: SpanStart,
        ann_slice: CTracingSlice[ann_origin],
    ) raises Defect -> Optional[SpanId]:
        var name_str = event.name.as_str()
        var name_slice = CTracingSlice.from_span(name_str.as_bytes())
        var parent_id = _optional_span_id_to_u64(event.parent)
        var started_ns = event.time.as_nanoseconds()
        var out_id = UInt64(0)
        var status = ffi_tracing_span_start(
            self._owner.value().ptr,
            name_slice,
            parent_id,
            ann_slice,
            started_ns,
            out_id,
        )
        _ = name_str
        _ = self._owner
        if status != TRACING_OK:
            raise TracingError.from_status(status).to_defect()
        if out_id == UInt64(0):
            return None
        return SpanId.from_u64(out_id)

    def _start_prepared_with_packed_slice[
        name_origin: ImmOrigin,
        context_origin: ImmOrigin,
        ann_mut: Bool,
        //,
        ann_origin: Origin[mut=ann_mut],
    ](
        self,
        event: PreparedSpanStart[name_origin, context_origin],
        ann_slice: CTracingSlice[ann_origin],
    ) raises Defect -> Optional[SpanId]:
        var name_slice = CTracingSlice.from_span(event.name.as_bytes())
        var parent_id = _optional_span_str_to_u64(event.parent())
        var started_ns = event.time.as_nanoseconds()
        var out_id = UInt64(0)
        var status = ffi_tracing_span_start(
            self._owner.value().ptr,
            name_slice,
            parent_id,
            ann_slice,
            started_ns,
            out_id,
        )
        _ = self._owner
        if status != TRACING_OK:
            raise TracingError.from_status(status).to_defect()
        if out_id == UInt64(0):
            return None
        return SpanId.from_u64(out_id)

    def start(self, event: SpanStart) raises Defect -> Optional[SpanId]:
        var max_bytes = self._owner.value().max_annotation_bytes
        var needed = _encoded_shared_annotations_bytes(
            event.annotations, max_bytes
        )
        if needed == 0:
            return self._start_with_packed_slice(event, CTracingSlice.empty())
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(needed)
        except err:
            raise Defect.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var packed_len = _pack_shared_annotations_into(
            event.annotations, scratch_span, max_bytes
        )
        var ann_span = scratch_span[0:packed_len]
        var result = self._start_with_packed_slice(
            event, CTracingSlice.from_span(ann_span)
        )
        _ = scratch^
        return result^

    def start_prepared[
        name_origin: ImmOrigin, context_origin: ImmOrigin
    ](
        self, event: PreparedSpanStart[name_origin, context_origin]
    ) raises Defect -> Optional[SpanId]:
        var max_bytes = self._owner.value().max_annotation_bytes
        var needed = _encoded_prepared_annotations_bytes(
            event.context(), max_bytes
        )
        if needed == 0:
            return self._start_prepared_with_packed_slice(
                event, CTracingSlice.empty()
            )
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(needed)
        except err:
            raise Defect.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var packed_len = _pack_prepared_annotations_into(
            event.context(), scratch_span, max_bytes
        )
        var ann_span = scratch_span[0:packed_len]
        var result = self._start_prepared_with_packed_slice(
            event, CTracingSlice.from_span(ann_span)
        )
        _ = scratch^
        return result^

    def finish(self, event: SpanFinish) raises Defect:
        var raw_id = event.id.try_to_u64().or_else(UInt64(0))
        var finished_ns = event.time.as_nanoseconds()
        var status = ffi_tracing_span_finish(
            self._owner.value().ptr,
            raw_id,
            SpanStatus.from_span_outcome(event.outcome).to_wire(),
            event.cleanup_failed,
            finished_ns,
        )
        _ = self._owner
        if status != TRACING_OK:
            raise TracingError.from_status(status).to_defect()


struct PreparedRustTracingAdapter(Tracing, UnsafeAuditedCapture):
    """Zero-heap prepared `effect.Tracing` adapter (`comptime prepared = True`).
    """

    comptime redacts = False
    comptime prepared = True
    var _owner: SharedSlot[_TracingBackendOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_TracingBackendOwner]):
        self._owner = owner^

    def redact_prepared(
        self, source: PreparedTraceContext, mut output: PreparedTraceAnnotations
    ) raises Defect:
        for idx in range(source.count()):
            if case .some((key_span, val_span)) = source.entry(idx):
                try:
                    output.push(key_span, val_span)
                except:
                    raise Defect.library(LibraryDefect.ProviderCapacityFull)

    def _start_prepared_with_packed_slice[
        name_origin: ImmOrigin,
        context_origin: ImmOrigin,
        ann_mut: Bool,
        //,
        ann_origin: Origin[mut=ann_mut],
    ](
        self,
        event: PreparedSpanStart[name_origin, context_origin],
        ann_slice: CTracingSlice[ann_origin],
    ) raises Defect -> Optional[SpanId]:
        var name_slice = CTracingSlice.from_span(event.name.as_bytes())
        var parent_id = _optional_span_str_to_u64(event.parent())
        var started_ns = event.time.as_nanoseconds()
        var out_id = UInt64(0)
        var status = ffi_tracing_span_start(
            self._owner.value().ptr,
            name_slice,
            parent_id,
            ann_slice,
            started_ns,
            out_id,
        )
        _ = self._owner
        if status != TRACING_OK:
            raise TracingError.from_status(status).to_defect()
        if out_id == UInt64(0):
            return None
        return SpanId.from_u64(out_id)

    def start_prepared[
        name_origin: ImmOrigin, context_origin: ImmOrigin
    ](
        self, event: PreparedSpanStart[name_origin, context_origin]
    ) raises Defect -> Optional[SpanId]:
        var max_bytes = self._owner.value().max_annotation_bytes
        var needed = _encoded_prepared_annotations_bytes(
            event.context(), max_bytes
        )
        if needed == 0:
            return self._start_prepared_with_packed_slice(
                event, CTracingSlice.empty()
            )
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(needed)
        except err:
            raise Defect.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var packed_len = _pack_prepared_annotations_into(
            event.context(), scratch_span, max_bytes
        )
        var ann_span = scratch_span[0:packed_len]
        var result = self._start_prepared_with_packed_slice(
            event, CTracingSlice.from_span(ann_span)
        )
        _ = scratch^
        return result^

    def finish(self, event: SpanFinish) raises Defect:
        var raw_id = event.id.try_to_u64().or_else(UInt64(0))
        var finished_ns = event.time.as_nanoseconds()
        var status = ffi_tracing_span_finish(
            self._owner.value().ptr,
            raw_id,
            SpanStatus.from_span_outcome(event.outcome).to_wire(),
            event.cleanup_failed,
            finished_ns,
        )
        _ = self._owner
        if status != TRACING_OK:
            raise TracingError.from_status(status).to_defect()


struct RustLoggingAdapter(Logging, UnsafeAuditedCapture):
    """Genuine `effect.Logging` implementation delegating to `crates/effect_tracing`.
    """

    comptime prepared = False
    var _owner: SharedSlot[_TracingBackendOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_TracingBackendOwner]):
        self._owner = owner^

    def redact(self, source: SharedAnnotations) raises Defect -> Annotations:
        var out = Annotations()
        for idx in range(source.count()):
            if case .some((key_span, val_span)) = source.entry(idx):
                out.values[String(key_span)] = String(val_span)
        return out^

    def _emit_with_packed_slice[
        ann_mut: Bool, //, ann_origin: Origin[mut=ann_mut]
    ](
        self,
        event: LogEvent,
        ann_slice: CTracingSlice[ann_origin],
    ) raises Defect:
        var msg_str = event.message.as_str()
        var msg_slice = CTracingSlice.from_span(msg_str.as_bytes())
        var parent_id = _optional_span_id_to_u64(event.context.span)
        var status = ffi_tracing_log_emit(
            self._owner.value().ptr,
            LogSeverity.from_effect_log_level(event.level).to_log_level_wire(),
            msg_slice,
            parent_id,
            ann_slice,
        )
        _ = msg_str
        _ = self._owner
        if status != TRACING_OK:
            raise TracingError.from_status(status).to_defect()

    def write(self, event: LogEvent) raises Defect:
        var max_bytes = self._owner.value().max_annotation_bytes
        var needed = _encoded_shared_annotations_bytes(
            event.context.annotations, max_bytes
        )
        if needed == 0:
            self._emit_with_packed_slice(event, CTracingSlice.empty())
            return
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(needed)
        except err:
            raise Defect.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var packed_len = _pack_shared_annotations_into(
            event.context.annotations, scratch_span, max_bytes
        )
        var ann_span = scratch_span[0:packed_len]
        self._emit_with_packed_slice(event, CTracingSlice.from_span(ann_span))
        _ = scratch^


struct PreparedRustLoggingAdapter(Logging, UnsafeAuditedCapture):
    """Zero-heap prepared `effect.Logging` adapter (`comptime prepared = True`).
    """

    comptime prepared = True
    var _owner: SharedSlot[_TracingBackendOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_TracingBackendOwner]):
        self._owner = owner^

    def redact_prepared(
        self, source: PreparedTraceContext, mut output: PreparedTraceAnnotations
    ) raises Defect:
        for idx in range(source.count()):
            if case .some((key_span, val_span)) = source.entry(idx):
                try:
                    output.push(key_span, val_span)
                except:
                    raise Defect.library(LibraryDefect.ProviderCapacityFull)

    def _emit_prepared_with_packed_slice[
        message_origin: ImmOrigin,
        context_origin: ImmOrigin,
        ann_mut: Bool,
        //,
        ann_origin: Origin[mut=ann_mut],
    ](
        self,
        event: PreparedLogEvent[message_origin, context_origin],
        ann_slice: CTracingSlice[ann_origin],
    ) raises Defect:
        var msg_slice = CTracingSlice.from_span(event.message.as_bytes())
        var parent_id = _optional_span_str_to_u64(event.context().span())
        var status = ffi_tracing_log_emit(
            self._owner.value().ptr,
            LogSeverity.from_effect_log_level(event.level).to_log_level_wire(),
            msg_slice,
            parent_id,
            ann_slice,
        )
        _ = self._owner
        if status != TRACING_OK:
            raise TracingError.from_status(status).to_defect()

    def write_prepared[
        message_origin: ImmOrigin, context_origin: ImmOrigin
    ](
        self, event: PreparedLogEvent[message_origin, context_origin]
    ) raises Defect:
        var max_bytes = self._owner.value().max_annotation_bytes
        var needed = _encoded_prepared_annotations_bytes(
            event.context(), max_bytes
        )
        if needed == 0:
            self._emit_prepared_with_packed_slice(event, CTracingSlice.empty())
            return
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(needed)
        except err:
            raise Defect.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var packed_len = _pack_prepared_annotations_into(
            event.context(), scratch_span, max_bytes
        )
        var ann_span = scratch_span[0:packed_len]
        self._emit_prepared_with_packed_slice(
            event, CTracingSlice.from_span(ann_span)
        )
        _ = scratch^


struct RustTracingBackend(Movable, UnsafeAuditedCapture):
    """Consumer-owned regional `effect_tracing` backend hosted inside `Region[TracingSeg]`.
    """

    var _owner: SharedSlot[_TracingBackendOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_TracingBackendOwner]):
        self._owner = owner^

    @staticmethod
    def _prepare_dispatch(
        tracing_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        budget: TracingSegmentBudget,
        capacity: TracingCapacity,
        dispatch_kind: UInt8,
        custom_dispatch_ptr: c_size_t,
    ) raises TracingError -> Self:
        assert_tracing_c_abi_layouts()
        capacity.validate()
        var vtable: CTracingAllocatorVTable
        try:
            vtable = _export_tracing_allocator(
                tracing_segment_allocator, control_memory
            )
        except err:
            raise TracingError.from_memory(err)
        var status = Int32(0)
        var raw = ffi_tracing_backend_create(
            vtable,
            CTracingSegmentBudget.from_config(budget),
            CTracingCapacity.from_config(capacity),
            dispatch_kind,
            custom_dispatch_ptr,
            status,
        )
        if raw == c_size_t(0) or status != TRACING_OK:
            raise TracingError.from_status(
                status if status != TRACING_OK else TracingError.DefectCode
            )
        var ctrl_clone: PreparedMemory
        try:
            ctrl_clone = control_memory.try_clone()
        except err:
            ffi_tracing_backend_destroy(raw)
            raise TracingError.from_memory(err)
        var owner_slot: SharedSlot[_TracingBackendOwner]
        try:
            owner_slot = (
                control_memory.reserve[_TracingBackendOwner]()
                .initialize(
                    _TracingBackendOwner(
                        raw, capacity.annotation_bytes, ctrl_clone^
                    )
                )
                .share()
            )
        except err:
            ffi_tracing_backend_destroy(raw)
            raise TracingError.from_memory(err)
        return Self(owner_slot^)

    @staticmethod
    def prepare(
        tracing_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        budget: TracingSegmentBudget,
        capacity: TracingCapacity,
    ) raises TracingError -> Self:
        """Prepare a tracing backend with `tracing::Dispatch::none()` inside `Region[TracingSeg]`.
        """
        return Self._prepare_dispatch(
            tracing_segment_allocator,
            control_memory,
            budget,
            capacity,
            TRACING_DISPATCH_NONE,
            c_size_t(0),
        )

    @staticmethod
    def prepare_recording(
        tracing_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        budget: TracingSegmentBudget,
        capacity: TracingCapacity,
    ) raises TracingError -> Self:
        """Prepare a tracing backend with the built-in zero-allocation recording subscriber.
        """
        return Self._prepare_dispatch(
            tracing_segment_allocator,
            control_memory,
            budget,
            capacity,
            TRACING_DISPATCH_RECORDING_TEST,
            c_size_t(0),
        )

    @staticmethod
    def prepare_with_dispatch(
        tracing_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        budget: TracingSegmentBudget,
        capacity: TracingCapacity,
        custom_dispatch_ptr: c_size_t,
    ) raises TracingError -> Self:
        """Prepare a tracing backend backed by a caller-supplied `*const tracing::Dispatch`.
        """
        return Self._prepare_dispatch(
            tracing_segment_allocator,
            control_memory,
            budget,
            capacity,
            TRACING_DISPATCH_CUSTOM,
            custom_dispatch_ptr,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def raw_handle(self) -> c_size_t:
        """Expose raw `*mut TracingBridgeHandle` for sibling Rust/Mojo bridges (`effect_otel`).
        """
        return self._owner.value().ptr

    def active_spans(self) -> Int:
        return ffi_tracing_active_spans(self._owner.value().ptr)

    def memory_report(self) raises TracingError -> TracingMemoryReport:
        var raw = CTracingMemoryReport.zeroed()
        var status = ffi_tracing_memory_usage(self._owner.value().ptr, raw)
        if status != TRACING_OK:
            raise TracingError.from_status(status)
        return TracingMemoryReport.from_c(raw)

    def recording_stats(self) raises TracingError -> TracingRecordingStats:
        var raw = CTracingRecordingStats.zeroed()
        var status = ffi_tracing_recording_stats(self._owner.value().ptr, raw)
        if status != TRACING_OK:
            raise TracingError.from_status(status)
        return TracingRecordingStats.from_c(raw)

    def tracing_adapter(self) raises MemoryError -> RustTracingAdapter:
        """Build a `RustTracingAdapter` conforming directly to `effect.Tracing`.
        """
        return RustTracingAdapter(self._owner.try_clone())

    def prepared_tracing_adapter(
        self,
    ) raises MemoryError -> PreparedRustTracingAdapter:
        """Build a zero-heap prepared `effect.Tracing` adapter (`comptime prepared = True`).
        """
        return PreparedRustTracingAdapter(self._owner.try_clone())

    def logging_adapter(self) raises MemoryError -> RustLoggingAdapter:
        """Build a `RustLoggingAdapter` conforming directly to `effect.Logging`.
        """
        return RustLoggingAdapter(self._owner.try_clone())

    def prepared_logging_adapter(
        self,
    ) raises MemoryError -> PreparedRustLoggingAdapter:
        """Build a zero-heap prepared `effect.Logging` adapter (`comptime prepared = True`).
        """
        return PreparedRustLoggingAdapter(self._owner.try_clone())

    def tracer(
        self, var diagnostics: Diagnostics, controls: PreparedMemory
    ) raises MemoryError -> Tracer[RustTracingAdapter]:
        """Construct a genuine `effect.Tracer[RustTracingAdapter]` in consumer `controls`.
        """
        return Tracer[RustTracingAdapter].new_with_start(
            diagnostics^, self.tracing_adapter(), controls
        )

    def prepared_tracer(
        self,
        var diagnostics: Diagnostics,
        var pool: PreparedTracePool,
        controls: PreparedMemory,
    ) raises MemoryError -> Tracer[PreparedRustTracingAdapter]:
        """Construct a zero-heap prepared `effect.Tracer[PreparedRustTracingAdapter]`.
        """
        return Tracer[PreparedRustTracingAdapter].new_prepared(
            controls,
            diagnostics^,
            pool^,
            self.prepared_tracing_adapter(),
        )

    def logger(
        self,
        minimum: LogLevel,
        var diagnostics: Diagnostics,
        controls: PreparedMemory,
    ) raises MemoryError -> Logger[RustLoggingAdapter]:
        """Construct a genuine `effect.Logger[RustLoggingAdapter]` in consumer `controls`.
        """
        return Logger[RustLoggingAdapter].new(
            minimum, diagnostics^, self.logging_adapter(), controls
        )

    def prepared_logger(
        self,
        minimum: LogLevel,
        var diagnostics: Diagnostics,
        var pool: PreparedTracePool,
        controls: PreparedMemory,
    ) raises MemoryError -> Logger[PreparedRustLoggingAdapter]:
        """Construct a zero-heap prepared `effect.Logger[PreparedRustLoggingAdapter]`.
        """
        return Logger[PreparedRustLoggingAdapter].new_prepared(
            controls,
            minimum,
            diagnostics^,
            pool^,
            self.prepared_logging_adapter(),
        )


# ---------------------------------------------------------------------------
# 5. Universal Effect[A, E, R] span combinator helper
# ---------------------------------------------------------------------------


@inline(.always)
def with_tracing_span[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasTracer & HasClock,
    on_memory: def(MemoryError) thin -> E,
](
    var body: Effect[A, E, R],
    name: StaticString,
    mut storage: PreparedMemory,
) -> Effect[A, E, R]:
    """Run `body` inside a named `effect.Tracing` span using consumer `R.tracer()` & `R.clock()`.
    """
    return with_span[A, E, R, on_memory](body^, TelemetryText(name), storage)


@inline(.always)
def with_tracing_span_with_storage[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasTracer & HasClock,
](
    var body: Effect[A, E, R],
    construction: EffectConstruction[E, R],
    name: StaticString,
) -> Effect[A, E, R]:
    """Run `body` inside a named `effect.Tracing` span using `EffectConstruction[E, R]`.
    """
    return with_span_with_storage[A, E, R](
        body^, construction, TelemetryText(name)
    )
