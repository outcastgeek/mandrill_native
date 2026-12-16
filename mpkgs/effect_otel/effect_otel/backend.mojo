"""OpenTelemetry backend, `effect.Tracing`/`effect.Logging` adapters, `HasOtel`, and `Otel` Effects.

Provides:
- `OtelTracingAdapter(Tracing)` & `OtelLoggingAdapter(Logging)` so standard `effect.Tracer`
  and `effect.Logger` execute directly over untouched `crates/effect_otel`.
- `OtelBackend` exposing spans, typed attributes, events, links, status, logs, metrics,
  and W3C propagation over the consumer's dedicated `Region[OtelSeg]`.
- `HasOtel(HasTracer, HasClock)` capability trait for universal `Effect[A, E, R]`.
- `Otel` namespace with lazy `Effect` combinators: `span`, `current_context`, `envelope`,
  `with_baggage`, `tag`, `tag_bool`, `tag_int`, `tag_number`, `attribute`, `event`,
  `event_with`, `status`, `link`, `record_metric`, `count`, and `log`.
"""

from std.collections import List
from std.ffi import c_size_t
from std.sys import size_of
from effect import (
    Annotations,
    BufferLease,
    Defect,
    Diagnostics,
    Effect,
    Exit,
    FailureReason,
    Finalization,
    HasClock,
    HasMemory,
    HasTracer,
    LibraryDefect,
    LogEvent,
    LogLevel,
    Logger,
    Logging,
    MemoryError,
    MetricSample,
    PreparedLogEvent,
    PreparedMemory,
    PreparedSpanStart,
    PreparedTraceAnnotations,
    PreparedTraceContext,
    PreparedTracePool,
    PrimaryOutcome,
    Refusal,
    RunContext,
    SharedAnnotations,
    SharedSlot,
    SpanFinish,
    SpanId,
    SpanOutcome,
    SpanStart,
    Tracer,
    Tracing,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import _GraphState
from effect.core.outcome import ProviderFailure
from effect.runtime.poll import ComposedOperation
from effect.runtime.trace import TraceContext
from .config import (
    OTEL_ATTR_BOOL,
    OTEL_ATTR_F64,
    OTEL_ATTR_I64,
    OTEL_ATTR_STRING,
    OTEL_SPAN_ID_BYTES,
    OTEL_SPAN_INTERNAL,
    OTEL_STATUS_ERROR,
    OTEL_STATUS_OK,
    OTEL_STATUS_UNSET,
    OTEL_TRACE_ID_BYTES,
)
from .context import (
    BaggageEntry,
    HeaderPair,
    OtelContext,
    OtelSpanContext,
    OtelSpanId,
    TraceId,
    _OtelBridgeOwner,
    _write_ne_f64,
    _write_ne_i64,
    _write_ne_word,
    _write_span_bytes,
)
from .errors import OtelError
from .ffi import (
    COtelSlice,
    COtelSpanContext,
    OTEL_OK,
    ffi_otel_active_spans,
    ffi_otel_log_emit,
    ffi_otel_span_attribute,
    ffi_otel_span_current_context,
    ffi_otel_span_event,
    ffi_otel_span_finish,
    ffi_otel_span_link,
    ffi_otel_span_start,
    ffi_otel_span_status,
)
from .metrics import (
    MetricDefinitionSpec,
    NATIVE_COUNTER_U64,
    OtelMetricRecorder,
)
from .providers import (
    OtelExportStats,
    OtelInMemoryStats,
    OtelMemoryReport,
    PreparedOwnedProviders,
    Propagation,
)

# ---------------------------------------------------------------------------
# 1. Span status, typed attributes, links, and options
# ---------------------------------------------------------------------------


@fieldwise_init
struct OtelSpanStatus(Copyable, Equatable, Movable, Writable):
    """OpenTelemetry span status (`Unset`, `Ok`, or `Error(description)`)."""

    var code: UInt8
    var description: String

    @staticmethod
    def unset() -> Self:
        return Self(OTEL_STATUS_UNSET, String(""))

    @staticmethod
    def ok() -> Self:
        return Self(OTEL_STATUS_OK, String(""))

    @staticmethod
    def error(description: String) -> Self:
        return Self(OTEL_STATUS_ERROR, description)

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code and self.description == other.description

    def write_to(self, mut writer: Some[Writer]):
        if self.code == OTEL_STATUS_OK:
            writer.write("OtelSpanStatus.Ok")
        elif self.code == OTEL_STATUS_ERROR:
            writer.write("OtelSpanStatus.Error(", self.description, ")")
        else:
            writer.write("OtelSpanStatus.Unset")


@fieldwise_init
struct OtelAttribute(Copyable, Equatable, Movable, Writable):
    """Typed OpenTelemetry attribute (`Bool`, `Int64`, `Float64`, or `String`).
    """

    var key: String
    var tag: UInt8
    var bool_val: Bool
    var i64_val: Int64
    var f64_val: Float64
    var str_val: String

    @staticmethod
    def bool_attr(key: String, value: Bool) -> Self:
        return Self(
            key, OTEL_ATTR_BOOL, value, Int64(0), Float64(0.0), String("")
        )

    @staticmethod
    def i64_attr(key: String, value: Int64) -> Self:
        return Self(key, OTEL_ATTR_I64, False, value, Float64(0.0), String(""))

    @staticmethod
    def f64_attr(key: String, value: Float64) -> Self:
        return Self(key, OTEL_ATTR_F64, False, Int64(0), value, String(""))

    @staticmethod
    def string_attr(key: String, value: String) -> Self:
        return Self(key, OTEL_ATTR_STRING, False, Int64(0), Float64(0.0), value)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.key == other.key
            and self.tag == other.tag
            and self.bool_val == other.bool_val
            and self.i64_val == other.i64_val
            and self.f64_val == other.f64_val
            and self.str_val == other.str_val
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write("OtelAttribute(", self.key, ")")


@fieldwise_init
struct OtelLink(Copyable, Movable):
    """Span link pointing to a target W3C `TraceId` + `OtelSpanId` with optional attributes.
    """

    var trace_id: TraceId
    var span_id: OtelSpanId
    var trace_flags: UInt8
    var is_remote: Bool
    var attributes: List[OtelAttribute]

    def __init__(
        out self,
        trace_id: TraceId,
        span_id: OtelSpanId,
        trace_flags: UInt8 = UInt8(1),
        is_remote: Bool = True,
    ):
        self.trace_id = trace_id.copy()
        self.span_id = span_id.copy()
        self.trace_flags = trace_flags
        self.is_remote = is_remote
        self.attributes = List[OtelAttribute]()


struct OtelSpanOptions(Movable, UnsafeAuditedCapture):
    """Configuration for `Otel.span` and `OtelBackend.start_span`."""

    var kind: UInt8
    var parent: Optional[OtelContext]
    var attributes: List[OtelAttribute]
    var links: List[OtelLink]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, kind: UInt8 = OTEL_SPAN_INTERNAL):
        self.kind = kind
        self.parent = None
        self.attributes = List[OtelAttribute]()
        self.links = List[OtelLink]()

    def with_kind(deinit self, kind: UInt8) -> Self:
        self.kind = kind
        return self^

    def with_parent(deinit self, var parent: OtelContext) -> Self:
        self.parent = parent^
        return self^

    def with_attribute(deinit self, var attr: OtelAttribute) -> Self:
        self.attributes.append(attr^)
        return self^

    def with_link(deinit self, var link: OtelLink) -> Self:
        self.links.append(link^)
        return self^

    def clone(self) raises OtelError -> Self:
        var out = OtelSpanOptions(self.kind)
        if self.parent:
            out.parent = self.parent.value().clone()
        for i in range(len(self.attributes)):
            out.attributes.append(self.attributes[i].copy())
        for i in range(len(self.links)):
            out.links.append(self.links[i].copy())
        return out^


# ---------------------------------------------------------------------------
# 2. Packing helpers (annotations, typed attributes, links, SpanId decoding)
# ---------------------------------------------------------------------------


def _optional_span_id_to_u64(maybe: Optional[SpanId]) -> UInt64:
    if case .some(ref span_id) = maybe:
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
        var maybe_pair = annotations.entry(idx)
        if not maybe_pair:
            continue
        var key_bytes = maybe_pair.value()[0].as_bytes()
        var val_bytes = maybe_pair.value()[1].as_bytes()
        var needed = 2 * WORD + len(key_bytes) + len(val_bytes)
        if needed > max_bytes - total:
            raise Defect.library(LibraryDefect.ProviderCapacityFull)
        total += needed
    return total


def _pack_shared_annotations_into(
    annotations: SharedAnnotations,
    dst: Span[mut=True, UInt8, _],
    max_bytes: Int,
    start: Int = 0,
) raises Defect -> Int:
    comptime WORD = size_of[c_size_t]()
    var dst_len = len(dst)
    if max_bytes < 0:
        raise Defect.from_memory(
            MemoryError(MemoryError.InvalidLayout, max_bytes, dst_len)
        )
    var count = annotations.count()
    var written = 0
    for idx in range(count):
        var maybe_pair = annotations.entry(idx)
        if not maybe_pair:
            continue
        var key_bytes = maybe_pair.value()[0].as_bytes()
        var val_bytes = maybe_pair.value()[1].as_bytes()
        var needed = 2 * WORD + len(key_bytes) + len(val_bytes)
        if needed > max_bytes - written:
            raise Defect.library(LibraryDefect.ProviderCapacityFull)
        if needed > dst_len - (start + written):
            raise Defect.from_memory(
                MemoryError(
                    MemoryError.ValueTooLarge, start + written + needed, dst_len
                )
            )
        var off = start + written
        off = _write_ne_word(dst, off, len(key_bytes))
        off = _write_span_bytes(dst, off, key_bytes)
        off = _write_ne_word(dst, off, len(val_bytes))
        off = _write_span_bytes(dst, off, val_bytes)
        written = off - start
    return written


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
        var maybe_pair = context.entry(idx)
        if not maybe_pair:
            continue
        var key_bytes = maybe_pair.value()[0].as_bytes()
        var val_bytes = maybe_pair.value()[1].as_bytes()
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
        var maybe_pair = context.entry(idx)
        if not maybe_pair:
            continue
        var key_bytes = maybe_pair.value()[0].as_bytes()
        var val_bytes = maybe_pair.value()[1].as_bytes()
        var needed = 2 * WORD + len(key_bytes) + len(val_bytes)
        if needed > max_bytes - offset:
            raise Defect.library(LibraryDefect.ProviderCapacityFull)
        if needed > dst_len - offset:
            raise Defect.from_memory(
                MemoryError(MemoryError.ValueTooLarge, offset + needed, dst_len)
            )
        offset = _write_ne_word(dst, offset, len(key_bytes))
        offset = _write_span_bytes(dst, offset, key_bytes)
        offset = _write_ne_word(dst, offset, len(val_bytes))
        offset = _write_span_bytes(dst, offset, val_bytes)
    return offset


