"""W3C OpenTelemetry trace/span IDs, detached `OtelContext`, baggage, and binary packers."""

from std.collections import Array, List
from std.ffi import c_size_t
from std.memory import unsafe_memcpy
from std.sys import size_of
from effect import BufferLease, MemoryError, PreparedMemory, SharedSlot
from effect.core.capture import UnsafeAuditedCapture
from .config import OTEL_SPAN_ID_BYTES, OTEL_TRACE_ID_BYTES
from .errors import OtelError
from .ffi import (
    COtelSlice,
    COtelSpanContext,
    OTEL_ERR_BUFFER_TOO_SMALL,
    OTEL_OK,
    ffi_otel_context_baggage_get,
    ffi_otel_context_clone,
    ffi_otel_context_destroy,
    ffi_otel_context_empty,
    ffi_otel_context_inspect,
    ffi_otel_context_with_baggage,
    ffi_otel_current_thread_envelope,
    ffi_otel_destroy,
    ffi_otel_swap_thread_envelope,
)

comptime _TRACE_ID_HEX_BYTES = 2 * OTEL_TRACE_ID_BYTES
comptime _SPAN_ID_HEX_BYTES = 2 * OTEL_SPAN_ID_BYTES
comptime _HEX_DIGITS = StaticString("0123456789abcdef")


def _hex_byte_hi(b: UInt8) -> UInt8:
    return _HEX_DIGITS.as_bytes()[Int((b >> UInt8(4)) & UInt8(0x0F))]


def _hex_byte_lo(b: UInt8) -> UInt8:
    return _HEX_DIGITS.as_bytes()[Int(b & UInt8(0x0F))]


def _hex_nibble(c: UInt8) -> Int:
    if c >= UInt8(48) and c <= UInt8(57):
        return Int(c - UInt8(48))
    if c >= UInt8(97) and c <= UInt8(102):
        return Int(c - UInt8(87))
    if c >= UInt8(65) and c <= UInt8(70):
        return Int(c - UInt8(55))
    return -1


@fieldwise_init
struct TraceId(
    Copyable,
    Equatable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """16-byte W3C Trace ID."""

    var bytes: Array[UInt8, OTEL_TRACE_ID_BYTES]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def zero() -> Self:
        return Self(Array[UInt8, OTEL_TRACE_ID_BYTES](fill=UInt8(0)))

    @staticmethod
    def from_hex(hex: StaticString) raises OtelError -> Self:
        var raw = hex.as_bytes()
        if len(raw) != _TRACE_ID_HEX_BYTES:
            raise OtelError.invalid()
        var out = Array[UInt8, OTEL_TRACE_ID_BYTES](fill=UInt8(0))
        for i in range(OTEL_TRACE_ID_BYTES):
            var hi = _hex_nibble(raw[2 * i])
            var lo = _hex_nibble(raw[2 * i + 1])
            if hi < 0 or lo < 0:
                raise OtelError.invalid()
            out[i] = UInt8((hi << 4) | lo)
        return Self(out^)

    def is_valid(self) -> Bool:
        for i in range(OTEL_TRACE_ID_BYTES):
            if self.bytes[i] != UInt8(0):
                return True
        return False

    def to_hex(self) -> String:
        var buf = Array[UInt8, _TRACE_ID_HEX_BYTES](fill=UInt8(0))
        for i in range(OTEL_TRACE_ID_BYTES):
            buf[2 * i] = _hex_byte_hi(self.bytes[i])
            buf[2 * i + 1] = _hex_byte_lo(self.bytes[i])
        return String(StringSpan(unsafe_from_utf8=Span(buf)))

    def __eq__(self, other: Self) -> Bool:
        for i in range(OTEL_TRACE_ID_BYTES):
            if self.bytes[i] != other.bytes[i]:
                return False
        return True

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.to_hex())


