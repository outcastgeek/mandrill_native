"""Structured form parsing, URL-encoded decoding, strict `Field` extraction,
accounted multipart field collection, and streaming `MultipartReader` in Mojo 1.3.

All decoded data lives strictly inside consumer-supplied `RegionAllocator` memory
(`RegionAllocation`), and all async body readers run as non-blocking `PendingOperation`s
returning universal `Effect[A, Err, R]`.
"""

from std.ffi import c_size_t
from std.memory import ImmPointer
from effect import (
    Defect,
    Effect,
    EffectConstruction,
    FailureReason,
    LibraryDefect,
    MemoryError,
    Outcome,
    PendingOperation,
    Refusal,
    RegionAllocation,
    RegionAllocator,
    RunContext,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .bytes import AsgiBytes, _bytes_equal_ptr
from .capabilities import HasAsgiRequest
from .demand import query_form_prepared_storage_bytes
from .errors import AsgiError
from .ffi import (
    ASGI_ERR_MEMORY_TOO_LARGE,
    ASGI_FIELD_FLAG,
    ASGI_FIELD_MANY,
    ASGI_FIELD_NONEMPTY,
    ASGI_FIELD_OPTIONAL,
    ASGI_FIELD_REQUIRED,
    ASGI_FIELD_SOURCE_COOKIE,
    ASGI_FIELD_SOURCE_HEADER,
    ASGI_FIELD_SOURCE_QUERY,
    ASGI_INPUT_ERR_NONE,
    ASGI_OK,
    ASGI_PENDING,
    ASGI_TEXT_UNIT_BYTES,
    ASGI_TEXT_UNIT_SCALARS,
    CAsgiAccountedMultipartPolicy,
    CAsgiForeignBytes,
    CAsgiFormPolicy,
    CAsgiMultipartPartInfo,
    CAsgiMultipartPolicy,
    CAsgiSlice,
    ffi_bridge_decode_url_encoded,
    ffi_bridge_extract_field,
    ffi_bridge_multipart_close,
    ffi_bridge_multipart_finish_part,
    ffi_bridge_multipart_next_part,
    ffi_bridge_multipart_open,
    ffi_bridge_multipart_poll_open,
    ffi_bridge_multipart_read_chunk,
    ffi_bridge_read_accounted_multipart_fields,
    ffi_bridge_read_form,
)
from .operations import _status_to_failure
from .router_ffi import _read_u32_le
from .types import AsgiScope, _slice_to_span, _slice_to_string


# ---------------------------------------------------------------------------
# 1. Explicit Policies & Bounds (ZERO silent clamps or hidden defaults)
# ---------------------------------------------------------------------------


@fieldwise_init
struct FormPolicy(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Explicit URL-encoded form limits mirroring `effect_server::FormPolicy`.
    """

    var max_body_bytes: Int
    var max_fields: Int
    var max_values_per_field: Int
    var max_value_len: Int
    var text_unit: UInt8
    var reject_raw_semicolons: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def bytes(
        max_body_bytes: Int,
        max_fields: Int,
        max_values_per_field: Int,
        max_value_len: Int,
        reject_raw_semicolons: Bool = False,
    ) -> Self:
        return Self(
            max_body_bytes,
            max_fields,
            max_values_per_field,
            max_value_len,
            ASGI_TEXT_UNIT_BYTES,
            reject_raw_semicolons,
        )

    @staticmethod
    def scalars(
        max_body_bytes: Int,
        max_fields: Int,
        max_values_per_field: Int,
        max_value_len: Int,
        reject_raw_semicolons: Bool = False,
    ) -> Self:
        return Self(
            max_body_bytes,
            max_fields,
            max_values_per_field,
            max_value_len,
            ASGI_TEXT_UNIT_SCALARS,
            reject_raw_semicolons,
        )

    def to_c(self) raises AsgiError -> CAsgiFormPolicy:
        if (
            self.max_body_bytes <= 0
            or self.max_fields <= 0
            or self.max_values_per_field <= 0
            or self.max_value_len <= 0
        ):
            raise AsgiError.config()
        if (
            self.text_unit != ASGI_TEXT_UNIT_BYTES
            and self.text_unit != ASGI_TEXT_UNIT_SCALARS
        ):
            raise AsgiError.config()
        return CAsgiFormPolicy(
            c_size_t(self.max_body_bytes),
            c_size_t(self.max_fields),
            c_size_t(self.max_values_per_field),
            c_size_t(self.max_value_len),
            self.text_unit,
            UInt8(1) if self.reject_raw_semicolons else UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
        )

    def prepared_storage_bytes(self) raises AsgiError -> Int:
        """Query exact worst-case prepared form backing bytes via `FormPolicy::prepared_storage_bytes`.
        """
        return query_form_prepared_storage_bytes(
            self.max_body_bytes,
            self.max_fields,
            self.max_values_per_field,
            self.max_value_len,
            self.text_unit,
            self.reject_raw_semicolons,
        )


@fieldwise_init
struct FieldBounds(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Explicit per-field repetition and length limits mirroring `effect_server::FieldBounds`.
    """

    var max_count: Int
    var max_len: Int
    var text_unit: UInt8

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def bytes(max_count: Int, max_len: Int) -> Self:
        return Self(max_count, max_len, ASGI_TEXT_UNIT_BYTES)

    @staticmethod
    def scalars(max_count: Int, max_len: Int) -> Self:
        return Self(max_count, max_len, ASGI_TEXT_UNIT_SCALARS)


@fieldwise_init
struct MultipartPolicy(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Explicit streaming multipart limits mirroring `effect_server::MultipartPolicy`.
    """

    var max_body_bytes: Int
    var max_part_bytes: Int
    var max_header_bytes: Int
    var max_headers: Int
    var max_parts: Int
    var max_field_bytes: Int
    var memory_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_c(self) raises AsgiError -> CAsgiMultipartPolicy:
        if (
            self.max_body_bytes <= 0
            or self.max_part_bytes <= 0
            or self.max_header_bytes <= 0
            or self.max_headers <= 0
            or self.max_parts <= 0
            or self.max_field_bytes <= 0
            or self.memory_bytes <= 0
        ):
            raise AsgiError.config()
        return CAsgiMultipartPolicy(
            c_size_t(self.max_body_bytes),
            c_size_t(self.max_part_bytes),
            c_size_t(self.max_header_bytes),
            c_size_t(self.max_headers),
            c_size_t(self.max_parts),
            c_size_t(self.max_field_bytes),
            c_size_t(self.memory_bytes),
        )


@fieldwise_init
struct AccountedMultipartPolicy(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Explicit accounted multipart field-collection limits."""

    var multipart: MultipartPolicy
    var max_fields: Int
    var max_values_per_field: Int
    var max_value_bytes: Int
    var file_memory_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_c(self) raises AsgiError -> CAsgiAccountedMultipartPolicy:
        var mp = self.multipart.to_c()
        if (
            self.max_fields <= 0
            or self.max_values_per_field <= 0
            or self.max_value_bytes <= 0
            or self.file_memory_bytes < 0
        ):
            raise AsgiError.config()
        return CAsgiAccountedMultipartPolicy(
            mp,
            c_size_t(self.max_fields),
            c_size_t(self.max_values_per_field),
            c_size_t(self.max_value_bytes),
            c_size_t(self.file_memory_bytes),
        )


# ---------------------------------------------------------------------------
# 2. Zero-Copy Regional FormData & FieldValueList Containers
# ---------------------------------------------------------------------------


@fieldwise_init
struct FormPairView(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Zero-copy `(key, value)` slice view pointing into an owning `FormData` regional buffer.
    """

    var key: CAsgiSlice
    var value: CAsgiSlice

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def key_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self.key)

    def value_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self.value)

    def key_string(self) -> String:
        return _slice_to_string(self.key)

    def value_string(self) -> String:
        return _slice_to_string(self.value)

    def key_equals(self, expected: StaticString) -> Bool:
        var raw = expected.as_bytes()
        var n = len(raw)
        if Int(self.key.len) != n:
            return False
        if n == 0:
            return True
        if self.key.data == c_size_t(0):
            return False
        return _bytes_equal_ptr(
            Pointer[UInt8, ImmUnsafeUntrackedOrigin](
                unsafe_from_address=Int(self.key.data)
            ),
            raw.unsafe_ptr(),
            n,
        )


struct FormData(Movable, UnsafeAuditedCapture):
    """Consumer-region-backed decoded form pairs (`[u32_le count]([u32_le klen][k][u32_le vlen][v])*`).
    """

    var _storage: RegionAllocation

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var storage: RegionAllocation):
        self._storage = storage^

    def pair_count(self) -> Int:
        var span = self._storage.as_span()
        if len(span) < 4:
            return 0
        return Int(_read_u32_le(span.unsafe_ptr(), 0))

    def pair_at(self, idx: Int) -> Optional[FormPairView]:
        var span = self._storage.as_span()
        var total = len(span)
        if total < 4:
            return None
        var base = span.unsafe_ptr()
        var base_addr = Int(base)
        var count = Int(_read_u32_le(base, 0))
        if idx < 0 or idx >= count:
            return None
        var pos = 4
        for i in range(count):
            if pos + 4 > total:
                return None
            var klen = Int(_read_u32_le(base, pos))
            pos += 4
            if pos + klen + 4 > total:
                return None
            var k_addr = c_size_t(base_addr + pos) if klen > 0 else c_size_t(0)
            pos += klen
            var vlen = Int(_read_u32_le(base, pos))
            pos += 4
            if pos + vlen > total:
                return None
            var v_addr = c_size_t(base_addr + pos) if vlen > 0 else c_size_t(0)
            pos += vlen
            if i == idx:
                return FormPairView(
                    CAsgiSlice(k_addr, c_size_t(klen)),
                    CAsgiSlice(v_addr, c_size_t(vlen)),
                )
        return None

    def find_first(self, name: StaticString) -> Optional[FormPairView]:
        var n = self.pair_count()
        for i in range(n):
            var maybe = self.pair_at(i)
            if case .some(pair) = maybe:
                if pair.key_equals(name):
                    return pair
        return None

    def find_first_string(self, name: StaticString) -> Optional[String]:
        var maybe = self.find_first(name)
        if case .some(pair) = maybe:
            return pair.value_string()
        return None

    def count_for(self, name: StaticString) -> Int:
        var total = 0
        var n = self.pair_count()
        for i in range(n):
            var maybe = self.pair_at(i)
            if case .some(pair) = maybe:
                if pair.key_equals(name):
                    total += 1
        return total


struct FieldValueList(Movable, UnsafeAuditedCapture):
    """Consumer-region-backed decoded multi-value field list (`[u32_le count]([u32_le len][bytes])*`).
    """

    var _storage: RegionAllocation

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var storage: RegionAllocation):
        self._storage = storage^

    def count(self) -> Int:
        var span = self._storage.as_span()
        if len(span) < 4:
            return 0
        return Int(_read_u32_le(span.unsafe_ptr(), 0))

    def value_at(
        self, idx: Int
    ) -> Optional[Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]]:
        var span = self._storage.as_span()
        var total = len(span)
        if total < 4:
            return None
        var base = span.unsafe_ptr()
        var base_addr = Int(base)
        var n = Int(_read_u32_le(base, 0))
        if idx < 0 or idx >= n:
            return None
        var pos = 4
        for i in range(n):
            if pos + 4 > total:
                return None
            var vlen = Int(_read_u32_le(base, pos))
            pos += 4
            if pos + vlen > total:
                return None
            var v_addr = c_size_t(base_addr + pos) if vlen > 0 else c_size_t(0)
            pos += vlen
            if i == idx:
                return _slice_to_span(CAsgiSlice(v_addr, c_size_t(vlen)))
        return None

    def value_string_at(self, idx: Int) -> Optional[String]:
        var maybe = self.value_at(idx)
        if case .some(val) = maybe:
            return String(StringSpan(unsafe_from_utf8=val))
        return None


# ---------------------------------------------------------------------------
# 3. Pure Synchronous URL-Encoded Decoder & Strict Field Extraction
# ---------------------------------------------------------------------------


def asgi_decode_url_encoded(
    encoded: Span[UInt8, _],
    allocator: RegionAllocator,
    reject_raw_semicolons: Bool = False,
) raises AsgiError -> FormData:
    """Decode `application/x-www-form-urlencoded` bytes into `allocator` via `decode_url_encoded_pairs`.
    """
    var slice = CAsgiSlice.from_span(encoded)
    var needed = c_size_t(0)
    var detail = ASGI_INPUT_ERR_NONE
    var probe = ffi_bridge_decode_url_encoded(
        slice, reject_raw_semicolons, c_size_t(0), c_size_t(0), needed, detail
    )
    if probe != ASGI_OK and probe != ASGI_ERR_MEMORY_TOO_LARGE:
        raise AsgiError.from_status(probe)
    var out_len = Int(needed)
    var alloc: RegionAllocation
    try:
        alloc = allocator.allocate_bytes(out_len, 1)
    except err:
        raise AsgiError.from_memory(err)
    if out_len > 0:
        var written = c_size_t(0)
        var st = ffi_bridge_decode_url_encoded(
            slice,
            reject_raw_semicolons,
            c_size_t(Int(alloc.mutable_span().unsafe_ptr())),
            c_size_t(out_len),
            written,
            detail,
        )
        if st != ASGI_OK:
            raise AsgiError.from_status(st)
    return FormData(alloc^)


def asgi_decode_url_encoded_static(
    encoded: StaticString,
    allocator: RegionAllocator,
    reject_raw_semicolons: Bool = False,
) raises AsgiError -> FormData:
    return asgi_decode_url_encoded(
        encoded.as_bytes(), allocator, reject_raw_semicolons
    )


def _extract_field_bytes(
    scope: AsgiScope,
    source: UInt8,
    cardinality: UInt8,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
    mut out_present: Bool,
) raises AsgiError -> RegionAllocation:
    if bounds.max_count <= 0 or bounds.max_len <= 0:
        raise AsgiError.config()
    var inv = scope.invocation_handle()
    if inv == c_size_t(0):
        raise AsgiError.invalid()
    var name_slice = CAsgiSlice.from_static(name)
    var needed = c_size_t(0)
    var present = UInt8(0)
    var detail = ASGI_INPUT_ERR_NONE
    var probe = ffi_bridge_extract_field(
        inv,
        source,
        cardinality,
        name_slice,
        c_size_t(bounds.max_count),
        c_size_t(bounds.max_len),
        bounds.text_unit,
        c_size_t(0),
        c_size_t(0),
        needed,
        present,
        detail,
    )
    if probe != ASGI_OK and probe != ASGI_ERR_MEMORY_TOO_LARGE:
        raise AsgiError.from_status(probe)
    out_present = present != UInt8(0)
    var out_len = Int(needed)
    var alloc: RegionAllocation
    try:
        alloc = allocator.allocate_bytes(out_len, 1)
    except err:
        raise AsgiError.from_memory(err)
    if out_len > 0:
        var written = c_size_t(0)
        var st = ffi_bridge_extract_field(
            inv,
            source,
            cardinality,
            name_slice,
            c_size_t(bounds.max_count),
            c_size_t(bounds.max_len),
            bounds.text_unit,
            c_size_t(Int(alloc.mutable_span().unsafe_ptr())),
            c_size_t(out_len),
            written,
            present,
            detail,
        )
        if st != ASGI_OK:
            raise AsgiError.from_status(st)
        out_present = present != UInt8(0)
    return alloc^


def asgi_extract_field_required(
    scope: AsgiScope,
    source: UInt8,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> RegionAllocation:
    var present = False
    return _extract_field_bytes(
        scope, source, ASGI_FIELD_REQUIRED, name, bounds, allocator, present
    )


def asgi_extract_field_optional(
    scope: AsgiScope,
    source: UInt8,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> Optional[RegionAllocation]:
    var present = False
    var alloc = _extract_field_bytes(
        scope, source, ASGI_FIELD_OPTIONAL, name, bounds, allocator, present
    )
    if not present:
        _ = alloc^
        return None
    return alloc^


def asgi_extract_field_many(
    scope: AsgiScope,
    source: UInt8,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> FieldValueList:
    var present = False
    var alloc = _extract_field_bytes(
        scope, source, ASGI_FIELD_MANY, name, bounds, allocator, present
    )
    return FieldValueList(alloc^)


def asgi_extract_field_nonempty(
    scope: AsgiScope,
    source: UInt8,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> FieldValueList:
    var present = False
    var alloc = _extract_field_bytes(
        scope, source, ASGI_FIELD_NONEMPTY, name, bounds, allocator, present
    )
    return FieldValueList(alloc^)


def asgi_extract_field_flag(
    scope: AsgiScope,
    source: UInt8,
    name: StaticString,
    bounds: FieldBounds,
) raises AsgiError -> Bool:
    if bounds.max_count <= 0 or bounds.max_len <= 0:
        raise AsgiError.config()
    var inv = scope.invocation_handle()
    if inv == c_size_t(0):
        raise AsgiError.invalid()
    var needed = c_size_t(0)
    var present = UInt8(0)
    var detail = ASGI_INPUT_ERR_NONE
    var st = ffi_bridge_extract_field(
        inv,
        source,
        ASGI_FIELD_FLAG,
        CAsgiSlice.from_static(name),
        c_size_t(bounds.max_count),
        c_size_t(bounds.max_len),
        bounds.text_unit,
        c_size_t(0),
        c_size_t(0),
        needed,
        present,
        detail,
    )
    if st != ASGI_OK:
        raise AsgiError.from_status(st)
    return present != UInt8(0)


def asgi_query_required(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> RegionAllocation:
    return asgi_extract_field_required(
        scope, ASGI_FIELD_SOURCE_QUERY, name, bounds, allocator
    )


def asgi_query_optional(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> Optional[RegionAllocation]:
    return asgi_extract_field_optional(
        scope, ASGI_FIELD_SOURCE_QUERY, name, bounds, allocator
    )


def asgi_query_flag(
    scope: AsgiScope, name: StaticString, bounds: FieldBounds
) raises AsgiError -> Bool:
    return asgi_extract_field_flag(scope, ASGI_FIELD_SOURCE_QUERY, name, bounds)


def asgi_header_required(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> RegionAllocation:
    return asgi_extract_field_required(
        scope, ASGI_FIELD_SOURCE_HEADER, name, bounds, allocator
    )


def asgi_header_optional(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> Optional[RegionAllocation]:
    return asgi_extract_field_optional(
        scope, ASGI_FIELD_SOURCE_HEADER, name, bounds, allocator
    )


def asgi_cookie_required(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> RegionAllocation:
    return asgi_extract_field_required(
        scope, ASGI_FIELD_SOURCE_COOKIE, name, bounds, allocator
    )


def asgi_cookie_optional(
    scope: AsgiScope,
    name: StaticString,
    bounds: FieldBounds,
    allocator: RegionAllocator,
) raises AsgiError -> Optional[RegionAllocation]:
    return asgi_extract_field_optional(
        scope, ASGI_FIELD_SOURCE_COOKIE, name, bounds, allocator
    )


# ---------------------------------------------------------------------------
# 4. Async Effect[FormData, Err, R] Form & Accounted Multipart Readers
# ---------------------------------------------------------------------------


struct _ReadFormOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = FormData
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var policy: FormPolicy
    var allocator: RegionAllocator
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        invocation: c_size_t,
        policy: FormPolicy,
        var allocator: RegionAllocator,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.policy = policy
        self.allocator = allocator^
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[FormData, FailureReason[Self.Err]]]:
        if context.interrupted():
            return Outcome[FormData, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        var raw_policy: CAsgiFormPolicy
        try:
            raw_policy = self.policy.to_c()
        except err:
            return Outcome[FormData, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].expected(self.native_error(err))
            )
        var needed = c_size_t(0)
        var detail = ASGI_INPUT_ERR_NONE
        var probe = ffi_bridge_read_form(
            self.invocation,
            raw_policy,
            c_size_t(0),
            c_size_t(0),
            needed,
            detail,
        )
        if probe == ASGI_PENDING:
            return None
        if probe != ASGI_OK and probe != ASGI_ERR_MEMORY_TOO_LARGE:
            return Outcome[FormData, FailureReason[Self.Err]].failure(
                _status_to_failure(probe, self.native_error)
            )
        var out_len = Int(needed)
        var alloc: RegionAllocation
        try:
            alloc = self.allocator.allocate_bytes(out_len, 1)
        except err:
            return Outcome[FormData, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].refused(Refusal.from_memory(err))
            )
        if out_len > 0:
            var written = c_size_t(0)
            var st = ffi_bridge_read_form(
                self.invocation,
                raw_policy,
                c_size_t(Int(alloc.mutable_span().unsafe_ptr())),
                c_size_t(out_len),
                written,
                detail,
            )
            if st != ASGI_OK:
                return Outcome[FormData, FailureReason[Self.Err]].failure(
                    _status_to_failure(st, self.native_error)
                )
        return Outcome[FormData, FailureReason[Self.Err]].success(
            FormData(alloc^)
        )

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


struct _ReadFormCapture[Err: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var policy: FormPolicy
    var allocator: RegionAllocator
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        policy: FormPolicy,
        var allocator: RegionAllocator,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.policy = policy
        self.allocator = allocator^
        self.native_error = native_error

    def into_op(deinit self, inv: c_size_t) -> _ReadFormOp[Self.Err]:
        return _ReadFormOp[Self.Err](
            inv, self.policy, self.allocator^, self.native_error
        )


def _make_read_form_op[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    var cap: _ReadFormCapture[Err], mut env: R, ctx: RunContext
) raises MemoryError -> _ReadFormOp[Err]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    return cap^.into_op(inv)


def asgi_read_form[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    policy: FormPolicy,
    var allocator: RegionAllocator,
) -> Effect[FormData, Err, R]:
    """Read and parse a URL-encoded request body via `Request::read_byte_form` into `allocator`.
    """
    return Effect[FormData, Err, R].pending_once_reason_with_storage[
        _ReadFormCapture[Err],
        _ReadFormOp[Err],
        _make_read_form_op[Err, R],
    ](construction, _ReadFormCapture[Err](policy, allocator^, native_error))


struct _ReadAccountedMpOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = FormData
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var policy: AccountedMultipartPolicy
    var allocator: RegionAllocator
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        invocation: c_size_t,
        policy: AccountedMultipartPolicy,
        var allocator: RegionAllocator,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.policy = policy
        self.allocator = allocator^
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[FormData, FailureReason[Self.Err]]]:
        if context.interrupted():
            return Outcome[FormData, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        var raw_policy: CAsgiAccountedMultipartPolicy
        try:
            raw_policy = self.policy.to_c()
        except err:
            return Outcome[FormData, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].expected(self.native_error(err))
            )
        var needed = c_size_t(0)
        var detail = ASGI_INPUT_ERR_NONE
        var probe = ffi_bridge_read_accounted_multipart_fields(
            self.invocation,
            raw_policy,
            c_size_t(0),
            c_size_t(0),
            needed,
            detail,
        )
        if probe == ASGI_PENDING:
            return None
        if probe != ASGI_OK and probe != ASGI_ERR_MEMORY_TOO_LARGE:
            return Outcome[FormData, FailureReason[Self.Err]].failure(
                _status_to_failure(probe, self.native_error)
            )
        var out_len = Int(needed)
        var alloc: RegionAllocation
        try:
            alloc = self.allocator.allocate_bytes(out_len, 1)
        except err:
            return Outcome[FormData, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].refused(Refusal.from_memory(err))
            )
        if out_len > 0:
            var written = c_size_t(0)
            var st = ffi_bridge_read_accounted_multipart_fields(
                self.invocation,
                raw_policy,
                c_size_t(Int(alloc.mutable_span().unsafe_ptr())),
                c_size_t(out_len),
                written,
                detail,
            )
            if st != ASGI_OK:
                return Outcome[FormData, FailureReason[Self.Err]].failure(
                    _status_to_failure(st, self.native_error)
                )
        return Outcome[FormData, FailureReason[Self.Err]].success(
            FormData(alloc^)
        )

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


struct _ReadAccountedMpCapture[Err: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var policy: AccountedMultipartPolicy
    var allocator: RegionAllocator
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        policy: AccountedMultipartPolicy,
        var allocator: RegionAllocator,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.policy = policy
        self.allocator = allocator^
        self.native_error = native_error

    def into_op(deinit self, inv: c_size_t) -> _ReadAccountedMpOp[Self.Err]:
        return _ReadAccountedMpOp[Self.Err](
            inv, self.policy, self.allocator^, self.native_error
        )


def _make_read_accounted_mp_op[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    var cap: _ReadAccountedMpCapture[Err], mut env: R, ctx: RunContext
) raises MemoryError -> _ReadAccountedMpOp[Err]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    return cap^.into_op(inv)


def asgi_read_accounted_multipart_fields[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    policy: AccountedMultipartPolicy,
    var allocator: RegionAllocator,
) -> Effect[FormData, Err, R]:
    """Collect accounted non-file multipart fields via `Request::read_accounted_multipart_into`.
    """
    return Effect[FormData, Err, R].pending_once_reason_with_storage[
        _ReadAccountedMpCapture[Err],
        _ReadAccountedMpOp[Err],
        _make_read_accounted_mp_op[Err, R],
    ](
        construction,
        _ReadAccountedMpCapture[Err](policy, allocator^, native_error),
    )


# ---------------------------------------------------------------------------
# 5. Streaming MultipartReader (1-slot backpressure, zero-copy chunk leases)
# ---------------------------------------------------------------------------


@fieldwise_init
struct MultipartPartInfo(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Metadata view for the currently active multipart part (valid until next part/close).
    """

    var has_name: Bool
    var has_file_name: Bool
    var name: CAsgiSlice
    var file_name: CAsgiSlice

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CAsgiMultipartPartInfo) -> Self:
        return Self(
            raw.has_name != UInt8(0),
            raw.has_file_name != UInt8(0),
            raw.name,
            raw.file_name,
        )

    def name_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self.name)

    def file_name_bytes(self) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        return _slice_to_span(self.file_name)

    def name_string(self) -> String:
        return _slice_to_string(self.name)

    def file_name_string(self) -> String:
        return _slice_to_string(self.file_name)


struct MultipartReader(Movable, UnsafeAuditedCapture):
    """Move-only streaming multipart reader backed by `REGION_BRIDGE`.

    Automatically cancels and reclaims the underlying scoped Rust task on `__deinit__`.
    """

    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, handle: c_size_t):
        self._handle = handle

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            ffi_bridge_multipart_close(self._handle)

    def raw_handle(self) -> c_size_t:
        return self._handle

    def is_open(self) -> Bool:
        return self._handle != c_size_t(0)

    def close(deinit self):
        if self._handle != c_size_t(0):
            ffi_bridge_multipart_close(self._handle)

    def next_part[
        Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
    ](
        self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
    ) -> Effect[Optional[MultipartPartInfo], Err, R]:
        return asgi_multipart_next_part[Err, R](
            construction, native_error, self._handle
        )

    def read_chunk[
        Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
    ](
        self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
    ) -> Effect[Optional[AsgiBytes], Err, R]:
        return asgi_multipart_read_chunk[Err, R](
            construction, native_error, self._handle
        )

    def finish_part[
        Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
    ](
        self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
    ) -> Effect[NoneType, Err, R]:
        return asgi_multipart_finish_part[Err, R](
            construction, native_error, self._handle
        )


struct _MultipartOpenOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = MultipartReader
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var policy: MultipartPolicy
    var handle: c_size_t
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        invocation: c_size_t,
        policy: MultipartPolicy,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.policy = policy
        self.handle = c_size_t(0)
        self.native_error = native_error

    def __deinit__(deinit self):
        if self.handle != c_size_t(0):
            ffi_bridge_multipart_close(self.handle)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[MultipartReader, FailureReason[Self.Err]]]:
        if context.interrupted():
            if self.handle != c_size_t(0):
                ffi_bridge_multipart_close(self.handle)
                self.handle = c_size_t(0)
            return Outcome[MultipartReader, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        var detail = ASGI_INPUT_ERR_NONE
        if self.handle == c_size_t(0):
            var raw_policy: CAsgiMultipartPolicy
            try:
                raw_policy = self.policy.to_c()
            except err:
                return Outcome[
                    MultipartReader, FailureReason[Self.Err]
                ].failure(
                    FailureReason[Self.Err].expected(self.native_error(err))
                )
            var out_st = ASGI_OK
            var raw_handle = ffi_bridge_multipart_open(
                self.invocation, raw_policy, out_st, detail
            )
            if raw_handle == c_size_t(0) or out_st != ASGI_OK:
                if raw_handle != c_size_t(0):
                    ffi_bridge_multipart_close(raw_handle)
                return Outcome[
                    MultipartReader, FailureReason[Self.Err]
                ].failure(_status_to_failure(out_st, self.native_error))
            self.handle = raw_handle
        var poll_st = ffi_bridge_multipart_poll_open(self.handle, detail)
        if poll_st == ASGI_PENDING:
            return None
        if poll_st != ASGI_OK:
            ffi_bridge_multipart_close(self.handle)
            self.handle = c_size_t(0)
            return Outcome[MultipartReader, FailureReason[Self.Err]].failure(
                _status_to_failure(poll_st, self.native_error)
            )
        var out_handle = self.handle
        self.handle = c_size_t(0)
        return Outcome[MultipartReader, FailureReason[Self.Err]].success(
            MultipartReader(out_handle)
        )

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


@fieldwise_init
struct _MultipartOpenCapture[Err: Movable & Deinitable](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var policy: MultipartPolicy
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_multipart_open_op[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    cap: _MultipartOpenCapture[Err], mut env: R, ctx: RunContext
) raises MemoryError -> _MultipartOpenOp[Err]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    return _MultipartOpenOp[Err](inv, cap.policy, cap.native_error)


def asgi_multipart_open[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    policy: MultipartPolicy,
) -> Effect[MultipartReader, Err, R]:
    """Open a streaming multipart reader backed by untouched `Request::with_multipart`.
    """
    return Effect[MultipartReader, Err, R].pending_reason_with_storage[
        _MultipartOpenCapture[Err],
        _MultipartOpenOp[Err],
        _make_multipart_open_op[Err, R],
    ](construction, _MultipartOpenCapture[Err](policy, native_error))


struct _MultipartNextPartOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = Optional[MultipartPartInfo]
    comptime E = FailureReason[Self.Err]

    var reader: c_size_t
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        reader: c_size_t,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.reader = reader
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[
        Outcome[Optional[MultipartPartInfo], FailureReason[Self.Err]]
    ]:
        if context.interrupted():
            return Outcome[
                Optional[MultipartPartInfo], FailureReason[Self.Err]
            ].failure(FailureReason[Self.Err].interrupted())
        var has_part = UInt8(0)
        var raw_info = CAsgiMultipartPartInfo.empty()
        var detail = ASGI_INPUT_ERR_NONE
        var st = ffi_bridge_multipart_next_part(
            self.reader, has_part, raw_info, detail
        )
        if st == ASGI_PENDING:
            return None
        if st != ASGI_OK:
            return Outcome[
                Optional[MultipartPartInfo], FailureReason[Self.Err]
            ].failure(_status_to_failure(st, self.native_error))
        if has_part == UInt8(0):
            return Outcome[
                Optional[MultipartPartInfo], FailureReason[Self.Err]
            ].success(None)
        return Outcome[
            Optional[MultipartPartInfo], FailureReason[Self.Err]
        ].success(MultipartPartInfo.from_c(raw_info))

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


@fieldwise_init
struct _MultipartHandleCapture[Err: Movable & Deinitable](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var reader: c_size_t
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_mp_next_part_op[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    cap: _MultipartHandleCapture[Err], mut env: R, ctx: RunContext
) raises MemoryError -> _MultipartNextPartOp[Err]:
    return _MultipartNextPartOp[Err](cap.reader, cap.native_error)


def asgi_multipart_next_part[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    reader: c_size_t,
) -> Effect[Optional[MultipartPartInfo], Err, R]:
    """Advance to the next multipart part (automatically draining any unread tail of the previous part).
    """
    return Effect[
        Optional[MultipartPartInfo], Err, R
    ].pending_reason_with_storage[
        _MultipartHandleCapture[Err],
        _MultipartNextPartOp[Err],
        _make_mp_next_part_op[Err, R],
    ](
        construction, _MultipartHandleCapture[Err](reader, native_error)
    )


struct _MultipartReadChunkOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = Optional[AsgiBytes]
    comptime E = FailureReason[Self.Err]

    var reader: c_size_t
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        reader: c_size_t,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.reader = reader
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Optional[AsgiBytes], FailureReason[Self.Err]]]:
        if context.interrupted():
            return Outcome[
                Optional[AsgiBytes], FailureReason[Self.Err]
            ].failure(FailureReason[Self.Err].interrupted())
        var has_chunk = UInt8(0)
        var raw_chunk = CAsgiForeignBytes.empty()
        var detail = ASGI_INPUT_ERR_NONE
        var st = ffi_bridge_multipart_read_chunk(
            self.reader, has_chunk, raw_chunk, detail
        )
        if st == ASGI_PENDING:
            return None
        if st != ASGI_OK:
            return Outcome[
                Optional[AsgiBytes], FailureReason[Self.Err]
            ].failure(_status_to_failure(st, self.native_error))
        if has_chunk == UInt8(0):
            return Outcome[
                Optional[AsgiBytes], FailureReason[Self.Err]
            ].success(None)
        return Outcome[Optional[AsgiBytes], FailureReason[Self.Err]].success(
            AsgiBytes.from_foreign(raw_chunk)
        )

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


def _make_mp_read_chunk_op[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    cap: _MultipartHandleCapture[Err], mut env: R, ctx: RunContext
) raises MemoryError -> _MultipartReadChunkOp[Err]:
    return _MultipartReadChunkOp[Err](cap.reader, cap.native_error)


def asgi_multipart_read_chunk[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    reader: c_size_t,
) -> Effect[Optional[AsgiBytes], Err, R]:
    """Read the next zero-copy chunk from the active multipart part (`None` at end-of-part).
    """
    return Effect[Optional[AsgiBytes], Err, R].pending_reason_with_storage[
        _MultipartHandleCapture[Err],
        _MultipartReadChunkOp[Err],
        _make_mp_read_chunk_op[Err, R],
    ](construction, _MultipartHandleCapture[Err](reader, native_error))


struct _MultipartFinishPartOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var reader: c_size_t
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        reader: c_size_t,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.reader = reader
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Self.Err]]]:
        if context.interrupted():
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        var detail = ASGI_INPUT_ERR_NONE
        var st = ffi_bridge_multipart_finish_part(self.reader, detail)
        if st == ASGI_PENDING:
            return None
        if st != ASGI_OK:
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                _status_to_failure(st, self.native_error)
            )
        return Outcome[NoneType, FailureReason[Self.Err]].success(None)

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


def _make_mp_finish_part_op[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    cap: _MultipartHandleCapture[Err], mut env: R, ctx: RunContext
) raises MemoryError -> _MultipartFinishPartOp[Err]:
    return _MultipartFinishPartOp[Err](cap.reader, cap.native_error)


def asgi_multipart_finish_part[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    reader: c_size_t,
) -> Effect[NoneType, Err, R]:
    """Explicitly drain any unread remainder of the active multipart part under `policy.max_part_bytes`.
    """
    return Effect[NoneType, Err, R].pending_reason_with_storage[
        _MultipartHandleCapture[Err],
        _MultipartFinishPartOp[Err],
        _make_mp_finish_part_op[Err, R],
    ](construction, _MultipartHandleCapture[Err](reader, native_error))