def _encoded_attributes_bytes(
    attrs: List[OtelAttribute],
) raises OtelError -> Int:
    comptime WORD = size_of[c_size_t]()
    comptime I64_WIDTH = size_of[Int64]()
    comptime F64_WIDTH = size_of[Float64]()
    var total = 0
    for i in range(len(attrs)):
        var kb = attrs[i].key.as_bytes()
        var tag = attrs[i].tag
        var val_size: Int
        if tag == OTEL_ATTR_BOOL:
            val_size = 1
        elif tag == OTEL_ATTR_I64:
            val_size = I64_WIDTH
        elif tag == OTEL_ATTR_F64:
            val_size = F64_WIDTH
        elif tag == OTEL_ATTR_STRING:
            val_size = WORD + len(attrs[i].str_val.as_bytes())
        else:
            raise OtelError.invalid()
        total += WORD + len(kb) + 1 + val_size
    return total


def _pack_attributes_into(
    attrs: List[OtelAttribute],
    dst: Span[mut=True, UInt8, _],
    start: Int = 0,
) raises OtelError -> Int:
    comptime WORD = size_of[c_size_t]()
    comptime I64_WIDTH = size_of[Int64]()
    comptime F64_WIDTH = size_of[Float64]()
    var cap = len(dst)
    var offset = start
    for i in range(len(attrs)):
        var kb = attrs[i].key.as_bytes()
        var tag = attrs[i].tag
        var val_size: Int
        if tag == OTEL_ATTR_BOOL:
            val_size = 1
        elif tag == OTEL_ATTR_I64:
            val_size = I64_WIDTH
        elif tag == OTEL_ATTR_F64:
            val_size = F64_WIDTH
        elif tag == OTEL_ATTR_STRING:
            val_size = WORD + len(attrs[i].str_val.as_bytes())
        else:
            raise OtelError.invalid()
        var needed = WORD + len(kb) + 1 + val_size
        if needed > cap - offset:
            raise OtelError.from_memory(
                MemoryError(MemoryError.ValueTooLarge, offset + needed, cap)
            )
        offset = _write_ne_word(dst, offset, len(kb))
        offset = _write_span_bytes(dst, offset, kb)
        dst[offset] = tag
        offset += 1
        if tag == OTEL_ATTR_BOOL:
            dst[offset] = UInt8(1) if attrs[i].bool_val else UInt8(0)
            offset += 1
        elif tag == OTEL_ATTR_I64:
            offset = _write_ne_i64(dst, offset, attrs[i].i64_val)
        elif tag == OTEL_ATTR_F64:
            offset = _write_ne_f64(dst, offset, attrs[i].f64_val)
        else:
            var sb = attrs[i].str_val.as_bytes()
            offset = _write_ne_word(dst, offset, len(sb))
            offset = _write_span_bytes(dst, offset, sb)
    return offset - start


def _encoded_links_bytes(links: List[OtelLink]) raises OtelError -> Int:
    comptime WORD = size_of[c_size_t]()
    comptime LINK_HEADER_BYTES = OTEL_TRACE_ID_BYTES + OTEL_SPAN_ID_BYTES + 2 + WORD
    var total = 0
    for i in range(len(links)):
        var attr_len = _encoded_attributes_bytes(links[i].attributes)
        total += LINK_HEADER_BYTES + attr_len
    return total


def _pack_links_into(
    links: List[OtelLink],
    dst: Span[mut=True, UInt8, _],
    start: Int = 0,
) raises OtelError -> Int:
    comptime WORD = size_of[c_size_t]()
    comptime LINK_HEADER_BYTES = OTEL_TRACE_ID_BYTES + OTEL_SPAN_ID_BYTES + 2 + WORD
    var cap = len(dst)
    var offset = start
    for i in range(len(links)):
        var attr_len = _encoded_attributes_bytes(links[i].attributes)
        var needed = LINK_HEADER_BYTES + attr_len
        if needed > cap - offset:
            raise OtelError.from_memory(
                MemoryError(MemoryError.ValueTooLarge, offset + needed, cap)
            )
        var tid_span = Span(links[i].trace_id.bytes)
        var sid_span = Span(links[i].span_id.bytes)
        offset = _write_span_bytes(dst, offset, tid_span)
        offset = _write_span_bytes(dst, offset, sid_span)
        dst[offset] = links[i].trace_flags
        offset += 1
        dst[offset] = UInt8(1) if links[i].is_remote else UInt8(0)
        offset += 1
        offset = _write_ne_word(dst, offset, attr_len)
        var written_attrs = _pack_attributes_into(
            links[i].attributes, dst, offset
        )
        offset += written_attrs
    return offset - start


# ---------------------------------------------------------------------------
# 3. `effect.Tracing` and `effect.Logging` adapters
# ---------------------------------------------------------------------------


struct OtelTracingAdapter(Tracing, UnsafeAuditedCapture):
    """Genuine `effect.Tracing` implementation backed by untouched `crates/effect_otel`.
    """

    comptime redacts = False
    comptime prepared = False
    var _owner: SharedSlot[_OtelBridgeOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_OtelBridgeOwner]):
        self._owner = owner^

    def redact_prepared(
        self, source: PreparedTraceContext, mut output: PreparedTraceAnnotations
    ) raises Defect:
        for idx in range(source.count()):
            var pair = source.entry(idx)
            if pair:
                try:
                    output.push(pair.value()[0], pair.value()[1])
                except:
                    raise Defect.library(LibraryDefect.ProviderCapacityFull)

    def _start_with_ann_slice[
        ann_mut: Bool, //, ann_origin: Origin[mut=ann_mut]
    ](
        self, event: SpanStart, ann_slice: COtelSlice[ann_origin]
    ) raises Defect -> Optional[SpanId]:
        var name_str = event.name.as_str()
        var name_slice = COtelSlice.from_span(name_str.as_bytes())
        var parent_id = _optional_span_id_to_u64(event.parent)
        var envelope_ctx = c_size_t(0)
        if parent_id == UInt64(0):
            envelope_ctx = self._owner.value().current_envelope()
        var out_handle = UInt64(0)
        var out_ctx = COtelSpanContext.zeroed()
        var status = ffi_otel_span_start(
            self._owner.value().ptr,
            name_slice,
            OTEL_SPAN_INTERNAL,
            parent_id,
            envelope_ctx,
            ann_slice,
            COtelSlice.empty(),
            COtelSlice.empty(),
            out_handle,
            out_ctx,
        )
        _ = name_str
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status).to_defect()
        if out_handle == UInt64(0):
            return None
        return SpanId.from_u64(out_handle)

    def _start_prepared_with_ann_slice[
        name_origin: ImmOrigin,
        context_origin: ImmOrigin,
        ann_mut: Bool,
        //,
        ann_origin: Origin[mut=ann_mut],
    ](
        self,
        event: PreparedSpanStart[name_origin, context_origin],
        ann_slice: COtelSlice[ann_origin],
    ) raises Defect -> Optional[SpanId]:
        var name_slice = COtelSlice.from_span(event.name.as_bytes())
        var parent_id = _optional_span_str_to_u64(event.parent())
        var envelope_ctx = c_size_t(0)
        if parent_id == UInt64(0):
            envelope_ctx = self._owner.value().current_envelope()
        var out_handle = UInt64(0)
        var out_ctx = COtelSpanContext.zeroed()
        var status = ffi_otel_span_start(
            self._owner.value().ptr,
            name_slice,
            OTEL_SPAN_INTERNAL,
            parent_id,
            envelope_ctx,
            ann_slice,
            COtelSlice.empty(),
            COtelSlice.empty(),
            out_handle,
            out_ctx,
        )
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status).to_defect()
        if out_handle == UInt64(0):
            return None
        return SpanId.from_u64(out_handle)

    def start(self, event: SpanStart) raises Defect -> Optional[SpanId]:
        var max_bytes = self._owner.value().max_annotation_bytes
        var needed = _encoded_shared_annotations_bytes(
            event.annotations, max_bytes
        )
        if needed == 0:
            return self._start_with_ann_slice(event, COtelSlice.empty())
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
        var result = self._start_with_ann_slice(
            event, COtelSlice.from_span(ann_span)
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
            return self._start_prepared_with_ann_slice(
                event, COtelSlice.empty()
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
        var result = self._start_prepared_with_ann_slice(
            event, COtelSlice.from_span(ann_span)
        )
        _ = scratch^
        return result^

    def finish(self, event: SpanFinish) raises Defect:
        var raw_id = event.id.try_to_u64().or_else(UInt64(0))
        var status = ffi_otel_span_finish(
            self._owner.value().ptr,
            raw_id,
            UInt8(event.outcome.code),
            event.cleanup_failed,
        )
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status).to_defect()


struct PreparedOtelTracingAdapter(Tracing, UnsafeAuditedCapture):
    """Zero-heap prepared `effect.Tracing` adapter (`comptime prepared = True`).
    """

    comptime redacts = False
    comptime prepared = True
    var _owner: SharedSlot[_OtelBridgeOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_OtelBridgeOwner]):
        self._owner = owner^

    def redact_prepared(
        self, source: PreparedTraceContext, mut output: PreparedTraceAnnotations
    ) raises Defect:
        for idx in range(source.count()):
            var pair = source.entry(idx)
            if pair:
                try:
                    output.push(pair.value()[0], pair.value()[1])
                except:
                    raise Defect.library(LibraryDefect.ProviderCapacityFull)

    def _start_prepared_with_ann_slice[
        name_origin: ImmOrigin,
        context_origin: ImmOrigin,
        ann_mut: Bool,
        //,
        ann_origin: Origin[mut=ann_mut],
    ](
        self,
        event: PreparedSpanStart[name_origin, context_origin],
        ann_slice: COtelSlice[ann_origin],
    ) raises Defect -> Optional[SpanId]:
        var name_slice = COtelSlice.from_span(event.name.as_bytes())
        var parent_id = _optional_span_str_to_u64(event.parent())
        var envelope_ctx = c_size_t(0)
        if parent_id == UInt64(0):
            envelope_ctx = self._owner.value().current_envelope()
        var out_handle = UInt64(0)
        var out_ctx = COtelSpanContext.zeroed()
        var status = ffi_otel_span_start(
            self._owner.value().ptr,
            name_slice,
            OTEL_SPAN_INTERNAL,
            parent_id,
            envelope_ctx,
            ann_slice,
            COtelSlice.empty(),
            COtelSlice.empty(),
            out_handle,
            out_ctx,
        )
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status).to_defect()
        if out_handle == UInt64(0):
            return None
        return SpanId.from_u64(out_handle)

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
            return self._start_prepared_with_ann_slice(
                event, COtelSlice.empty()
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
        var result = self._start_prepared_with_ann_slice(
            event, COtelSlice.from_span(ann_span)
        )
        _ = scratch^
        return result^

    def finish(self, event: SpanFinish) raises Defect:
        var raw_id = event.id.try_to_u64().or_else(UInt64(0))
        var status = ffi_otel_span_finish(
            self._owner.value().ptr,
            raw_id,
            UInt8(event.outcome.code),
            event.cleanup_failed,
        )
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status).to_defect()


