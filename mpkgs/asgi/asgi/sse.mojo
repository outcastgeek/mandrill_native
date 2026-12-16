"""Server-Sent Events (`Last-Event-ID` cursor + framing + streaming delivery) over `effect_server::SseRecord`."""

from std.ffi import c_size_t
from effect import (
    Defect,
    Effect,
    EffectConstruction,
    FailureReason,
    LibraryDefect,
    MemoryError,
    Outcome,
    PendingOperation,
    RegionAllocation,
    RegionAllocator,
    RunContext,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .bytes import AsgiBytes
from .capabilities import HasAsgiRequest
from .errors import AsgiError
from .ffi import (
    ASGI_ERR_MEMORY_TOO_LARGE,
    ASGI_INPUT_ERR_NONE,
    ASGI_OK,
    ASGI_PENDING,
    CAsgiSlice,
    CAsgiSsePolicy,
    CAsgiSseRecord,
    ffi_bridge_encode_sse_record,
    ffi_bridge_send_http_sse,
    ffi_bridge_sse_cursor,
)
from .operations import _status_to_failure
from .types import AsgiScope

comptime SSE_CONTENT_TYPE = StaticString("text/event-stream; charset=utf-8")


@fieldwise_init
struct SsePolicy(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Explicit SSE frame and replay-cursor bounds mirroring `effect_server::SsePolicy`.
    """

    var frame_bytes: Int
    var cursor_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_c(self) raises AsgiError -> CAsgiSsePolicy:
        if self.frame_bytes <= 0 or self.cursor_bytes <= 0:
            raise AsgiError.config()
        return CAsgiSsePolicy(
            c_size_t(self.frame_bytes), c_size_t(self.cursor_bytes)
        )


@fieldwise_init
struct SseRecord(Copyable, Movable, UnsafeAuditedCapture):
    """Owned SSE event descriptor mirroring `effect_server::SseRecord`."""

    var has_event: Bool
    var event: String
    var has_id: Bool
    var id: String
    var has_retry: Bool
    var retry_ms: UInt64
    var data: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def data_only(data: StaticString) -> Self:
        return Self(
            False, String(""), False, String(""), False, UInt64(0), String(data)
        )

    @staticmethod
    def from_string(data: String) -> Self:
        return Self(
            False, String(""), False, String(""), False, UInt64(0), data
        )

    def with_event(self, event: StaticString) -> Self:
        var next = self.copy()
        next.has_event = True
        next.event = String(event)
        return next^

    def with_id(self, id: StaticString) -> Self:
        var next = self.copy()
        next.has_id = True
        next.id = String(id)
        return next^

    def with_retry_ms(self, retry_ms: UInt64) -> Self:
        var next = self.copy()
        next.has_retry = True
        next.retry_ms = retry_ms
        return next^

    def to_c(self) -> CAsgiSseRecord:
        return CAsgiSseRecord(
            UInt8(1) if self.has_event else UInt8(0),
            UInt8(1) if self.has_id else UInt8(0),
            UInt8(1) if self.has_retry else UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            self.retry_ms,
            CAsgiSlice.from_span(self.event.as_bytes()),
            CAsgiSlice.from_span(self.id.as_bytes()),
            CAsgiSlice.from_span(self.data.as_bytes()),
        )


def read_sse_cursor(
    scope: AsgiScope, policy: SsePolicy, allocator: RegionAllocator
) raises AsgiError -> Optional[RegionAllocation]:
    """Read and validate `Last-Event-ID` on `scope` via `effect_server::sse_cursor` into `allocator`.
    """
    var inv = scope.invocation_handle()
    if inv == c_size_t(0):
        raise AsgiError.invalid()
    var raw_policy = policy.to_c()
    var needed = c_size_t(0)
    var present = UInt8(0)
    var detail = ASGI_INPUT_ERR_NONE
    var probe = ffi_bridge_sse_cursor(
        inv, raw_policy, c_size_t(0), c_size_t(0), needed, present, detail
    )
    if probe != ASGI_OK and probe != ASGI_ERR_MEMORY_TOO_LARGE:
        raise AsgiError.from_status(probe)
    if present == UInt8(0):
        return None
    var out_len = Int(needed)
    var alloc: RegionAllocation
    try:
        alloc = allocator.allocate_bytes(out_len, 1)
    except err:
        raise AsgiError.from_memory(err)
    if out_len > 0:
        var written = c_size_t(0)
        var st = ffi_bridge_sse_cursor(
            inv,
            raw_policy,
            c_size_t(Int(alloc.mutable_span().unsafe_ptr())),
            c_size_t(out_len),
            written,
            present,
            detail,
        )
        if st != ASGI_OK:
            raise AsgiError.from_status(st)
    return alloc^


def encode_sse_record(
    record: SseRecord, policy: SsePolicy, allocator: RegionAllocator
) raises AsgiError -> RegionAllocation:
    """Encode an SSE frame directly into `allocator` via `SseRecord::{prepared_len, prepared_encode}`.
    """
    var raw_policy = policy.to_c()
    var raw_record = record.to_c()
    var needed = c_size_t(0)
    var detail = ASGI_INPUT_ERR_NONE
    var probe = ffi_bridge_encode_sse_record(
        raw_record, raw_policy, c_size_t(0), c_size_t(0), needed, detail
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
        var st = ffi_bridge_encode_sse_record(
            raw_record,
            raw_policy,
            c_size_t(Int(alloc.mutable_span().unsafe_ptr())),
            c_size_t(out_len),
            written,
            detail,
        )
        if st != ASGI_OK:
            raise AsgiError.from_status(st)
    return alloc^


def encode_sse_record_bytes(
    record: SseRecord, policy: SsePolicy, allocator: RegionAllocator
) raises AsgiError -> AsgiBytes:
    var alloc = encode_sse_record(record, policy, allocator)
    try:
        return AsgiBytes.from_allocation(allocator, alloc^)
    except err:
        raise AsgiError.from_memory(err)


def encode_sse_record_string(
    record: SseRecord, policy: SsePolicy, allocator: RegionAllocator
) raises AsgiError -> String:
    var alloc = encode_sse_record(record, policy, allocator)
    return String(StringSpan(unsafe_from_utf8=alloc.as_span()))


struct _SendHttpSseOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var record: SseRecord
    var policy: SsePolicy
    var more_body: Bool
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        invocation: c_size_t,
        var record: SseRecord,
        policy: SsePolicy,
        more_body: Bool,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.record = record^
        self.policy = policy
        self.more_body = more_body
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Self.Err]]]:
        if context.interrupted():
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        var raw_policy: CAsgiSsePolicy
        try:
            raw_policy = self.policy.to_c()
        except err:
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].expected(self.native_error(err))
            )
        var raw_record = self.record.to_c()
        var detail = ASGI_INPUT_ERR_NONE
        var st = ffi_bridge_send_http_sse(
            self.invocation, raw_record, raw_policy, self.more_body, detail
        )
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


@fieldwise_init
struct _HttpSseCapture[Err: Movable & Deinitable](
    Copyable, Movable, UnsafeAuditedCapture
):
    var record: SseRecord
    var policy: SsePolicy
    var more_body: Bool
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_http_sse_op[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    cap: _HttpSseCapture[Err], mut env: R, ctx: RunContext
) raises MemoryError -> _SendHttpSseOp[Err]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    return _SendHttpSseOp[Err](
        inv, cap.record.copy(), cap.policy, cap.more_body, cap.native_error
    )


def asgi_send_http_sse[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    record: SseRecord,
    policy: SsePolicy,
    more_body: Bool = True,
) -> Effect[NoneType, Err, R]:
    """Encode and stream one SSE event over a started HTTP response with full backpressure.
    """
    return Effect[NoneType, Err, R].pending_reason_with_storage[
        _HttpSseCapture[Err],
        _SendHttpSseOp[Err],
        _make_http_sse_op[Err, R],
    ](
        construction,
        _HttpSseCapture[Err](record.copy(), policy, more_body, native_error),
    )