@fieldwise_init
struct OtelSpanId(
    Copyable,
    Equatable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """8-byte W3C Span ID."""

    var bytes: Array[UInt8, OTEL_SPAN_ID_BYTES]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def zero() -> Self:
        return Self(Array[UInt8, OTEL_SPAN_ID_BYTES](fill=UInt8(0)))

    @staticmethod
    def from_hex(hex: StaticString) raises OtelError -> Self:
        var raw = hex.as_bytes()
        if len(raw) != _SPAN_ID_HEX_BYTES:
            raise OtelError.invalid()
        var out = Array[UInt8, OTEL_SPAN_ID_BYTES](fill=UInt8(0))
        for i in range(OTEL_SPAN_ID_BYTES):
            var hi = _hex_nibble(raw[2 * i])
            var lo = _hex_nibble(raw[2 * i + 1])
            if hi < 0 or lo < 0:
                raise OtelError.invalid()
            out[i] = UInt8((hi << 4) | lo)
        return Self(out^)

    def is_valid(self) -> Bool:
        for i in range(OTEL_SPAN_ID_BYTES):
            if self.bytes[i] != UInt8(0):
                return True
        return False

    def to_hex(self) -> String:
        var buf = Array[UInt8, _SPAN_ID_HEX_BYTES](fill=UInt8(0))
        for i in range(OTEL_SPAN_ID_BYTES):
            buf[2 * i] = _hex_byte_hi(self.bytes[i])
            buf[2 * i + 1] = _hex_byte_lo(self.bytes[i])
        return String(StringSpan(unsafe_from_utf8=Span(buf)))

    def __eq__(self, other: Self) -> Bool:
        for i in range(OTEL_SPAN_ID_BYTES):
            if self.bytes[i] != other.bytes[i]:
                return False
        return True

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.to_hex())