struct OtelLoggingAdapter(Logging, UnsafeAuditedCapture):
    """Genuine `effect.Logging` implementation emitting trace-correlated OTel log records.
    """

    comptime prepared = False
    var _owner: SharedSlot[_OtelBridgeOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_OtelBridgeOwner]):
        self._owner = owner^

    def redact(self, source: SharedAnnotations) raises Defect -> Annotations:
        var out = Annotations()
        for idx in range(source.count()):
            var pair = source.entry(idx)
            if pair:
                out.values[String(pair.value()[0])] = String(pair.value()[1])
        return out^

    def _write_with_ann_slice[
        ann_mut: Bool, //, ann_origin: Origin[mut=ann_mut]
    ](self, event: LogEvent, ann_slice: COtelSlice[ann_origin]) raises Defect:
        var msg_str = event.message.as_str()
        var msg_slice = COtelSlice.from_span(msg_str.as_bytes())
        var span_handle = _optional_span_id_to_u64(event.context.span)
        var envelope_ctx = c_size_t(0)
        if span_handle == UInt64(0):
            envelope_ctx = self._owner.value().current_envelope()
        var status = ffi_otel_log_emit(
            self._owner.value().ptr,
            UInt8(event.level.code),
            msg_slice,
            span_handle,
            envelope_ctx,
            ann_slice,
        )
        _ = msg_str
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status).to_defect()

    def write(self, event: LogEvent) raises Defect:
        var max_bytes = self._owner.value().max_annotation_bytes
        var needed = _encoded_shared_annotations_bytes(
            event.context.annotations, max_bytes
        )
        if needed == 0:
            self._write_with_ann_slice(event, COtelSlice.empty())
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
        self._write_with_ann_slice(event, COtelSlice.from_span(ann_span))
        _ = scratch^


struct PreparedOtelLoggingAdapter(Logging, UnsafeAuditedCapture):
    """Zero-heap prepared `effect.Logging` adapter (`comptime prepared = True`).
    """

    comptime prepared = True
    var _owner: SharedSlot[_OtelBridgeOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_OtelBridgeOwner]):
        self._owner = owner^

    def redact_prepared(
        self, source: PreparedTraceContext, mut output: PreparedTraceAnnotations
    ) raises Defect:
        for idx in range(source.count()):
            var pair = source.entry(idx)
            if pair:
                try:
                    output.push(pair.value()[0], pair.value()[1])
                except:
                    raise Defect.library(LibraryDefect.ProviderCapacityFull)

    def _write_prepared_with_ann_slice[
        message_origin: ImmOrigin,
        context_origin: ImmOrigin,
        ann_mut: Bool,
        //,
        ann_origin: Origin[mut=ann_mut],
    ](
        self,
        event: PreparedLogEvent[message_origin, context_origin],
        ann_slice: COtelSlice[ann_origin],
    ) raises Defect:
        var msg_slice = COtelSlice.from_span(event.message.as_bytes())
        var span_handle = _optional_span_str_to_u64(event.context().span())
        var envelope_ctx = c_size_t(0)
        if span_handle == UInt64(0):
            envelope_ctx = self._owner.value().current_envelope()
        var status = ffi_otel_log_emit(
            self._owner.value().ptr,
            UInt8(event.level.code),
            msg_slice,
            span_handle,
            envelope_ctx,
            ann_slice,
        )
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status).to_defect()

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
            self._write_prepared_with_ann_slice(event, COtelSlice.empty())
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
        self._write_prepared_with_ann_slice(
            event, COtelSlice.from_span(ann_span)
        )
        _ = scratch^


# ---------------------------------------------------------------------------
# 4. OtelBackend & Imperative Active Span Handle
# ---------------------------------------------------------------------------


struct OtelActiveSpan(Movable):
    """Move-only handle to a live OpenTelemetry span; retires cleanly in `__deinit__`.
    """

    var _owner: SharedSlot[_OtelBridgeOwner]
    var handle: UInt64
    var span_context: OtelSpanContext
    var _finished: Bool

    def __init__(
        out self,
        var owner: SharedSlot[_OtelBridgeOwner],
        handle: UInt64,
        var span_context: OtelSpanContext,
    ):
        self._owner = owner^
        self.handle = handle
        self.span_context = span_context^
        self._finished = False

    def __deinit__(deinit self):
        if not self._finished and self.handle != UInt64(0):
            _ = ffi_otel_span_finish(
                self._owner.value().ptr,
                self.handle,
                UInt8(SpanOutcome.abandoned.code),
                False,
            )
        _ = self._owner^

    def effect_span_id(self) -> SpanId:
        return SpanId.from_u64(self.handle)

    def tag(self, key: String, value: String) raises OtelError:
        self.attribute(OtelAttribute.string_attr(key, value))

    def tag_bool(self, key: String, value: Bool) raises OtelError:
        self.attribute(OtelAttribute.bool_attr(key, value))

    def tag_int(self, key: String, value: Int64) raises OtelError:
        self.attribute(OtelAttribute.i64_attr(key, value))

    def tag_number(self, key: String, value: Float64) raises OtelError:
        self.attribute(OtelAttribute.f64_attr(key, value))

    def attribute(self, attr: OtelAttribute) raises OtelError:
        var ks = COtelSlice.from_span(attr.key.as_bytes())
        var ss = COtelSlice.from_span(attr.str_val.as_bytes())
        var status = ffi_otel_span_attribute(
            self._owner.value().ptr,
            self.handle,
            ks,
            attr.tag,
            attr.bool_val,
            attr.i64_val,
            attr.f64_val,
            ss,
        )
        _ = attr
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status)

    def event(self, name: String) raises OtelError:
        var ns = COtelSlice.from_span(name.as_bytes())
        var status = ffi_otel_span_event(
            self._owner.value().ptr, self.handle, ns, COtelSlice.empty()
        )
        _ = name
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status)

    def _event_with_slice[
        attr_mut: Bool, //, attr_origin: Origin[mut=attr_mut]
    ](self, name: String, attr_slice: COtelSlice[attr_origin]) raises OtelError:
        var ns = COtelSlice.from_span(name.as_bytes())
        var status = ffi_otel_span_event(
            self._owner.value().ptr,
            self.handle,
            ns,
            attr_slice,
        )
        _ = name
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status)

    def event_with(
        self, name: String, attrs: List[OtelAttribute]
    ) raises OtelError:
        var needed = _encoded_attributes_bytes(attrs)
        if needed == 0:
            self._event_with_slice(name, COtelSlice.empty())
            return
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(needed)
        except err:
            raise OtelError.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var packed_len = _pack_attributes_into(attrs, scratch_span)
        var attr_span = scratch_span[0:packed_len]
        self._event_with_slice(name, COtelSlice.from_span(attr_span))
        _ = scratch^

    def status(self, span_status: OtelSpanStatus) raises OtelError:
        var ds = COtelSlice.from_span(span_status.description.as_bytes())
        var st = ffi_otel_span_status(
            self._owner.value().ptr, self.handle, span_status.code, ds
        )
        _ = span_status
        _ = self._owner
        if st != OTEL_OK:
            raise OtelError.from_status(st)

    def _link_with_slice[
        attr_mut: Bool, //, attr_origin: Origin[mut=attr_mut]
    ](
        self, link_val: OtelLink, attr_slice: COtelSlice[attr_origin]
    ) raises OtelError:
        var tid = link_val.trace_id.bytes.copy()
        var sid = link_val.span_id.bytes.copy()
        var st = ffi_otel_span_link(
            self._owner.value().ptr,
            self.handle,
            Pointer(to=tid[0]),
            Pointer(to=sid[0]),
            link_val.trace_flags,
            link_val.is_remote,
            attr_slice,
        )
        _ = tid
        _ = sid
        _ = self._owner
        if st != OTEL_OK:
            raise OtelError.from_status(st)

    def link(self, link_val: OtelLink) raises OtelError:
        var needed = _encoded_attributes_bytes(link_val.attributes)
        if needed == 0:
            self._link_with_slice(link_val, COtelSlice.empty())
            return
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(needed)
        except err:
            raise OtelError.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var packed_len = _pack_attributes_into(
            link_val.attributes, scratch_span
        )
        var attr_span = scratch_span[0:packed_len]
        self._link_with_slice(link_val, COtelSlice.from_span(attr_span))
        _ = scratch^

    def current_context(self) raises OtelError -> OtelContext:
        var cloned_owner: SharedSlot[_OtelBridgeOwner]
        try:
            cloned_owner = self._owner.try_clone()
        except err:
            raise OtelError.from_memory(err)
        var status = Int32(0)
        var ptr = ffi_otel_span_current_context(
            self._owner.value().ptr, self.handle, status
        )
        _ = self._owner
        if status != OTEL_OK or ptr == c_size_t(0):
            raise OtelError.from_status(
                status if status != OTEL_OK else OtelError.DefectCode
            )
        return OtelContext(owner=cloned_owner^, raw_owned=ptr)

    def log(self, level: LogLevel, message: String) raises OtelError:
        var ms = COtelSlice.from_span(message.as_bytes())
        var status = ffi_otel_log_emit(
            self._owner.value().ptr,
            UInt8(level.code),
            ms,
            self.handle,
            c_size_t(0),
            COtelSlice.empty(),
        )
        _ = message
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status)

    def finish(
        deinit self,
        outcome: SpanOutcome = SpanOutcome.succeeded,
        cleanup_failed: Bool = False,
    ) raises OtelError:
        var status = ffi_otel_span_finish(
            self._owner.value().ptr,
            self.handle,
            UInt8(outcome.code),
            cleanup_failed,
        )
        _ = self._owner^
        if status != OTEL_OK:
            raise OtelError.from_status(status)


