"""RFC 9110 resource validators and conditional request evaluation over `effect_server::ResourceValidators`."""

from std.ffi import c_size_t
from effect import MemoryError, RegionAllocation, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from .errors import AsgiError
from .ffi import (
    ASGI_COND_NOT_MODIFIED,
    ASGI_COND_PRECONDITION_FAILED,
    ASGI_COND_PROCEED,
    ASGI_ERR_MEMORY_TOO_LARGE,
    ASGI_INPUT_ERR_NONE,
    ASGI_OK,
    CAsgiHeaderPair,
    CAsgiSlice,
    CAsgiValidators,
    ffi_bridge_evaluate_validators,
    ffi_bridge_evaluate_validators_raw,
)
from .types import AsgiScope


@fieldwise_init
struct ConditionalOutcome(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """RFC 9110 precondition decision mirroring `effect_server::ConditionalOutcome`.
    """

    comptime Proceed = UInt8(ASGI_COND_PROCEED)
    comptime NotModified = UInt8(ASGI_COND_NOT_MODIFIED)
    comptime PreconditionFailed = UInt8(ASGI_COND_PRECONDITION_FAILED)

    var code: UInt8

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def is_proceed(self) -> Bool:
        return self.code == Self.Proceed

    def is_not_modified(self) -> Bool:
        return self.code == Self.NotModified

    def is_precondition_failed(self) -> Bool:
        return self.code == Self.PreconditionFailed

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code

    def write_to(self, mut writer: Some[Writer]):
        if self.code == Self.Proceed:
            writer.write("ConditionalOutcome.Proceed")
        elif self.code == Self.NotModified:
            writer.write("ConditionalOutcome.NotModified")
        else:
            writer.write("ConditionalOutcome.PreconditionFailed")


@fieldwise_init
struct ResourceValidators(Copyable, Movable, UnsafeAuditedCapture):
    """Resource existence and RFC 9110 ETag / Last-Modified validator metadata.
    """

    var exists: Bool
    var has_etag: Bool
    var etag: String
    var has_last_modified: Bool
    var last_modified_unix_secs: Int64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def missing() -> Self:
        return Self(False, False, String(""), False, Int64(0))

    @staticmethod
    def with_etag(etag: StaticString) -> Self:
        return Self(True, True, String(etag), False, Int64(0))

    @staticmethod
    def with_last_modified(unix_secs: Int64) -> Self:
        return Self(True, False, String(""), True, unix_secs)

    @staticmethod
    def with_both(etag: StaticString, unix_secs: Int64) -> Self:
        return Self(True, True, String(etag), True, unix_secs)

    def to_c(self) -> CAsgiValidators:
        var etag_slice = CAsgiSlice.empty()
        if self.has_etag:
            etag_slice = CAsgiSlice.from_span(self.etag.as_bytes())
        return CAsgiValidators(
            UInt8(1) if self.exists else UInt8(0),
            UInt8(1) if self.has_etag else UInt8(0),
            UInt8(1) if self.has_last_modified else UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            etag_slice,
            self.last_modified_unix_secs,
        )


struct ValidatorEvaluation(Movable, UnsafeAuditedCapture):
    """Evaluated RFC 9110 conditional outcome plus formatted `ETag` / `Last-Modified` regional buffers.
    """

    var outcome: ConditionalOutcome
    var etag_header: RegionAllocation
    var last_modified_header: RegionAllocation

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        outcome: ConditionalOutcome,
        var etag_header: RegionAllocation,
        var last_modified_header: RegionAllocation,
    ):
        self.outcome = outcome
        self.etag_header = etag_header^
        self.last_modified_header = last_modified_header^

    def has_etag(self) -> Bool:
        return len(self.etag_header) > 0

    def has_last_modified(self) -> Bool:
        return len(self.last_modified_header) > 0

    def etag_string(self) -> String:
        if len(self.etag_header) == 0:
            return String("")
        return String(StringSpan(unsafe_from_utf8=self.etag_header.as_span()))

    def last_modified_string(self) -> String:
        if len(self.last_modified_header) == 0:
            return String("")
        return String(
            StringSpan(unsafe_from_utf8=self.last_modified_header.as_span())
        )


