"""High-level Effect[A, E, R] streaming combinators built on fused zero-alloc PendingOperations."""

from std.ffi import c_size_t
from effect import (
    Defect,
    Effect,
    EffectConstruction,
    FailureReason,
    MemoryError,
    Outcome,
    PendingOperation,
    RunContext,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .bytes import (
    ASGI_BYTES_MOJO_OWNED,
    ASGI_BYTES_STATIC,
    AsgiBytes,
)
from .capabilities import HasAsgiRequest
from .errors import AsgiError
from .ffi import (
    ASGI_OK,
    ASGI_PENDING,
    CAsgiReceiveEvent,
    CAsgiSlice,
    ffi_bridge_send_http_body_foreign,
    ffi_bridge_send_http_body_owned,
    ffi_bridge_send_http_body_static,
    ffi_bridge_send_http_start,
    ffi_bridge_send_http_trailers,
    ffi_bridge_send_ws_accept,
    ffi_bridge_send_ws_frame_foreign,
    ffi_bridge_send_ws_frame_owned,
    ffi_bridge_send_ws_frame_static,
    ffi_bridge_try_receive,
)
from .operations import (
    HeaderBuf,
    _status_to_failure,
    asgi_send_ws_close,
)
from .types import AsgiEvent

# ---------------------------------------------------------------------------
# 1. Full-Duplex Zero-Copy HTTP Echo Loop (single fused PendingOperation)
# ---------------------------------------------------------------------------

comptime _HTTP_ECHO_SEND_START = UInt8(0)
comptime _HTTP_ECHO_RECV = UInt8(1)
comptime _HTTP_ECHO_SEND_BODY = UInt8(2)
comptime _HTTP_ECHO_SEND_TRAILERS = UInt8(3)
comptime _HTTP_ECHO_DONE = UInt8(4)


struct _HttpEchoOp[
    Err: Movable & Deinitable,
    MaxHeaders: Int = 16,
    MaxTrailers: Int = 16,
](PendingOperation, UnsafeAuditedCapture):
    """Fused in-place HTTP echo state machine (0 Effect allocs & 0 spinlocks per chunk).
    """

    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var status: UInt16
    var headers: HeaderBuf[Self.MaxHeaders]
    var has_trailers: Bool
    var trailers: HeaderBuf[Self.MaxTrailers]
    var native_error: def(AsgiError) thin -> Self.Err
    var phase: UInt8
    var pending_body: Optional[AsgiBytes]
    var pending_more_body: Bool

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        invocation: c_size_t,
        status: UInt16,
        var headers: HeaderBuf[Self.MaxHeaders],
        has_trailers: Bool,
        var trailers: HeaderBuf[Self.MaxTrailers],
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.status = status
        self.headers = headers^
        self.has_trailers = has_trailers
        self.trailers = trailers^
        self.native_error = native_error
        self.phase = _HTTP_ECHO_SEND_START
        self.pending_body = None
        self.pending_more_body = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Self.Err]]]:
        if self.phase == _HTTP_ECHO_DONE:
            return None
        while True:
            if context.interrupted():
                self.pending_body = None
                self.phase = _HTTP_ECHO_DONE
                return Outcome[NoneType, FailureReason[Self.Err]].failure(
                    FailureReason[Self.Err].interrupted()
                )
            if self.phase == _HTTP_ECHO_SEND_START:
                var st = ffi_bridge_send_http_start(
                    self.invocation,
                    self.status,
                    self.headers._ptr(),
                    c_size_t(self.headers.count),
                    self.has_trailers,
                )
                if st == ASGI_PENDING:
                    return None
                if st != ASGI_OK:
                    self.phase = _HTTP_ECHO_DONE
                    return Outcome[NoneType, FailureReason[Self.Err]].failure(
                        _status_to_failure(st, self.native_error)
                    )
                self.phase = _HTTP_ECHO_RECV
            elif self.phase == _HTTP_ECHO_RECV:
                if self.invocation == c_size_t(0):
                    self.phase = _HTTP_ECHO_DONE
                    return Outcome[NoneType, FailureReason[Self.Err]].failure(
                        FailureReason[Self.Err].expected(
                            self.native_error(AsgiError.invalid())
                        )
                    )
                var raw = CAsgiReceiveEvent.empty()
                var st = ffi_bridge_try_receive(self.invocation, raw)
                if st == ASGI_PENDING:
                    return None
                if st != ASGI_OK:
                    self.phase = _HTTP_ECHO_DONE
                    return Outcome[NoneType, FailureReason[Self.Err]].failure(
                        _status_to_failure(st, self.native_error)
                    )
                var event = AsgiEvent.from_c(raw)
                if event.is_http_request():
                    self.pending_more_body = event.more_body
                    self.pending_body = event^.take_payload()
                    self.phase = _HTTP_ECHO_SEND_BODY
                else:
                    _ = event^
                    if self.has_trailers:
                        self.phase = _HTTP_ECHO_SEND_TRAILERS
                    else:
                        self.phase = _HTTP_ECHO_DONE
                        return Outcome[
                            NoneType, FailureReason[Self.Err]
                        ].success(None)
            elif self.phase == _HTTP_ECHO_SEND_BODY:
                if not self.pending_body:
                    self.phase = _HTTP_ECHO_DONE
                    return Outcome[NoneType, FailureReason[Self.Err]].failure(
                        FailureReason[Self.Err].expected(
                            self.native_error(AsgiError.invalid())
                        )
                    )
                ref b = self.pending_body.value()
                var st: Int32
                if b.kind() == ASGI_BYTES_STATIC:
                    st = ffi_bridge_send_http_body_static(
                        self.invocation,
                        b._as_static_slice(),
                        self.pending_more_body,
                    )
                elif b.kind() == ASGI_BYTES_MOJO_OWNED:
                    st = ffi_bridge_send_http_body_owned(
                        self.invocation,
                        b._peek_mojo_owned(),
                        self.pending_more_body,
                    )
                else:
                    st = ffi_bridge_send_http_body_foreign(
                        self.invocation,
                        b._peek_foreign(),
                        self.pending_more_body,
                    )
                if st == ASGI_PENDING:
                    # Rust did NOT take ownership; retain `self.pending_body` for the next poll!
                    return None
                if st == ASGI_OK:
                    b._commit_transferred()
                    self.pending_body = None
                    if self.pending_more_body:
                        self.phase = _HTTP_ECHO_RECV
                    elif self.has_trailers:
                        self.phase = _HTTP_ECHO_SEND_TRAILERS
                    else:
                        self.phase = _HTTP_ECHO_DONE
                        return Outcome[
                            NoneType, FailureReason[Self.Err]
                        ].success(None)
                else:
                    self.pending_body = None
                    self.phase = _HTTP_ECHO_DONE
                    return Outcome[NoneType, FailureReason[Self.Err]].failure(
                        _status_to_failure(st, self.native_error)
                    )
            elif self.phase == _HTTP_ECHO_SEND_TRAILERS:
                var st = ffi_bridge_send_http_trailers(
                    self.invocation,
                    self.trailers._ptr(),
                    c_size_t(self.trailers.count),
                    False,
                )
                if st == ASGI_PENDING:
                    return None
                self.phase = _HTTP_ECHO_DONE
                if st != ASGI_OK:
                    return Outcome[NoneType, FailureReason[Self.Err]].failure(
                        _status_to_failure(st, self.native_error)
                    )
                return Outcome[NoneType, FailureReason[Self.Err]].success(None)
            else:
                return None

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(Defect(500, "http echo lost"))