struct OtelBackend(Movable, UnsafeAuditedCapture):
    """OpenTelemetry signal, metric, log, and propagation backend bound to `Region[OtelSeg]`.
    """

    var _owner: SharedSlot[_OtelBridgeOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_OtelBridgeOwner]):
        self._owner = owner^

    @staticmethod
    def from_providers(
        providers: PreparedOwnedProviders,
    ) raises MemoryError -> Self:
        return Self(providers._share_owner())

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def _share_owner(self) raises MemoryError -> SharedSlot[_OtelBridgeOwner]:
        return self._owner.try_clone()

    def raw_handle(self) -> c_size_t:
        return self._owner.value().ptr

    def empty_context(self) raises OtelError -> OtelContext:
        """Allocate an empty regional `OtelContext` inside `otel.carriers`."""
        return OtelContext._empty_with_owner(self._owner)

    def clone_borrowed_context(
        self, raw_borrowed: c_size_t
    ) raises OtelError -> OtelContext:
        """Clone a borrowed native `OtelContext` pointer into `otel.carriers`.
        """
        return OtelContext._from_borrowed_with_owner(self._owner, raw_borrowed)

    def _swap_poll_envelope(self, next_ctx: c_size_t) -> c_size_t:
        return self._owner.value().swap_envelope(next_ctx)

    def _current_poll_envelope(self) -> c_size_t:
        return self._owner.value().current_envelope()

    def _with_baggage(
        self, base: OtelContext, entries: List[BaggageEntry]
    ) raises OtelError -> OtelContext:
        return base.with_baggage_in(entries, self._owner.value().control_memory)

    def tracing_adapter(self) raises MemoryError -> OtelTracingAdapter:
        return OtelTracingAdapter(self._owner.try_clone())

    def prepared_tracing_adapter(
        self,
    ) raises MemoryError -> PreparedOtelTracingAdapter:
        return PreparedOtelTracingAdapter(self._owner.try_clone())

    def logging_adapter(self) raises MemoryError -> OtelLoggingAdapter:
        return OtelLoggingAdapter(self._owner.try_clone())

    def prepared_logging_adapter(
        self,
    ) raises MemoryError -> PreparedOtelLoggingAdapter:
        return PreparedOtelLoggingAdapter(self._owner.try_clone())

    def tracer(
        self, var diagnostics: Diagnostics, controls: PreparedMemory
    ) raises MemoryError -> Tracer[OtelTracingAdapter]:
        return Tracer[OtelTracingAdapter].new_with_start(
            diagnostics^, self.tracing_adapter(), controls
        )

    def prepared_tracer(
        self,
        var diagnostics: Diagnostics,
        var pool: PreparedTracePool,
        controls: PreparedMemory,
    ) raises MemoryError -> Tracer[PreparedOtelTracingAdapter]:
        return Tracer[PreparedOtelTracingAdapter].new_prepared(
            controls, diagnostics^, pool^, self.prepared_tracing_adapter()
        )

    def logger(
        self,
        minimum: LogLevel,
        var diagnostics: Diagnostics,
        controls: PreparedMemory,
    ) raises MemoryError -> Logger[OtelLoggingAdapter]:
        return Logger[OtelLoggingAdapter].new(
            minimum, diagnostics^, self.logging_adapter(), controls
        )

    def prepared_logger(
        self,
        minimum: LogLevel,
        var diagnostics: Diagnostics,
        var pool: PreparedTracePool,
        controls: PreparedMemory,
    ) raises MemoryError -> Logger[PreparedOtelLoggingAdapter]:
        return Logger[PreparedOtelLoggingAdapter].new_prepared(
            controls,
            minimum,
            diagnostics^,
            pool^,
            self.prepared_logging_adapter(),
        )

    def metric_recorder(self) raises MemoryError -> OtelMetricRecorder:
        return OtelMetricRecorder(self._owner.try_clone())

    def propagation(self) raises MemoryError -> Propagation:
        return Propagation(self._owner.try_clone())

    def active_spans(self) -> Int:
        return ffi_otel_active_spans(self._owner.value().ptr)

    def _start_span_with_slices[
        slice_origin: ImmOrigin
    ](
        self,
        name: String,
        kind: UInt8,
        parent_span_handle: UInt64,
        parent_ctx: c_size_t,
        attr_slice: COtelSlice[slice_origin],
        link_slice: COtelSlice[slice_origin],
    ) raises OtelError -> OtelActiveSpan:
        var cloned_owner: SharedSlot[_OtelBridgeOwner]
        try:
            cloned_owner = self._owner.try_clone()
        except err:
            raise OtelError.from_memory(err)
        var ns = COtelSlice.from_span(name.as_bytes())
        var out_handle = UInt64(0)
        var out_ctx = COtelSpanContext.zeroed()
        var status = ffi_otel_span_start(
            self._owner.value().ptr,
            ns,
            kind,
            parent_span_handle,
            parent_ctx,
            COtelSlice.empty(),
            attr_slice,
            link_slice,
            out_handle,
            out_ctx,
        )
        _ = name
        _ = self._owner
        if status != OTEL_OK or out_handle == UInt64(0):
            raise OtelError.from_status(
                status if status != OTEL_OK else OtelError.DefectCode
            )
        return OtelActiveSpan(
            cloned_owner^, out_handle, OtelSpanContext.from_c(out_ctx)
        )

    def start_span(
        self,
        name: String,
        kind: UInt8 = OTEL_SPAN_INTERNAL,
        parent_span_handle: UInt64 = UInt64(0),
        parent_ctx: c_size_t = c_size_t(0),
        attributes: List[OtelAttribute] = List[OtelAttribute](),
        links: List[OtelLink] = List[OtelLink](),
    ) raises OtelError -> OtelActiveSpan:
        """Start an imperative OpenTelemetry span backed by `OtelSpanTable`."""
        var attr_needed = _encoded_attributes_bytes(attributes)
        var link_needed = _encoded_links_bytes(links)
        var total_needed = attr_needed + link_needed
        if total_needed == 0:
            return self._start_span_with_slices(
                name,
                kind,
                parent_span_handle,
                parent_ctx,
                COtelSlice.empty(),
                COtelSlice.empty(),
            )
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(
                total_needed
            )
        except err:
            raise OtelError.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var attr_len = _pack_attributes_into(attributes, scratch_span, 0)
        var link_len = _pack_links_into(links, scratch_span, attr_len)
        var imm_scratch = scratch_span.as_imm()
        var attr_span = imm_scratch[0:attr_len]
        var link_span = imm_scratch[attr_len : attr_len + link_len]
        var active = self._start_span_with_slices(
            name,
            kind,
            parent_span_handle,
            parent_ctx,
            COtelSlice.from_span(attr_span),
            COtelSlice.from_span(link_span),
        )
        _ = scratch^
        return active^

    def _start_span_raw_with_slices[
        slice_origin: ImmOrigin
    ](
        self,
        name: String,
        kind: UInt8,
        parent_span_handle: UInt64,
        parent_ctx: c_size_t,
        ann_slice: COtelSlice[slice_origin],
        attr_slice: COtelSlice[slice_origin],
        link_slice: COtelSlice[slice_origin],
    ) raises OtelError -> UInt64:
        var ns = COtelSlice.from_span(name.as_bytes())
        var out_handle = UInt64(0)
        var out_ctx = COtelSpanContext.zeroed()
        var status = ffi_otel_span_start(
            self._owner.value().ptr,
            ns,
            kind,
            parent_span_handle,
            parent_ctx,
            ann_slice,
            attr_slice,
            link_slice,
            out_handle,
            out_ctx,
        )
        _ = name
        _ = self._owner
        if status != OTEL_OK or out_handle == UInt64(0):
            raise OtelError.from_status(
                status if status != OTEL_OK else OtelError.DefectCode
            )
        return out_handle

    def start_span_raw(
        self,
        name: String,
        kind: UInt8,
        parent_span_handle: UInt64,
        parent_ctx: c_size_t,
        annotations: SharedAnnotations,
        attributes: List[OtelAttribute],
        links: List[OtelLink],
    ) raises OtelError -> UInt64:
        var max_ann = self._owner.value().max_annotation_bytes
        var ann_needed: Int
        try:
            ann_needed = _encoded_shared_annotations_bytes(annotations, max_ann)
        except:
            raise OtelError.from_status(OtelError.MemoryTooLarge)
        var attr_needed = _encoded_attributes_bytes(attributes)
        var link_needed = _encoded_links_bytes(links)
        var total_needed = ann_needed + attr_needed + link_needed
        if total_needed == 0:
            return self._start_span_raw_with_slices(
                name,
                kind,
                parent_span_handle,
                parent_ctx,
                COtelSlice.empty(),
                COtelSlice.empty(),
                COtelSlice.empty(),
            )
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(
                total_needed
            )
        except err:
            raise OtelError.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var ann_len: Int
        try:
            ann_len = _pack_shared_annotations_into(
                annotations, scratch_span, max_ann, 0
            )
        except:
            _ = scratch^
            raise OtelError.from_status(OtelError.MemoryTooLarge)
        var attr_len = _pack_attributes_into(attributes, scratch_span, ann_len)
        var link_len = _pack_links_into(links, scratch_span, ann_len + attr_len)
        var imm_scratch = scratch_span.as_imm()
        var ann_span = imm_scratch[0:ann_len]
        var attr_span = imm_scratch[ann_len : ann_len + attr_len]
        var link_span = imm_scratch[
            ann_len + attr_len : ann_len + attr_len + link_len
        ]
        var out_handle = self._start_span_raw_with_slices(
            name,
            kind,
            parent_span_handle,
            parent_ctx,
            COtelSlice.from_span(ann_span),
            COtelSlice.from_span(attr_span),
            COtelSlice.from_span(link_span),
        )
        _ = scratch^
        return out_handle

    def finish_span_raw(
        self,
        span_handle: UInt64,
        outcome: SpanOutcome = SpanOutcome.succeeded,
        cleanup_failed: Bool = False,
    ) raises OtelError:
        var status = ffi_otel_span_finish(
            self._owner.value().ptr,
            span_handle,
            UInt8(outcome.code),
            cleanup_failed,
        )
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status)

    def span_attribute(
        self, span_handle: UInt64, attr: OtelAttribute
    ) raises OtelError:
        var ks = COtelSlice.from_span(attr.key.as_bytes())
        var ss = COtelSlice.from_span(attr.str_val.as_bytes())
        var status = ffi_otel_span_attribute(
            self._owner.value().ptr,
            span_handle,
            ks,
            attr.tag,
            attr.bool_val,
            attr.i64_val,
            attr.f64_val,
            ss,
        )
        _ = attr
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status)

    def _span_event_with_slice[
        attr_mut: Bool, //, attr_origin: Origin[mut=attr_mut]
    ](
        self,
        span_handle: UInt64,
        name: String,
        attr_slice: COtelSlice[attr_origin],
    ) raises OtelError:
        var ns = COtelSlice.from_span(name.as_bytes())
        var status = ffi_otel_span_event(
            self._owner.value().ptr,
            span_handle,
            ns,
            attr_slice,
        )
        _ = name
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status)

    def span_event(
        self,
        span_handle: UInt64,
        name: String,
        attrs: List[OtelAttribute] = List[OtelAttribute](),
    ) raises OtelError:
        var needed = _encoded_attributes_bytes(attrs)
        if needed == 0:
            self._span_event_with_slice(span_handle, name, COtelSlice.empty())
            return
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(needed)
        except err:
            raise OtelError.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var packed_len = _pack_attributes_into(attrs, scratch_span)
        var attr_span = scratch_span[0:packed_len]
        self._span_event_with_slice(
            span_handle, name, COtelSlice.from_span(attr_span)
        )
        _ = scratch^

    def span_status(
        self, span_handle: UInt64, span_status: OtelSpanStatus
    ) raises OtelError:
        var ds = COtelSlice.from_span(span_status.description.as_bytes())
        var st = ffi_otel_span_status(
            self._owner.value().ptr, span_handle, span_status.code, ds
        )
        _ = span_status
        _ = self._owner
        if st != OTEL_OK:
            raise OtelError.from_status(st)

    def _span_link_with_slice[
        attr_mut: Bool, //, attr_origin: Origin[mut=attr_mut]
    ](
        self,
        span_handle: UInt64,
        link_val: OtelLink,
        attr_slice: COtelSlice[attr_origin],
    ) raises OtelError:
        var tid = link_val.trace_id.bytes.copy()
        var sid = link_val.span_id.bytes.copy()
        var st = ffi_otel_span_link(
            self._owner.value().ptr,
            span_handle,
            Pointer(to=tid[0]),
            Pointer(to=sid[0]),
            link_val.trace_flags,
            link_val.is_remote,
            attr_slice,
        )
        _ = tid
        _ = sid
        _ = self._owner
        if st != OTEL_OK:
            raise OtelError.from_status(st)

    def span_link(
        self, span_handle: UInt64, link_val: OtelLink
    ) raises OtelError:
        var needed = _encoded_attributes_bytes(link_val.attributes)
        if needed == 0:
            self._span_link_with_slice(
                span_handle, link_val, COtelSlice.empty()
            )
            return
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(needed)
        except err:
            raise OtelError.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var packed_len = _pack_attributes_into(
            link_val.attributes, scratch_span
        )
        var attr_span = scratch_span[0:packed_len]
        self._span_link_with_slice(
            span_handle, link_val, COtelSlice.from_span(attr_span)
        )
        _ = scratch^

    def span_current_context(
        self, span_handle: UInt64
    ) raises OtelError -> OtelContext:
        var cloned_owner: SharedSlot[_OtelBridgeOwner]
        try:
            cloned_owner = self._owner.try_clone()
        except err:
            raise OtelError.from_memory(err)
        var status = Int32(0)
        var ptr = ffi_otel_span_current_context(
            self._owner.value().ptr, span_handle, status
        )
        _ = self._owner
        if status != OTEL_OK or ptr == c_size_t(0):
            raise OtelError.from_status(
                status if status != OTEL_OK else OtelError.DefectCode
            )
        return OtelContext(owner=cloned_owner^, raw_owned=ptr)

    def emit_log(
        self,
        level: LogLevel,
        message: String,
        span_handle: UInt64 = UInt64(0),
        envelope_ctx: c_size_t = c_size_t(0),
    ) raises OtelError:
        var ms = COtelSlice.from_span(message.as_bytes())
        var status = ffi_otel_log_emit(
            self._owner.value().ptr,
            UInt8(level.code),
            ms,
            span_handle,
            envelope_ctx,
            COtelSlice.empty(),
        )
        _ = message
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status)

    def _emit_log_with_ann_slice[
        ann_mut: Bool, //, ann_origin: Origin[mut=ann_mut]
    ](
        self,
        level: LogLevel,
        message: String,
        span_handle: UInt64,
        envelope_ctx: c_size_t,
        ann_slice: COtelSlice[ann_origin],
    ) raises OtelError:
        var ms = COtelSlice.from_span(message.as_bytes())
        var status = ffi_otel_log_emit(
            self._owner.value().ptr,
            UInt8(level.code),
            ms,
            span_handle,
            envelope_ctx,
            ann_slice,
        )
        _ = message
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status)

    def emit_log_with_annotations(
        self,
        level: LogLevel,
        message: String,
        span_handle: UInt64,
        envelope_ctx: c_size_t,
        annotations: SharedAnnotations,
    ) raises OtelError:
        var max_ann = self._owner.value().max_annotation_bytes
        var needed: Int
        try:
            needed = _encoded_shared_annotations_bytes(annotations, max_ann)
        except:
            raise OtelError.from_status(OtelError.MemoryTooLarge)
        if needed == 0:
            self._emit_log_with_ann_slice(
                level,
                message,
                span_handle,
                envelope_ctx,
                COtelSlice.empty(),
            )
            return
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(needed)
        except err:
            raise OtelError.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var ann_len: Int
        try:
            ann_len = _pack_shared_annotations_into(
                annotations, scratch_span, max_ann
            )
        except:
            _ = scratch^
            raise OtelError.from_status(OtelError.MemoryTooLarge)
        var ann_span = scratch_span[0:ann_len]
        self._emit_log_with_ann_slice(
            level,
            message,
            span_handle,
            envelope_ctx,
            COtelSlice.from_span(ann_span),
        )
        _ = scratch^