@fieldwise_init
struct OtelSpanContext(
    Copyable,
    Equatable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Fixed-size snapshot of W3C trace/span context and baggage count."""

    var trace_id: TraceId
    var span_id: OtelSpanId
    var trace_flags: UInt8
    var is_remote: Bool
    var is_valid: Bool
    var baggage_count: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def invalid() -> Self:
        return Self(
            TraceId.zero(), OtelSpanId.zero(), UInt8(0), False, False, 0
        )

    @staticmethod
    def from_c(raw: COtelSpanContext) -> Self:
        return Self(
            TraceId(raw.trace_id.copy()),
            OtelSpanId(raw.span_id.copy()),
            raw.trace_flags,
            raw.is_remote != UInt8(0),
            raw.is_valid != UInt8(0),
            Int(raw.baggage_count),
        )

    def is_sampled(self) -> Bool:
        return (self.trace_flags & UInt8(1)) != UInt8(0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.trace_id == other.trace_id
            and self.span_id == other.span_id
            and self.trace_flags == other.trace_flags
            and self.is_remote == other.is_remote
            and self.is_valid == other.is_valid
            and self.baggage_count == other.baggage_count
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "OtelSpanContext(trace_id=",
            self.trace_id,
            ", span_id=",
            self.span_id,
            ", flags=",
            Int(self.trace_flags),
            ", valid=",
            self.is_valid,
            ", baggage=",
            self.baggage_count,
            ")",
        )


@fieldwise_init
struct BaggageEntry(Copyable, Equatable, Movable, Writable):
    """One W3C baggage key/value/metadata entry."""

    var key: String
    var value: String
    var metadata: String

    def __init__(out self, key: String, value: String):
        self.key = key
        self.value = value
        self.metadata = String("")

    def __eq__(self, other: Self) -> Bool:
        return (
            self.key == other.key
            and self.value == other.value
            and self.metadata == other.metadata
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.key, "=", self.value)


@fieldwise_init
struct HeaderPair(Copyable, Equatable, Movable, Writable):
    """One HTTP/W3C propagation header name/value pair."""

    var name: String
    var value: String

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name, ": ", self.value)


# ---------------------------------------------------------------------------
# Binary packers shared by context, propagation, metrics, and spans
# ---------------------------------------------------------------------------


def _write_ne_word(
    dst: Span[mut=True, UInt8, _], offset: Int, value: Int
) -> Int:
    comptime WORD = size_of[c_size_t]()
    var v = c_size_t(value)
    var src = Pointer(to=v).unsafe_bitcast[UInt8]()
    var out = dst.unsafe_ptr().unsafe_offset(offset)
    unsafe_memcpy(dest=out, src=src, count=WORD)
    return offset + WORD


def _write_ne_u64(
    dst: Span[mut=True, UInt8, _], offset: Int, value: UInt64
) -> Int:
    comptime WIDTH = size_of[UInt64]()
    var v = value
    var src = Pointer(to=v).unsafe_bitcast[UInt8]()
    var out = dst.unsafe_ptr().unsafe_offset(offset)
    unsafe_memcpy(dest=out, src=src, count=WIDTH)
    return offset + WIDTH


def _write_ne_i64(
    dst: Span[mut=True, UInt8, _], offset: Int, value: Int64
) -> Int:
    comptime WIDTH = size_of[Int64]()
    var v = value
    var src = Pointer(to=v).unsafe_bitcast[UInt8]()
    var out = dst.unsafe_ptr().unsafe_offset(offset)
    unsafe_memcpy(dest=out, src=src, count=WIDTH)
    return offset + WIDTH


def _write_ne_f64(
    dst: Span[mut=True, UInt8, _], offset: Int, value: Float64
) -> Int:
    comptime WIDTH = size_of[Float64]()
    var v = value
    var src = Pointer(to=v).unsafe_bitcast[UInt8]()
    var out = dst.unsafe_ptr().unsafe_offset(offset)
    unsafe_memcpy(dest=out, src=src, count=WIDTH)
    return offset + WIDTH


def _write_span_bytes(
    dst: Span[mut=True, UInt8, _],
    offset: Int,
    data: Span[mut=False, UInt8, _],
) -> Int:
    var n = len(data)
    if n > 0:
        var out = dst.unsafe_ptr().unsafe_offset(offset)
        unsafe_memcpy(dest=out, src=data.unsafe_ptr(), count=n)
    return offset + n


def _read_ne_word(data: Span[mut=False, UInt8, _], offset: Int) -> Int:
    comptime WORD = size_of[c_size_t]()
    var v = c_size_t(0)
    var dst = Pointer(to=v).unsafe_bitcast[UInt8]()
    unsafe_memcpy(
        dest=dst, src=data.unsafe_ptr().unsafe_offset(offset), count=WORD
    )
    return Int(v)


def _encoded_baggage_entries_bytes(entries: List[BaggageEntry]) -> Int:
    comptime WORD = size_of[c_size_t]()
    var total = 0
    for i in range(len(entries)):
        total += (
            3 * WORD
            + len(entries[i].key.as_bytes())
            + len(entries[i].value.as_bytes())
            + len(entries[i].metadata.as_bytes())
        )
    return total


def _pack_baggage_entries_into(
    entries: List[BaggageEntry], dst: Span[mut=True, UInt8, _]
) raises OtelError -> Int:
    comptime WORD = size_of[c_size_t]()
    var cap = len(dst)
    var offset = 0
    for i in range(len(entries)):
        var kb = entries[i].key.as_bytes()
        var vb = entries[i].value.as_bytes()
        var mb = entries[i].metadata.as_bytes()
        var needed = 3 * WORD + len(kb) + len(vb) + len(mb)
        if needed > cap - offset:
            raise OtelError.from_memory(
                MemoryError(MemoryError.ValueTooLarge, offset + needed, cap)
            )
        offset = _write_ne_word(dst, offset, len(kb))
        offset = _write_span_bytes(dst, offset, kb)
        offset = _write_ne_word(dst, offset, len(vb))
        offset = _write_span_bytes(dst, offset, vb)
        offset = _write_ne_word(dst, offset, len(mb))
        offset = _write_span_bytes(dst, offset, mb)
    return offset


def _encoded_header_pairs_bytes(headers: List[HeaderPair]) -> Int:
    comptime WORD = size_of[c_size_t]()
    var total = 0
    for i in range(len(headers)):
        total += (
            2 * WORD
            + len(headers[i].name.as_bytes())
            + len(headers[i].value.as_bytes())
        )
    return total


def _pack_header_pairs_into(
    headers: List[HeaderPair], dst: Span[mut=True, UInt8, _]
) raises OtelError -> Int:
    comptime WORD = size_of[c_size_t]()
    var cap = len(dst)
    var offset = 0
    for i in range(len(headers)):
        var kb = headers[i].name.as_bytes()
        var vb = headers[i].value.as_bytes()
        var needed = 2 * WORD + len(kb) + len(vb)
        if needed > cap - offset:
            raise OtelError.from_memory(
                MemoryError(MemoryError.ValueTooLarge, offset + needed, cap)
            )
        offset = _write_ne_word(dst, offset, len(kb))
        offset = _write_span_bytes(dst, offset, kb)
        offset = _write_ne_word(dst, offset, len(vb))
        offset = _write_span_bytes(dst, offset, vb)
    return offset


def _unpack_header_pairs(
    data: Span[UInt8, _],
) raises OtelError -> List[HeaderPair]:
    comptime WORD = size_of[c_size_t]()
    var out = List[HeaderPair]()
    var n = len(data)
    var pos = 0
    while pos < n:
        if pos + WORD > n:
            raise OtelError.invalid()
        var klen = _read_ne_word(data, pos)
        pos += WORD
        if klen < 0 or pos + klen > n:
            raise OtelError.invalid()
        var key = String(StringSpan(unsafe_from_utf8=data[pos : pos + klen]))
        pos += klen
        if pos + WORD > n:
            raise OtelError.invalid()
        var vlen = _read_ne_word(data, pos)
        pos += WORD
        if vlen < 0 or pos + vlen > n:
            raise OtelError.invalid()
        var val = String(StringSpan(unsafe_from_utf8=data[pos : pos + vlen]))
        pos += vlen
        out.append(HeaderPair(key^, val^))
    return out^


# ---------------------------------------------------------------------------
# Shared native handle owner & regional OtelContext (`otel.carriers` pool)
# ---------------------------------------------------------------------------


struct _OtelBridgeOwner(Movable, UnsafeAuditedCapture):
    """Ref-counted owner inside consumer's `control_memory` guaranteeing `effect_otel_destroy`.
    """

    var ptr: c_size_t
    var max_annotation_bytes: Int
    var max_propagation_wire_bytes: Int
    var control_memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        ptr: c_size_t,
        max_annotation_bytes: Int,
        max_propagation_wire_bytes: Int,
        var control_memory: PreparedMemory,
    ):
        self.ptr = ptr
        self.max_annotation_bytes = max_annotation_bytes
        self.max_propagation_wire_bytes = max_propagation_wire_bytes
        self.control_memory = control_memory^

    def swap_envelope(self, next_ctx: c_size_t) -> c_size_t:
        return ffi_otel_swap_thread_envelope(next_ctx)

    def current_envelope(self) -> c_size_t:
        return ffi_otel_current_thread_envelope()

    def __deinit__(deinit self):
        if self.ptr != c_size_t(0):
            ffi_otel_destroy(self.ptr)


struct OtelContext(Movable, UnsafeAuditedCapture):
    """Detached OpenTelemetry context owning a regional `effect_otel::OtelContext` handle.

    Retains a shared reference to the parent `_OtelBridgeOwner` so the regional
    `OtelContextPool` in `otel.carriers` outlives this handle and reclaims it
    deterministically in `__deinit__`. Use `clone()` when retaining across scopes.
    """

    var _owner: SharedSlot[_OtelBridgeOwner]
    var _ptr: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        *,
        var owner: SharedSlot[_OtelBridgeOwner],
        raw_owned: c_size_t,
    ):
        self._owner = owner^
        self._ptr = raw_owned

    @staticmethod
    def _empty_with_owner(
        owner: SharedSlot[_OtelBridgeOwner],
    ) raises OtelError -> Self:
        var cloned_owner: SharedSlot[_OtelBridgeOwner]
        try:
            cloned_owner = owner.try_clone()
        except err:
            raise OtelError.from_memory(err)
        var status = Int32(0)
        var ptr = ffi_otel_context_empty(owner.value().ptr, status)
        if status != OTEL_OK or ptr == c_size_t(0):
            raise OtelError.from_status(
                status if status != OTEL_OK else OtelError.DefectCode
            )
        return Self(owner=cloned_owner^, raw_owned=ptr)

    @staticmethod
    def _from_borrowed_with_owner(
        owner: SharedSlot[_OtelBridgeOwner], raw_borrowed: c_size_t
    ) raises OtelError -> Self:
        """Clone an owned regional `OtelContext` from a borrowed native pointer.
        """
        if raw_borrowed == c_size_t(0):
            raise OtelError.invalid()
        var cloned_owner: SharedSlot[_OtelBridgeOwner]
        try:
            cloned_owner = owner.try_clone()
        except err:
            raise OtelError.from_memory(err)
        var status = Int32(0)
        var cloned = ffi_otel_context_clone(
            owner.value().ptr, raw_borrowed, status
        )
        if status != OTEL_OK or cloned == c_size_t(0):
            raise OtelError.from_status(
                status if status != OTEL_OK else OtelError.DefectCode
            )
        return Self(owner=cloned_owner^, raw_owned=cloned)

    def __deinit__(deinit self):
        if self._ptr != c_size_t(0):
            ffi_otel_context_destroy(self._owner.value().ptr, self._ptr)
        _ = self._owner^

    def raw_handle(self) -> c_size_t:
        return self._ptr

    def clone(self) raises OtelError -> Self:
        var cloned_owner: SharedSlot[_OtelBridgeOwner]
        try:
            cloned_owner = self._owner.try_clone()
        except err:
            raise OtelError.from_memory(err)
        var status = Int32(0)
        var cloned = ffi_otel_context_clone(
            self._owner.value().ptr, self._ptr, status
        )
        _ = self._owner
        if status != OTEL_OK or cloned == c_size_t(0):
            raise OtelError.from_status(
                status if status != OTEL_OK else OtelError.DefectCode
            )
        return Self(owner=cloned_owner^, raw_owned=cloned)

    def inspect(self) raises OtelError -> OtelSpanContext:
        var raw = COtelSpanContext.zeroed()
        var status = ffi_otel_context_inspect(self._ptr, raw)
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status)
        return OtelSpanContext.from_c(raw)

    def _with_baggage_slice[
        slice_mut: Bool, //, slice_origin: Origin[mut=slice_mut]
    ](self, slice: COtelSlice[slice_origin]) raises OtelError -> Self:
        var cloned_owner: SharedSlot[_OtelBridgeOwner]
        try:
            cloned_owner = self._owner.try_clone()
        except err:
            raise OtelError.from_memory(err)
        var status = Int32(0)
        var next_ptr = ffi_otel_context_with_baggage(
            self._owner.value().ptr, self._ptr, slice, status
        )
        _ = self._owner
        if status != OTEL_OK or next_ptr == c_size_t(0):
            raise OtelError.from_status(
                status if status != OTEL_OK else OtelError.DefectCode
            )
        return Self(owner=cloned_owner^, raw_owned=next_ptr)

    def with_baggage(
        self, entries: List[BaggageEntry]
    ) raises OtelError -> Self:
        """Return a new detached `OtelContext` merging `entries` into W3C baggage
        using a temporary exact-sized regional `BufferLease` from `control_memory`.
        """
        return self.with_baggage_in(entries, self._owner.value().control_memory)

    def with_baggage_in(
        self, entries: List[BaggageEntry], control_memory: PreparedMemory
    ) raises OtelError -> Self:
        """Merge W3C baggage entries using an exact-sized regional `BufferLease`
        from `control_memory` (zero allocations when `entries` is empty).
        """
        var needed = _encoded_baggage_entries_bytes(entries)
        if needed == 0:
            return self._with_baggage_slice(COtelSlice.empty())
        var scratch: BufferLease
        try:
            scratch = control_memory.allocate_bytes(needed)
        except err:
            raise OtelError.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var packed_len = _pack_baggage_entries_into(entries, scratch_span)
        var packed_span = scratch_span[0:packed_len]
        var next_ctx = self._with_baggage_slice(
            COtelSlice.from_span(packed_span)
        )
        _ = scratch^
        return next_ctx^

    def with_baggage_entry(
        self, key: String, value: String, metadata: String = String("")
    ) raises OtelError -> Self:
        var entries = List[BaggageEntry]()
        entries.append(BaggageEntry(key, value, metadata))
        return self.with_baggage(entries)

    def baggage_get(self, key: StringSpan) raises OtelError -> Optional[String]:
        """Look up a single W3C baggage value by key using an exact-sized regional
        `BufferLease` from `control_memory`.
        """
        return self.baggage_get_in(key, self._owner.value().control_memory)

    def baggage_get_in(
        self, key: StringSpan, control_memory: PreparedMemory
    ) raises OtelError -> Optional[String]:
        """Look up a W3C baggage value by probing exact byte length and leasing
        an exact-sized regional `BufferLease` from `control_memory`.
        """
        var probe = UInt8(0)
        var out_len = c_size_t(0)
        var out_found = UInt8(0)
        var kslice = COtelSlice.from_span(key.as_bytes())
        var status = ffi_otel_context_baggage_get(
            self._ptr,
            kslice,
            Pointer(to=probe),
            c_size_t(0),
            out_len,
            out_found,
        )
        if status == OTEL_OK:
            _ = self._owner
            if out_found == UInt8(0):
                return None
            return String("")
        if status != OTEL_ERR_BUFFER_TOO_SMALL:
            _ = self._owner
            raise OtelError.from_status(status)
        var needed = Int(out_len)
        var scratch: BufferLease
        try:
            scratch = control_memory.allocate_bytes(needed)
        except err:
            _ = self._owner
            raise OtelError.from_memory(err)
        var scratch_ptr = Pointer[UInt8, origin_of(scratch)](
            unsafe_from_address=scratch.address()
        )
        var retry_len = c_size_t(0)
        var retry_found = UInt8(0)
        var retry_status = ffi_otel_context_baggage_get(
            self._ptr,
            kslice,
            scratch_ptr,
            c_size_t(len(scratch)),
            retry_len,
            retry_found,
        )
        _ = self._owner
        if retry_status != OTEL_OK:
            _ = scratch^
            raise OtelError.from_status(retry_status)
        if retry_found == UInt8(0):
            _ = scratch^
            return None
        var scratch_span = Span(unsafe_ptr=scratch_ptr, length=Int(retry_len))
        var result = String(StringSpan(unsafe_from_utf8=scratch_span))
        _ = scratch^
        return result^