@fieldwise_init
struct _HttpEchoCapture[
    Err: Movable & Deinitable,
    MaxHeaders: Int = 16,
    MaxTrailers: Int = 16,
](Copyable, Movable, UnsafeAuditedCapture):
    var status: UInt16
    var headers: HeaderBuf[Self.MaxHeaders]
    var has_trailers: Bool
    var trailers: HeaderBuf[Self.MaxTrailers]
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_http_echo_op[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int = 16,
    MaxTrailers: Int = 16,
](
    cap: _HttpEchoCapture[Err, MaxHeaders, MaxTrailers],
    mut env: R,
    ctx: RunContext,
) raises MemoryError -> _HttpEchoOp[Err, MaxHeaders, MaxTrailers]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    var tr: HeaderBuf[MaxTrailers]
    if cap.has_trailers:
        tr = cap.trailers.copy()
    else:
        tr = HeaderBuf[MaxTrailers]()
    return _HttpEchoOp[Err, MaxHeaders, MaxTrailers](
        inv,
        cap.status,
        cap.headers.copy(),
        cap.has_trailers,
        tr^,
        cap.native_error,
    )


def asgi_echo_http[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    on_memory: def(MemoryError) thin -> E,
    MaxHeaders: Int = 16,
    MaxTrailers: Int = 16,
](
    construction: EffectConstruction[E, R],
    native_error: def(AsgiError) thin -> E,
    status: UInt16 = UInt16(200),
    headers: HeaderBuf[MaxHeaders] = HeaderBuf[MaxHeaders](),
    has_trailers: Bool = False,
    trailers: HeaderBuf[MaxTrailers] = HeaderBuf[MaxTrailers](),
) -> Effect[NoneType, E, R]:
    """Full-duplex zero-copy HTTP streaming echo executing in a single fused PendingOperation.
    """
    var tr: HeaderBuf[MaxTrailers]
    if has_trailers:
        tr = trailers.copy()
    else:
        tr = HeaderBuf[MaxTrailers]()
    return Effect[NoneType, E, R].pending_reason_with_storage[
        _HttpEchoCapture[E, MaxHeaders, MaxTrailers],
        _HttpEchoOp[E, MaxHeaders, MaxTrailers],
        _make_http_echo_op[E, R, MaxHeaders, MaxTrailers],
    ](
        construction,
        _HttpEchoCapture[E, MaxHeaders, MaxTrailers](
            status, headers.copy(), has_trailers, tr^, native_error
        ),
    )