# ---------------------------------------------------------------------------
# 5. Composable `HasOtel` Capability Trait
# ---------------------------------------------------------------------------


trait HasOtel(HasClock, HasTracer):
    """Supplies the prepared `OtelBackend` on the application's single universal `R` bag.
    """

    def otel(ref self) -> ref[self] OtelBackend:
        ...


# ---------------------------------------------------------------------------
# 6. `Otel` Effect Combinators (mirroring `crates/effect_otel::Otel`)
# ---------------------------------------------------------------------------

comptime _DEFECT_SPAN_OWNER_LOST = 5505
comptime _DEFECT_SPAN_DRIVER_LOST = 5506
comptime _DEFECT_ENVELOPE_OWNER_LOST = 5507
comptime _DEFECT_ENVELOPE_DRIVER_LOST = 5508
comptime _DEFECT_BAGGAGE_OWNER_LOST = 5509
comptime _DEFECT_BAGGAGE_DRIVER_LOST = 5510


def _otel_span_reason[
    E: Movable & Deinitable
](reason: FailureReason[E]) -> Tuple[SpanOutcome, Bool]:
    def expected(error: E) -> Tuple[SpanOutcome, Bool]:
        return (.failed, False)

    def refused(error: Refusal) -> Tuple[SpanOutcome, Bool]:
        return (.defected, False)

    def interrupted() -> Tuple[SpanOutcome, Bool]:
        return (.interrupted, False)

    def provider(error: ProviderFailure) -> Tuple[SpanOutcome, Bool]:
        return (.defected, False)

    def defect(error: Defect) -> Tuple[SpanOutcome, Bool]:
        return (.defected, False)

    def finalized(error: Finalization[E]) -> Tuple[SpanOutcome, Bool]:
        var outcome = SpanOutcome.succeeded
        if error.primary.is_failure():
            outcome = .failed
        elif error.primary.is_interrupted():
            outcome = .interrupted
        elif not error.primary.is_success():
            outcome = .defected
        return (outcome, True)

    return reason.visit(
        expected, refused, interrupted, provider, defect, finalized
    )