def evaluate_validators(
    scope: AsgiScope,
    validators: ResourceValidators,
    allocator: RegionAllocator,
) raises AsgiError -> ValidatorEvaluation:
    """Evaluate RFC 9110 conditional headers on `scope` and format `ETag`/`Last-Modified` into `allocator`.
    """
    var inv = scope.invocation_handle()
    if inv == c_size_t(0):
        raise AsgiError.invalid()
    var raw_v = validators.to_c()
    var outcome = UInt8(0)
    var etag_len = c_size_t(0)
    var lm_len = c_size_t(0)
    var detail = ASGI_INPUT_ERR_NONE
    var probe = ffi_bridge_evaluate_validators(
        inv,
        raw_v,
        outcome,
        c_size_t(0),
        c_size_t(0),
        etag_len,
        c_size_t(0),
        c_size_t(0),
        lm_len,
        detail,
    )
    if probe != ASGI_OK and probe != ASGI_ERR_MEMORY_TOO_LARGE:
        raise AsgiError.from_status(probe)
    var e_n = Int(etag_len)
    var l_n = Int(lm_len)
    var etag_alloc: RegionAllocation
    var lm_alloc: RegionAllocation
    try:
        etag_alloc = allocator.allocate_bytes(e_n, 1)
    except err:
        raise AsgiError.from_memory(err)
    try:
        lm_alloc = allocator.allocate_bytes(l_n, 1)
    except err:
        raise AsgiError.from_memory(err)
    if e_n > 0 or l_n > 0:
        var e_ptr = c_size_t(
            Int(etag_alloc.mutable_span().unsafe_ptr())
        ) if e_n > 0 else c_size_t(0)
        var l_ptr = c_size_t(
            Int(lm_alloc.mutable_span().unsafe_ptr())
        ) if l_n > 0 else c_size_t(0)
        var st = ffi_bridge_evaluate_validators(
            inv,
            raw_v,
            outcome,
            e_ptr,
            c_size_t(e_n),
            etag_len,
            l_ptr,
            c_size_t(l_n),
            lm_len,
            detail,
        )
        if st != ASGI_OK:
            raise AsgiError.from_status(st)
    return ValidatorEvaluation(
        ConditionalOutcome(outcome), etag_alloc^, lm_alloc^
    )


def evaluate_validators_raw(
    method: StaticString,
    headers: Span[CAsgiHeaderPair, _],
    validators: ResourceValidators,
    allocator: RegionAllocator,
) raises AsgiError -> ValidatorEvaluation:
    """Evaluate RFC 9110 conditional headers against raw `(method, headers)` without a live socket.
    """
    var method_slice = CAsgiSlice.from_static(method)
    var hdr_ptr = c_size_t(0)
    if len(headers) > 0:
        hdr_ptr = c_size_t(Int(headers.unsafe_ptr()))
    var raw_v = validators.to_c()
    var outcome = UInt8(0)
    var etag_len = c_size_t(0)
    var lm_len = c_size_t(0)
    var detail = ASGI_INPUT_ERR_NONE
    var probe = ffi_bridge_evaluate_validators_raw(
        method_slice,
        hdr_ptr,
        c_size_t(len(headers)),
        raw_v,
        outcome,
        c_size_t(0),
        c_size_t(0),
        etag_len,
        c_size_t(0),
        c_size_t(0),
        lm_len,
        detail,
    )
    if probe != ASGI_OK and probe != ASGI_ERR_MEMORY_TOO_LARGE:
        raise AsgiError.from_status(probe)
    var e_n = Int(etag_len)
    var l_n = Int(lm_len)
    var etag_alloc: RegionAllocation
    var lm_alloc: RegionAllocation
    try:
        etag_alloc = allocator.allocate_bytes(e_n, 1)
    except err:
        raise AsgiError.from_memory(err)
    try:
        lm_alloc = allocator.allocate_bytes(l_n, 1)
    except err:
        raise AsgiError.from_memory(err)
    if e_n > 0 or l_n > 0:
        var e_ptr = c_size_t(
            Int(etag_alloc.mutable_span().unsafe_ptr())
        ) if e_n > 0 else c_size_t(0)
        var l_ptr = c_size_t(
            Int(lm_alloc.mutable_span().unsafe_ptr())
        ) if l_n > 0 else c_size_t(0)
        var st = ffi_bridge_evaluate_validators_raw(
            method_slice,
            hdr_ptr,
            c_size_t(len(headers)),
            raw_v,
            outcome,
            e_ptr,
            c_size_t(e_n),
            etag_len,
            l_ptr,
            c_size_t(l_n),
            lm_len,
            detail,
        )
        if st != ASGI_OK:
            raise AsgiError.from_status(st)
    return ValidatorEvaluation(
        ConditionalOutcome(outcome), etag_alloc^, lm_alloc^
    )