# ---------------------------------------------------------------------------
# 2. Full-Duplex Zero-Copy WebSocket Echo Loop (single fused PendingOperation)
# ---------------------------------------------------------------------------

comptime _WS_ECHO_RECV_CONNECT = UInt8(0)
comptime _WS_ECHO_SEND_ACCEPT = UInt8(1)
comptime _WS_ECHO_RECV_FRAME = UInt8(2)
comptime _WS_ECHO_SEND_FRAME = UInt8(3)
comptime _WS_ECHO_DONE = UInt8(4)


struct _WsEchoOp[
    Err: Movable & Deinitable,
    MaxHeaders: Int = 16,
](PendingOperation, UnsafeAuditedCapture):
    """Fused in-place WebSocket echo state machine (0 Effect allocs & 0 spinlocks per frame).
    """

    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var subprotocol: CAsgiSlice
    var headers: HeaderBuf[Self.MaxHeaders]
    var native_error: def(AsgiError) thin -> Self.Err
    var phase: UInt8
    var pending_body: Optional[AsgiBytes]
    var pending_is_text: Bool

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        invocation: c_size_t,
        subprotocol: CAsgiSlice,
        var headers: HeaderBuf[Self.MaxHeaders],
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.subprotocol = subprotocol
        self.headers = headers^
        self.native_error = native_error
        self.phase = _WS_ECHO_RECV_CONNECT
        self.pending_body = None
        self.pending_is_text = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Self.Err]]]:
        if self.phase == _WS_ECHO_DONE:
            return None
        while True:
            if context.interrupted():
                self.pending_body = None
                self.phase = _WS_ECHO_DONE
                return Outcome[NoneType, FailureReason[Self.Err]].failure(
                    FailureReason[Self.Err].interrupted()
                )
            if self.phase == _WS_ECHO_RECV_CONNECT:
                if self.invocation == c_size_t(0):
                    self.phase = _WS_ECHO_DONE
                    return Outcome[NoneType, FailureReason[Self.Err]].failure(
                        FailureReason[Self.Err].expected(
                            self.native_error(AsgiError.invalid())
                        )
                    )
                var raw = CAsgiReceiveEvent.empty()
                var st = ffi_bridge_try_receive(self.invocation, raw)
                if st == ASGI_PENDING:
                    return None
                if st != ASGI_OK:
                    self.phase = _WS_ECHO_DONE
                    return Outcome[NoneType, FailureReason[Self.Err]].failure(
                        _status_to_failure(st, self.native_error)
                    )
                var event = AsgiEvent.from_c(raw)
                var is_connect = event.is_ws_connect()
                _ = event^
                if not is_connect:
                    self.phase = _WS_ECHO_DONE
                    return Outcome[NoneType, FailureReason[Self.Err]].success(
                        None
                    )
                self.phase = _WS_ECHO_SEND_ACCEPT
            elif self.phase == _WS_ECHO_SEND_ACCEPT:
                var st = ffi_bridge_send_ws_accept(
                    self.invocation,
                    self.subprotocol,
                    self.headers._ptr(),
                    c_size_t(self.headers.count),
                )
                if st == ASGI_PENDING:
                    return None
                if st != ASGI_OK:
                    self.phase = _WS_ECHO_DONE
                    return Outcome[NoneType, FailureReason[Self.Err]].failure(
                        _status_to_failure(st, self.native_error)
                    )
                self.phase = _WS_ECHO_RECV_FRAME
            elif self.phase == _WS_ECHO_RECV_FRAME:
                var raw = CAsgiReceiveEvent.empty()
                var st = ffi_bridge_try_receive(self.invocation, raw)
                if st == ASGI_PENDING:
                    return None
                if st != ASGI_OK:
                    self.phase = _WS_ECHO_DONE
                    return Outcome[NoneType, FailureReason[Self.Err]].failure(
                        _status_to_failure(st, self.native_error)
                    )
                var event = AsgiEvent.from_c(raw)
                if event.is_ws_text() or event.is_ws_bytes():
                    self.pending_is_text = event.is_ws_text()
                    self.pending_body = event^.take_payload()
                    self.phase = _WS_ECHO_SEND_FRAME
                else:
                    _ = event^
                    self.phase = _WS_ECHO_DONE
                    return Outcome[NoneType, FailureReason[Self.Err]].success(
                        None
                    )
            elif self.phase == _WS_ECHO_SEND_FRAME:
                if not self.pending_body:
                    self.phase = _WS_ECHO_DONE
                    return Outcome[NoneType, FailureReason[Self.Err]].failure(
                        FailureReason[Self.Err].expected(
                            self.native_error(AsgiError.invalid())
                        )
                    )
                ref b = self.pending_body.value()
                var st: Int32
                if b.kind() == ASGI_BYTES_STATIC:
                    st = ffi_bridge_send_ws_frame_static(
                        self.invocation,
                        self.pending_is_text,
                        b._as_static_slice(),
                    )
                elif b.kind() == ASGI_BYTES_MOJO_OWNED:
                    st = ffi_bridge_send_ws_frame_owned(
                        self.invocation,
                        self.pending_is_text,
                        b._peek_mojo_owned(),
                    )
                else:
                    st = ffi_bridge_send_ws_frame_foreign(
                        self.invocation,
                        self.pending_is_text,
                        b._peek_foreign(),
                    )
                if st == ASGI_PENDING:
                    # Rust did NOT take ownership; retain `self.pending_body` for the next poll!
                    return None
                if st == ASGI_OK:
                    b._commit_transferred()
                    self.pending_body = None
                    self.phase = _WS_ECHO_RECV_FRAME
                else:
                    self.pending_body = None
                    self.phase = _WS_ECHO_DONE
                    return Outcome[NoneType, FailureReason[Self.Err]].failure(
                        _status_to_failure(st, self.native_error)
                    )
            else:
                return None

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(Defect(500, "ws echo lost"))