struct _OtelSpanCapture[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasOtel,
](Movable, UnsafeAuditedCapture):
    var body: Effect[Self.A, Self.E, Self.R]
    var name: String
    var options: OtelSpanOptions

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Effect[Self.A, Self.E, Self.R]]()

    def __init__(
        out self,
        var body: Effect[Self.A, Self.E, Self.R],
        var name: String,
        var options: OtelSpanOptions,
    ):
        self.body = body^
        self.name = name^
        self.options = options^


struct _OtelSpanOperation[
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    R: HasMemory & HasOtel,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    var body: Optional[Effect[Self.A, Self.ErrorType, Self.R]]
    var cursor: Optional[_GraphState[Self.A, Self.ErrorType, Self.R]]
    var trace: Optional[TraceContext]
    var loss_context: Optional[RunContext]
    var failure: Optional[FailureReason[Self.ErrorType]]
    var environment: Pointer[Self.R, MutUntrackedOrigin]
    var root: Int
    var done: Bool
    var began: Bool
    var span_name: String
    var options: OtelSpanOptions
    var span_handle: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Effect[Self.A, Self.ErrorType, Self.R]]()
        require_owned_capture[TraceContext]()

    def __init__(
        out self,
        *,
        unsafe_environment: Pointer[Self.R, MutUntrackedOrigin],
        var name: String,
        var options: OtelSpanOptions,
    ):
        self.body = None
        self.cursor = None
        self.trace = None
        self.loss_context = None
        self.failure = None
        self.environment = unsafe_environment
        self.root = unsafe_environment[].memory()._allocation_identity()
        self.done = False
        self.began = False
        self.span_name = name^
        self.options = options^
        self.span_handle = UInt64(0)

    def __deinit__(deinit self):
        self._finish(.abandoned, False)
        _ = self.cursor^
        _ = self.body^

    def _finish(mut self, outcome: SpanOutcome, cleanup_failed: Bool):
        if self.span_handle != UInt64(0):
            var h = self.span_handle
            self.span_handle = UInt64(0)
            try:
                self.environment[].otel().finish_span_raw(
                    h, outcome, cleanup_failed
                )
            except:
                pass

    @staticmethod
    def create(
        capture: _OtelSpanCapture[Self.A, Self.ErrorType, Self.R],
        mut environment: Self.R,
        context: RunContext,
    ) -> Self:
        var cloned_opts = OtelSpanOptions(capture.options.kind)
        var clone_defect: Optional[Defect] = None
        try:
            cloned_opts = capture.options.clone()
        except err:
            clone_defect = err.to_defect()
        var op = Self(
            unsafe_environment=Pointer[Self.R, MutUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=environment))
            ),
            name=capture.name,
            options=cloned_opts^,
        )
        if clone_defect:
            op.failure = Self.E.defected(clone_defect.take())
            return op^
        try:
            op.body = capture.body.try_clone_shared()
            op.cursor = _GraphState[Self.A, Self.ErrorType, Self.R]()
            var saved = context._cleanup_context()
            saved.trace = TraceContext()
            saved.mask_depth = 0
            saved._work_frames = context.work_memory(environment.memory())
            op.loss_context = saved^
            op.trace = context.trace.try_clone()
        except error:
            op.failure = Self.E.defected(Defect.from_memory(error))
        return op^

    @staticmethod
    def create_prepared(
        capture: _OtelSpanCapture[Self.A, Self.ErrorType, Self.R],
        mut environment: Self.R,
        context: RunContext,
    ) raises MemoryError -> Self:
        return Self.create(capture, environment, context)

    def _begin(mut self, context: RunContext):
        self.began = True
        if not self.trace or self.failure or context.interrupted():
            return
        var parent_handle = _optional_span_id_to_u64(self.trace.value().span)
        var parent_ctx = c_size_t(0)
        if self.options.parent:
            parent_ctx = self.options.parent.value().raw_handle()
            parent_handle = UInt64(0)
        elif parent_handle == UInt64(0):
            parent_ctx = self.environment[].otel()._current_poll_envelope()
        try:
            var h = (
                self.environment[]
                .otel()
                .start_span_raw(
                    self.span_name,
                    self.options.kind,
                    parent_handle,
                    parent_ctx,
                    self.trace.value().annotations,
                    self.options.attributes,
                    self.options.links,
                )
            )
            self.span_handle = h
            self.trace.value().span = SpanId.from_u64(h)
        except err:
            # Concise telemetry isolation: failure to open native span never replaces business exit.
            self.environment[].tracer().record(err.to_defect())
            self.span_handle = UInt64(0)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self.done:
            return None
        if not self.began:
            self._begin(context)
        if self.failure:
            self.done = True
            self._finish(.defected, False)
            return Exit[Self.A, Self.ErrorType].failure(self.failure.take())
        if (
            not self.body
            or not self.trace
            or self.root != self.environment[].memory()._allocation_identity()
        ):
            self.done = True
            self._finish(.defected, False)
            return Exit[Self.A, Self.ErrorType].failure(
                FailureReason[Self.ErrorType].defected(
                    Defect(
                        _DEFECT_SPAN_OWNER_LOST, "otel span context owner lost"
                    )
                )
            )
        var parent = context.trace^
        context.trace = self.trace.take()
        var result = self.cursor.value()._unsafe_poll(
            self.body.value(), self.environment[], context
        )
        self.trace = context.trace^
        context.trace = parent^
        if result:
            self.done = True
            self.cursor = None
            self.body = None

            def on_ok(value: Self.A) -> Tuple[SpanOutcome, Bool]:
                return (.succeeded, False)

            def on_err(reason: Self.E) -> Tuple[SpanOutcome, Bool]:
                return _otel_span_reason(reason)

            var status = result.value().visit(on_ok, on_err)
            self._finish(status[0], status[1])
        return result^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect(_DEFECT_SPAN_DRIVER_LOST, "otel span driver lost")
        )

    def request_interrupt(mut self):
        if self.cursor:
            self.cursor.value()._request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        self.done = True
        var result: Optional[FailureReason[Self.ErrorType]] = None
        if self.cursor and self.body:
            var context = RunContext()
            if self.loss_context:
                context = self.loss_context.take()
            context.request_cancel()
            if self.trace:
                context.trace = self.trace.take()
            result = self.cursor.value()._unsafe_settle_driver_loss(
                self.body.value(), self.environment[], context
            )
        self.cursor = None
        self.body = None
        self._finish(.abandoned, False)
        if result:
            return result.take()
        return Self.E.defected(
            Defect(_DEFECT_SPAN_DRIVER_LOST, "otel span driver lost")
        )


struct _OtelEnvelopeCapture[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasOtel,
](Movable, UnsafeAuditedCapture):
    var body: Effect[Self.A, Self.E, Self.R]
    var context: OtelContext
    var clear_local_span: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Effect[Self.A, Self.E, Self.R]]()

    def __init__(
        out self,
        var body: Effect[Self.A, Self.E, Self.R],
        var context: OtelContext,
        clear_local_span: Bool,
    ):
        self.body = body^
        self.context = context^
        self.clear_local_span = clear_local_span


struct _OtelEnvelopeOperation[
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    R: HasMemory & HasOtel,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    var body: Optional[Effect[Self.A, Self.ErrorType, Self.R]]
    var cursor: Optional[_GraphState[Self.A, Self.ErrorType, Self.R]]
    var trace: Optional[TraceContext]
    var loss_context: Optional[RunContext]
    var failure: Optional[FailureReason[Self.ErrorType]]
    var environment: Pointer[Self.R, MutUntrackedOrigin]
    var root: Int
    var done: Bool
    var envelope: Optional[OtelContext]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Effect[Self.A, Self.ErrorType, Self.R]]()
        require_owned_capture[TraceContext]()

    def __init__(
        out self,
        *,
        unsafe_environment: Pointer[Self.R, MutUntrackedOrigin],
        var envelope: Optional[OtelContext],
    ):
        self.body = None
        self.cursor = None
        self.trace = None
        self.loss_context = None
        self.failure = None
        self.environment = unsafe_environment
        self.root = unsafe_environment[].memory()._allocation_identity()
        self.done = False
        self.envelope = envelope^

    def __deinit__(deinit self):
        _ = self.cursor^
        _ = self.body^
        _ = self.envelope^

    @staticmethod
    def create(
        capture: _OtelEnvelopeCapture[Self.A, Self.ErrorType, Self.R],
        mut environment: Self.R,
        context: RunContext,
    ) -> Self:
        var cloned: Optional[OtelContext] = None
        var clone_defect: Optional[Defect] = None
        try:
            cloned = capture.context.clone()
        except err:
            clone_defect = err.to_defect()
        var op = Self(
            unsafe_environment=Pointer[Self.R, MutUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=environment))
            ),
            envelope=cloned^,
        )
        if clone_defect:
            op.failure = Self.E.defected(clone_defect.take())
            return op^
        try:
            op.body = capture.body.try_clone_shared()
            op.cursor = _GraphState[Self.A, Self.ErrorType, Self.R]()
            var saved = context._cleanup_context()
            saved.trace = TraceContext()
            saved.mask_depth = 0
            saved._work_frames = context.work_memory(environment.memory())
            op.loss_context = saved^
            var tr = context.trace.try_clone()
            if capture.clear_local_span:
                tr.span = None
            op.trace = tr^
        except error:
            op.failure = Self.E.defected(Defect.from_memory(error))
        return op^

    @staticmethod
    def create_prepared(
        capture: _OtelEnvelopeCapture[Self.A, Self.ErrorType, Self.R],
        mut environment: Self.R,
        context: RunContext,
    ) raises MemoryError -> Self:
        return Self.create(capture, environment, context)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self.done:
            return None
        if self.failure:
            self.done = True
            return Exit[Self.A, Self.ErrorType].failure(self.failure.take())
        if (
            not self.body
            or not self.trace
            or self.root != self.environment[].memory()._allocation_identity()
        ):
            self.done = True
            return Exit[Self.A, Self.ErrorType].failure(
                Self.E.defected(
                    Defect(
                        _DEFECT_ENVELOPE_OWNER_LOST, "otel envelope owner lost"
                    )
                )
            )
        var parent_trace = context.trace^
        context.trace = self.trace.take()
        var env_ptr = (
            self.envelope.value().raw_handle() if self.envelope else c_size_t(0)
        )
        var prev_env = self.environment[].otel()._swap_poll_envelope(env_ptr)
        var result = self.cursor.value()._unsafe_poll(
            self.body.value(), self.environment[], context
        )
        _ = self.environment[].otel()._swap_poll_envelope(prev_env)
        self.trace = context.trace^
        context.trace = parent_trace^
        if result:
            self.done = True
            self.cursor = None
            self.body = None
        return result^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect(_DEFECT_ENVELOPE_DRIVER_LOST, "otel envelope driver lost")
        )

    def request_interrupt(mut self):
        if self.cursor:
            self.cursor.value()._request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        self.done = True
        var result: Optional[FailureReason[Self.ErrorType]] = None
        if self.cursor and self.body:
            var context = RunContext()
            if self.loss_context:
                context = self.loss_context.take()
            context.request_cancel()
            if self.trace:
                context.trace = self.trace.take()
            var env_ptr = self.envelope.value().raw_handle() if self.envelope else c_size_t(
                0
            )
            var prev_env = (
                self.environment[].otel()._swap_poll_envelope(env_ptr)
            )
            result = self.cursor.value()._unsafe_settle_driver_loss(
                self.body.value(), self.environment[], context
            )
            _ = self.environment[].otel()._swap_poll_envelope(prev_env)
        self.cursor = None
        self.body = None
        if result:
            return result.take()
        return Self.E.defected(
            Defect(_DEFECT_ENVELOPE_DRIVER_LOST, "otel envelope driver lost")
        )


struct _OtelBaggageCapture[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasOtel,
](Movable, UnsafeAuditedCapture):
    var body: Effect[Self.A, Self.E, Self.R]
    var entries: List[BaggageEntry]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Effect[Self.A, Self.E, Self.R]]()

    def __init__(
        out self,
        var body: Effect[Self.A, Self.E, Self.R],
        var entries: List[BaggageEntry],
    ):
        self.body = body^
        self.entries = entries^


struct _OtelBaggageOperation[
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    R: HasMemory & HasOtel,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    var body: Optional[Effect[Self.A, Self.ErrorType, Self.R]]
    var cursor: Optional[_GraphState[Self.A, Self.ErrorType, Self.R]]
    var trace: Optional[TraceContext]
    var loss_context: Optional[RunContext]
    var failure: Optional[FailureReason[Self.ErrorType]]
    var environment: Pointer[Self.R, MutUntrackedOrigin]
    var root: Int
    var done: Bool
    var began: Bool
    var entries: List[BaggageEntry]
    var merged: Optional[OtelContext]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Effect[Self.A, Self.ErrorType, Self.R]]()
        require_owned_capture[TraceContext]()

    def __init__(
        out self,
        *,
        unsafe_environment: Pointer[Self.R, MutUntrackedOrigin],
        var entries: List[BaggageEntry],
    ):
        self.body = None
        self.cursor = None
        self.trace = None
        self.loss_context = None
        self.failure = None
        self.environment = unsafe_environment
        self.root = unsafe_environment[].memory()._allocation_identity()
        self.done = False
        self.began = False
        self.entries = entries^
        self.merged = None

    def __deinit__(deinit self):
        _ = self.cursor^
        _ = self.body^
        _ = self.merged^

    @staticmethod
    def create(
        capture: _OtelBaggageCapture[Self.A, Self.ErrorType, Self.R],
        mut environment: Self.R,
        context: RunContext,
    ) -> Self:
        var cloned_entries = List[BaggageEntry]()
        for i in range(len(capture.entries)):
            cloned_entries.append(capture.entries[i].copy())
        var op = Self(
            unsafe_environment=Pointer[Self.R, MutUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=environment))
            ),
            entries=cloned_entries^,
        )
        try:
            op.body = capture.body.try_clone_shared()
            op.cursor = _GraphState[Self.A, Self.ErrorType, Self.R]()
            var saved = context._cleanup_context()
            saved.trace = TraceContext()
            saved.mask_depth = 0
            saved._work_frames = context.work_memory(environment.memory())
            op.loss_context = saved^
            op.trace = context.trace.try_clone()
        except error:
            op.failure = Self.E.defected(Defect.from_memory(error))
        return op^

    @staticmethod
    def create_prepared(
        capture: _OtelBaggageCapture[Self.A, Self.ErrorType, Self.R],
        mut environment: Self.R,
        context: RunContext,
    ) raises MemoryError -> Self:
        return Self.create(capture, environment, context)

    def _begin(mut self):
        self.began = True
        var base: OtelContext
        var cur_env = self.environment[].otel()._current_poll_envelope()
        var span_h = _optional_span_id_to_u64(
            self.trace.value().span
        ) if self.trace else UInt64(0)
        try:
            if cur_env != c_size_t(0):
                base = self.environment[].otel().clone_borrowed_context(cur_env)
            elif span_h != UInt64(0):
                base = self.environment[].otel().span_current_context(span_h)
            else:
                base = self.environment[].otel().empty_context()
            self.merged = (
                self.environment[].otel()._with_baggage(base, self.entries)
            )
        except err:
            self.environment[].tracer().record(err.to_defect())
            self.merged = None

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self.done:
            return None
        if not self.began:
            self._begin()
        if self.failure:
            self.done = True
            return Exit[Self.A, Self.ErrorType].failure(self.failure.take())
        if (
            not self.body
            or not self.trace
            or self.root != self.environment[].memory()._allocation_identity()
        ):
            self.done = True
            return Exit[Self.A, Self.ErrorType].failure(
                Self.E.defected(
                    Defect(
                        _DEFECT_BAGGAGE_OWNER_LOST, "otel baggage owner lost"
                    )
                )
            )
        var parent_trace = context.trace^
        context.trace = self.trace.take()
        var next_ptr = (
            self.merged.value().raw_handle() if self.merged else c_size_t(0)
        )
        var prev_env = self.environment[].otel()._swap_poll_envelope(next_ptr)
        var result = self.cursor.value()._unsafe_poll(
            self.body.value(), self.environment[], context
        )
        _ = self.environment[].otel()._swap_poll_envelope(prev_env)
        self.trace = context.trace^
        context.trace = parent_trace^
        if result:
            self.done = True
            self.cursor = None
            self.body = None
        return result^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect(_DEFECT_BAGGAGE_DRIVER_LOST, "otel baggage driver lost")
        )

    def request_interrupt(mut self):
        if self.cursor:
            self.cursor.value()._request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        self.done = True
        var result: Optional[FailureReason[Self.ErrorType]] = None
        if self.cursor and self.body:
            var context = RunContext()
            if self.loss_context:
                context = self.loss_context.take()
            context.request_cancel()
            if self.trace:
                context.trace = self.trace.take()
            var next_ptr = (
                self.merged.value().raw_handle() if self.merged else c_size_t(0)
            )
            var prev_env = (
                self.environment[].otel()._swap_poll_envelope(next_ptr)
            )
            result = self.cursor.value()._unsafe_settle_driver_loss(
                self.body.value(), self.environment[], context
            )
            _ = self.environment[].otel()._swap_poll_envelope(prev_env)
        self.cursor = None
        self.body = None
        if result:
            return result.take()
        return Self.E.defected(
            Defect(_DEFECT_BAGGAGE_DRIVER_LOST, "otel baggage driver lost")
        )


# Leaf captures & callbacks for `Otel.*` concise signal Effects


def _otel_current_context_leaf[
    E: Movable & Deinitable, R: HasMemory & HasOtel
](capture: NoneType, mut environment: R, mut context: RunContext) -> Exit[
    OtelContext, E
]:
    var span_h = _optional_span_id_to_u64(context.trace.span)
    var cur_env = environment.otel()._current_poll_envelope()
    try:
        if cur_env != c_size_t(0) and span_h == UInt64(0):
            return Exit[OtelContext, E].success(
                environment.otel().clone_borrowed_context(cur_env)
            )
        if span_h != UInt64(0):
            return Exit[OtelContext, E].success(
                environment.otel().span_current_context(span_h)
            )
        return Exit[OtelContext, E].success(environment.otel().empty_context())
    except err:
        environment.tracer().record(err.to_defect())
        return Exit[OtelContext, E].failure(
            FailureReason[E].defected(err.to_defect())
        )


@fieldwise_init
struct _OtelAttrLeaf(Movable):
    var attr: OtelAttribute


def _otel_attr_leaf[
    E: Movable & Deinitable, R: HasMemory & HasOtel
](capture: _OtelAttrLeaf, mut environment: R, mut context: RunContext) -> Exit[
    NoneType, E
]:
    var span_h = _optional_span_id_to_u64(context.trace.span)
    if span_h != UInt64(0):
        try:
            environment.otel().span_attribute(span_h, capture.attr)
        except err:
            environment.tracer().record(err.to_defect())
    return Exit[NoneType, E].success(None)


@fieldwise_init
struct _OtelEventLeaf(Movable):
    var name: String
    var attrs: List[OtelAttribute]


def _otel_event_leaf[
    E: Movable & Deinitable, R: HasMemory & HasOtel
](capture: _OtelEventLeaf, mut environment: R, mut context: RunContext) -> Exit[
    NoneType, E
]:
    var span_h = _optional_span_id_to_u64(context.trace.span)
    if span_h != UInt64(0):
        try:
            environment.otel().span_event(span_h, capture.name, capture.attrs)
        except err:
            environment.tracer().record(err.to_defect())
    return Exit[NoneType, E].success(None)


@fieldwise_init
struct _OtelStatusLeaf(Movable):
    var span_status: OtelSpanStatus