@fieldwise_init
struct _WsEchoCapture[
    Err: Movable & Deinitable,
    MaxHeaders: Int = 16,
](Copyable, Movable, UnsafeAuditedCapture):
    var subprotocol: CAsgiSlice
    var headers: HeaderBuf[Self.MaxHeaders]
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_ws_echo_op[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int = 16,
](
    cap: _WsEchoCapture[Err, MaxHeaders], mut env: R, ctx: RunContext
) raises MemoryError -> _WsEchoOp[Err, MaxHeaders]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    return _WsEchoOp[Err, MaxHeaders](
        inv, cap.subprotocol, cap.headers.copy(), cap.native_error
    )


def asgi_echo_ws[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    on_memory: def(MemoryError) thin -> E,
    MaxHeaders: Int = 16,
](
    construction: EffectConstruction[E, R],
    native_error: def(AsgiError) thin -> E,
    subprotocol: StaticString = "",
    headers: HeaderBuf[MaxHeaders] = HeaderBuf[MaxHeaders](),
) -> Effect[NoneType, E, R]:
    """Receive `websocket.connect`, accept, and echo text/binary frames zero-copy until close.
    """
    return Effect[NoneType, E, R].pending_reason_with_storage[
        _WsEchoCapture[E, MaxHeaders],
        _WsEchoOp[E, MaxHeaders],
        _make_ws_echo_op[E, R, MaxHeaders],
    ](
        construction,
        _WsEchoCapture[E, MaxHeaders](
            CAsgiSlice.from_static(subprotocol), headers.copy(), native_error
        ),
    )


def asgi_deny_ws[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](
    construction: EffectConstruction[E, R],
    native_error: def(AsgiError) thin -> E,
    code: UInt16 = UInt16(1008),
    reason: StaticString = "forbidden",
) -> Effect[NoneType, E, R]:
    """Receive `websocket.connect` and deny upgrade (HTTP 403 + Connection: close).
    """
    return asgi_send_ws_close[E, R](construction, native_error, code, reason)