def _otel_status_leaf[
    E: Movable & Deinitable, R: HasMemory & HasOtel
](
    capture: _OtelStatusLeaf, mut environment: R, mut context: RunContext
) -> Exit[NoneType, E]:
    var span_h = _optional_span_id_to_u64(context.trace.span)
    if span_h != UInt64(0):
        try:
            environment.otel().span_status(span_h, capture.span_status)
        except err:
            environment.tracer().record(err.to_defect())
    return Exit[NoneType, E].success(None)


@fieldwise_init
struct _OtelLinkLeaf(Movable):
    var link: OtelLink


def _otel_link_leaf[
    E: Movable & Deinitable, R: HasMemory & HasOtel
](capture: _OtelLinkLeaf, mut environment: R, mut context: RunContext) -> Exit[
    NoneType, E
]:
    var span_h = _optional_span_id_to_u64(context.trace.span)
    if span_h != UInt64(0):
        try:
            environment.otel().span_link(span_h, capture.link)
        except err:
            environment.tracer().record(err.to_defect())
    return Exit[NoneType, E].success(None)


@fieldwise_init
struct _OtelLogLeaf(Movable):
    var level: LogLevel
    var message: String


def _otel_log_leaf[
    E: Movable & Deinitable, R: HasMemory & HasOtel
](capture: _OtelLogLeaf, mut environment: R, mut context: RunContext) -> Exit[
    NoneType, E
]:
    var span_h = _optional_span_id_to_u64(context.trace.span)
    var env_ctx = (
        c_size_t(0) if span_h
        != UInt64(0) else environment.otel()._current_poll_envelope()
    )
    try:
        environment.otel().emit_log_with_annotations(
            capture.level,
            capture.message,
            span_h,
            env_ctx,
            context.trace.annotations,
        )
    except err:
        environment.tracer().record(err.to_defect())
    return Exit[NoneType, E].success(None)


@fieldwise_init
struct _OtelMetricSampleLeaf(Movable, UnsafeAuditedCapture):
    var sample: MetricSample

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


def _otel_record_metric_leaf[
    E: Movable & Deinitable, R: HasMemory & HasOtel
](
    capture: _OtelMetricSampleLeaf, mut environment: R, mut context: RunContext
) -> Exit[NoneType, E]:
    try:
        var recorder = environment.otel().metric_recorder()
        try:
            recorder.record(capture.sample)
        except otel_err:
            environment.tracer().record(otel_err.to_defect())
    except mem_err:
        environment.tracer().record(Defect.from_memory(mem_err))
    return Exit[NoneType, E].success(None)


@fieldwise_init
struct _OtelCountLeaf(Movable):
    var name: StaticString
    var delta: UInt64
    var labels: List[HeaderPair]


def _otel_count_leaf[
    E: Movable & Deinitable, R: HasMemory & HasOtel
](capture: _OtelCountLeaf, mut environment: R, mut context: RunContext) -> Exit[
    NoneType, E
]:
    try:
        var recorder = environment.otel().metric_recorder()
        try:
            var spec = MetricDefinitionSpec(
                capture.name, UInt8(NATIVE_COUNTER_U64), "", UInt8(0)
            )
            recorder.record_native_u64(spec, capture.delta, capture.labels)
        except otel_err:
            environment.tracer().record(otel_err.to_defect())
    except mem_err:
        environment.tracer().record(Defect.from_memory(mem_err))
    return Exit[NoneType, E].success(None)


struct Otel:
    """Lazy OpenTelemetry `Effect` combinators mirroring `crates/effect_otel::Otel`.
    """

    @staticmethod
    def span[
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](
        var body: Effect[A, E, R],
        name: String,
        var options: OtelSpanOptions,
        mut storage: PreparedMemory,
    ) -> Effect[A, E, R]:
        var bound = body._unsafe_cleanup_bound
        try:
            var retained = body._try_clone_preserving_refusal(storage)
            comptime Op = _OtelSpanOperation[A, E, R]
            var result = Effect[A, E, R].pending_reason[
                _OtelSpanCapture[A, E, R], Op, Op.create, on_memory
            ](_OtelSpanCapture[A, E, R](retained^, name, options^), storage)
            result._unsafe_cleanup_bound = bound
            return result^
        except error:
            return Effect[A, E, R].refused(error^, on_memory)

    @staticmethod
    def current_context[
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](mut storage: PreparedMemory) -> Effect[OtelContext, E, R]:
        return Effect[OtelContext, E, R].leaf_context[
            NoneType, _otel_current_context_leaf[E, R], on_memory
        ](None, storage)

    @staticmethod
    def envelope[
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](
        var context: OtelContext,
        var body: Effect[A, E, R],
        mut storage: PreparedMemory,
    ) -> Effect[A, E, R]:
        var bound = body._unsafe_cleanup_bound
        try:
            var retained = body._try_clone_preserving_refusal(storage)
            comptime Op = _OtelEnvelopeOperation[A, E, R]
            var result = Effect[A, E, R].pending_reason[
                _OtelEnvelopeCapture[A, E, R], Op, Op.create, on_memory
            ](
                _OtelEnvelopeCapture[A, E, R](retained^, context^, True),
                storage,
            )
            result._unsafe_cleanup_bound = bound
            return result^
        except error:
            return Effect[A, E, R].refused(error^, on_memory)

    @staticmethod
    def with_baggage[
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](
        var entries: List[BaggageEntry],
        var body: Effect[A, E, R],
        mut storage: PreparedMemory,
    ) -> Effect[A, E, R]:
        var bound = body._unsafe_cleanup_bound
        try:
            var retained = body._try_clone_preserving_refusal(storage)
            comptime Op = _OtelBaggageOperation[A, E, R]
            var result = Effect[A, E, R].pending_reason[
                _OtelBaggageCapture[A, E, R], Op, Op.create, on_memory
            ](_OtelBaggageCapture[A, E, R](retained^, entries^), storage)
            result._unsafe_cleanup_bound = bound
            return result^
        except error:
            return Effect[A, E, R].refused(error^, on_memory)

    @staticmethod
    def attribute[
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](var attr: OtelAttribute, mut storage: PreparedMemory) -> Effect[
        NoneType, E, R
    ]:
        return Effect[NoneType, E, R].leaf_context[
            _OtelAttrLeaf, _otel_attr_leaf[E, R], on_memory
        ](_OtelAttrLeaf(attr^), storage)

    @staticmethod
    def tag[
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](key: String, value: String, mut storage: PreparedMemory) -> Effect[
        NoneType, E, R
    ]:
        return Self.attribute[E, R, on_memory](
            OtelAttribute.string_attr(key, value), storage
        )

    @staticmethod
    def tag_bool[
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](key: String, value: Bool, mut storage: PreparedMemory) -> Effect[
        NoneType, E, R
    ]:
        return Self.attribute[E, R, on_memory](
            OtelAttribute.bool_attr(key, value), storage
        )

    @staticmethod
    def tag_int[
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](key: String, value: Int64, mut storage: PreparedMemory) -> Effect[
        NoneType, E, R
    ]:
        return Self.attribute[E, R, on_memory](
            OtelAttribute.i64_attr(key, value), storage
        )

    @staticmethod
    def tag_number[
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](key: String, value: Float64, mut storage: PreparedMemory) -> Effect[
        NoneType, E, R
    ]:
        return Self.attribute[E, R, on_memory](
            OtelAttribute.f64_attr(key, value), storage
        )

    @staticmethod
    def event[
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](name: String, mut storage: PreparedMemory) -> Effect[NoneType, E, R]:
        return Effect[NoneType, E, R].leaf_context[
            _OtelEventLeaf, _otel_event_leaf[E, R], on_memory
        ](_OtelEventLeaf(name, List[OtelAttribute]()), storage)

    @staticmethod
    def event_with[
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](
        name: String,
        var attrs: List[OtelAttribute],
        mut storage: PreparedMemory,
    ) -> Effect[NoneType, E, R]:
        return Effect[NoneType, E, R].leaf_context[
            _OtelEventLeaf, _otel_event_leaf[E, R], on_memory
        ](_OtelEventLeaf(name, attrs^), storage)

    @staticmethod
    def status[
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](var span_status: OtelSpanStatus, mut storage: PreparedMemory) -> Effect[
        NoneType, E, R
    ]:
        return Effect[NoneType, E, R].leaf_context[
            _OtelStatusLeaf, _otel_status_leaf[E, R], on_memory
        ](_OtelStatusLeaf(span_status^), storage)

    @staticmethod
    def link[
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](var link_val: OtelLink, mut storage: PreparedMemory) -> Effect[
        NoneType, E, R
    ]:
        return Effect[NoneType, E, R].leaf_context[
            _OtelLinkLeaf, _otel_link_leaf[E, R], on_memory
        ](_OtelLinkLeaf(link_val^), storage)

    @staticmethod
    def record_metric[
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](var sample: MetricSample, mut storage: PreparedMemory) -> Effect[
        NoneType, E, R
    ]:
        return Effect[NoneType, E, R].leaf_context[
            _OtelMetricSampleLeaf, _otel_record_metric_leaf[E, R], on_memory
        ](_OtelMetricSampleLeaf(sample^), storage)

    @staticmethod
    def count[
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](
        name: StaticString,
        delta: UInt64,
        var labels: List[HeaderPair],
        mut storage: PreparedMemory,
    ) -> Effect[NoneType, E, R]:
        return Effect[NoneType, E, R].leaf_context[
            _OtelCountLeaf, _otel_count_leaf[E, R], on_memory
        ](_OtelCountLeaf(name, delta, labels^), storage)

    @staticmethod
    def log[
        E: Movable & Deinitable,
        R: HasMemory & HasOtel,
        on_memory: def(MemoryError) thin -> E,
    ](level: LogLevel, message: String, mut storage: PreparedMemory) -> Effect[
        NoneType, E, R
    ]:
        return Effect[NoneType, E, R].leaf_context[
            _OtelLogLeaf, _otel_log_leaf[E, R], on_memory
        ](_OtelLogLeaf(level, message), storage)
