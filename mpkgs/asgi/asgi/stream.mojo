"""High-level Effect[A, E, R] streaming combinators built on fused zero-alloc PendingOperations."""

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
    PreparedMemory,
    Refusal,
    RunContext,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.encoding.owned import EncodingBytes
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
    asgi_receive,
    asgi_send_ws_close,
)
from .types import AsgiEvent
from .typestate import LifespanHandle, LifespanPhase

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
    MaxHeaders: Int,
    MaxTrailers: Int,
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
    @inline(.always)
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
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


@fieldwise_init
struct _HttpEchoCapture[
    Err: Movable & Deinitable,
    MaxHeaders: Int,
    MaxTrailers: Int,
](Copyable, Movable, UnsafeAuditedCapture):
    var status: UInt16
    var headers: HeaderBuf[Self.MaxHeaders]
    var has_trailers: Bool
    var trailers: HeaderBuf[Self.MaxTrailers]
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_http_echo_op[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int,
    MaxTrailers: Int,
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
    MaxHeaders: Int = 1,
    MaxTrailers: Int = 1,
](
    construction: EffectConstruction[E, R],
    native_error: def(AsgiError) thin -> E,
    status: UInt16,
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
    MaxHeaders: Int,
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
    @inline(.always)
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
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


@fieldwise_init
struct _WsEchoCapture[
    Err: Movable & Deinitable,
    MaxHeaders: Int,
](Copyable, Movable, UnsafeAuditedCapture):
    var subprotocol: CAsgiSlice
    var headers: HeaderBuf[Self.MaxHeaders]
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_ws_echo_op[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int,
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
    MaxHeaders: Int = 1,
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
    code: UInt16,
    reason: StaticString,
) -> Effect[NoneType, E, R]:
    """Receive `websocket.connect` and deny upgrade (HTTP 403 + Connection: close).
    """
    return asgi_send_ws_close[E, R](construction, native_error, code, reason)


# ---------------------------------------------------------------------------
# 3. Bounded Zero-Heap HTTP Request Body Reader (single fused PendingOperation)
# ---------------------------------------------------------------------------


struct _ReadHttpBodyBoundedOp[
    Err: Movable & Deinitable,
    map_err: def(AsgiError) thin -> Err,
](PendingOperation, UnsafeAuditedCapture):
    """Fused in-place bounded HTTP request body reader into consumer-backed `EncodingBytes`.
    """

    comptime A = EncodingBytes
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var max_bytes: Int
    var acc: Optional[EncodingBytes]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()
        require_owned_capture[EncodingBytes]()

    def __init__(
        out self,
        invocation: c_size_t,
        max_bytes: Int,
        var acc: EncodingBytes,
    ):
        self.invocation = invocation
        self.max_bytes = max_bytes
        self.acc = acc^
        self.done = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[EncodingBytes, FailureReason[Self.Err]]]:
        if self.done:
            return None
        if self.max_bytes < 0 or self.invocation == c_size_t(0) or not self.acc:
            self.acc = None
            self.done = True
            return Outcome[EncodingBytes, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].expected(
                    Self.map_err(AsgiError.invalid())
                )
            )
        while True:
            if context.interrupted():
                self.acc = None
                self.done = True
                return Outcome[EncodingBytes, FailureReason[Self.Err]].failure(
                    FailureReason[Self.Err].interrupted()
                )
            var raw = CAsgiReceiveEvent.empty()
            var st = ffi_bridge_try_receive(self.invocation, raw)
            if st == ASGI_PENDING:
                return None
            if st != ASGI_OK:
                self.acc = None
                self.done = True
                return Outcome[EncodingBytes, FailureReason[Self.Err]].failure(
                    _status_to_failure(st, Self.map_err)
                )
            var event = AsgiEvent.from_c(raw)
            if event.is_http_request():
                var chunk = event.payload.as_span()
                var chunk_len = len(chunk)
                var cur_len = len(self.acc.value())
                if chunk_len > self.max_bytes - cur_len:
                    _ = event^
                    self.acc = None
                    self.done = True
                    return Outcome[
                        EncodingBytes, FailureReason[Self.Err]
                    ].failure(
                        FailureReason[Self.Err].expected(
                            Self.map_err(AsgiError.output_limit())
                        )
                    )
                var more = event.more_body
                if chunk_len > 0:
                    var new_len = cur_len + chunk_len
                    try:
                        if not more:
                            self.acc.value().reserve_exact(new_len)
                        elif new_len > self.acc.value().capacity():
                            var cap = self.acc.value().capacity()
                            var doubled = (
                                cap * 2 if cap
                                <= Int.max // 2 else self.max_bytes
                            )
                            var target = min(
                                self.max_bytes, max(new_len, doubled)
                            )
                            try:
                                self.acc.value().reserve_exact(target)
                            except:
                                self.acc.value().reserve_exact(new_len)
                        self.acc.value().extend(chunk)
                    except err:
                        _ = event^
                        self.acc = None
                        self.done = True
                        return Outcome[
                            EncodingBytes, FailureReason[Self.Err]
                        ].failure(
                            FailureReason[Self.Err].refused(
                                Refusal.from_memory(err)
                            )
                        )
                _ = event^
                if not more:
                    self.done = True
                    return Outcome[
                        EncodingBytes, FailureReason[Self.Err]
                    ].success(self.acc.take())
            elif event.is_http_disconnect():
                _ = event^
                self.acc = None
                self.done = True
                return Outcome[EncodingBytes, FailureReason[Self.Err]].failure(
                    FailureReason[Self.Err].expected(
                        Self.map_err(AsgiError.disconnected())
                    )
                )
            else:
                _ = event^
                self.acc = None
                self.done = True
                return Outcome[EncodingBytes, FailureReason[Self.Err]].failure(
                    FailureReason[Self.Err].expected(
                        Self.map_err(AsgiError.protocol())
                    )
                )

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


struct _ReadHttpBodyCapture(Movable, UnsafeAuditedCapture):
    var max_bytes: Int
    var control_memory: Optional[PreparedMemory]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        max_bytes: Int,
        var control_memory: Optional[PreparedMemory] = None,
    ):
        self.max_bytes = max_bytes
        self.control_memory = control_memory^


def _make_read_http_body_op[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    map_err: def(AsgiError) thin -> Err,
](
    cap: _ReadHttpBodyCapture, mut env: R, ctx: RunContext
) raises MemoryError -> _ReadHttpBodyBoundedOp[Err, map_err]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    var mem: PreparedMemory
    if case .some(ref explicit_mem) = cap.control_memory:
        mem = explicit_mem.try_clone()
    else:
        mem = env.memory().try_clone()
    var acc = EncodingBytes(mem)
    return _ReadHttpBodyBoundedOp[Err, map_err](inv, cap.max_bytes, acc^)


def asgi_read_http_body_bounded[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    map_err: def(AsgiError) thin -> E,
    on_mem: def(MemoryError) thin -> E,
](
    construction: EffectConstruction[E, R],
    max_bytes: Int,
    *,
    var control_memory: Optional[PreparedMemory] = None,
) -> Effect[EncodingBytes, E, R]:
    """Read HTTP request body chunks into R-backed `EncodingBytes` with strict `max_bytes` cap.

    Accumulates all `http.request` chunks into `EncodingBytes` backed by `control_memory`
    if provided, otherwise `env.memory()`. Strictly fails with `map_err(AsgiError.output_limit())`
    if accumulated bytes would exceed `max_bytes` (never silently drops bytes and never copies
    heap `String`s).
    """
    return Effect[EncodingBytes, E, R].pending_reason_with_storage[
        _ReadHttpBodyCapture,
        _ReadHttpBodyBoundedOp[E, map_err],
        _make_read_http_body_op[E, R, map_err],
    ](construction, _ReadHttpBodyCapture(max_bytes, control_memory^))


# ---------------------------------------------------------------------------
# 4. Reusable ASGI 3.0 Lifespan State Machine (`LifespanHandle` combinator)
# ---------------------------------------------------------------------------


def _noop_lifespan_hook[R: HasAsgiRequest & Deinitable](mut env: R):
    pass


def _drop_lifespan_done(
    cap: Int, var done: LifespanHandle[LifespanPhase.done]
) -> NoneType:
    return None


def _lifespan_on_shutdown_event[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    map_err: def(AsgiError) thin -> E,
    on_mem: def(MemoryError) thin -> E,
    on_shutdown: def(mut R) thin -> None,
](
    var cap: Int,
    var running: LifespanHandle[LifespanPhase.running],
    var ev: AsgiEvent,
    mut env: R,
) -> Effect[NoneType, E, R]:
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_mem)
    except err:
        running^.abort()
        return Effect[NoneType, E, R].refused(err^, on_mem)
    if ev.is_lifespan_shutdown():
        on_shutdown(env)
        return running^.shutdown_complete[E, R](c, map_err).map_with_storage[
            Int, NoneType, _drop_lifespan_done
        ](c, 0)
    running^.abort()
    return Effect[NoneType, E, R].succeed[on_mem](NoneType(), c.memory())


def _lifespan_wait_for_shutdown[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    map_err: def(AsgiError) thin -> E,
    on_mem: def(MemoryError) thin -> E,
    on_shutdown: def(mut R) thin -> None,
](
    var cap: Int,
    var running: LifespanHandle[LifespanPhase.running],
    mut env: R,
) -> Effect[NoneType, E, R]:
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_mem)
    except err:
        running^.abort()
        return Effect[NoneType, E, R].refused(err^, on_mem)
    return running^.receive_shutdown[
        Int,
        NoneType,
        E,
        R,
        _lifespan_on_shutdown_event[E, R, map_err, on_mem, on_shutdown],
    ](c, map_err, 0)


def _lifespan_on_startup_event[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    map_err: def(AsgiError) thin -> E,
    on_mem: def(MemoryError) thin -> E,
    on_startup: def(mut R) thin -> None,
    on_shutdown: def(mut R) thin -> None,
](cap: Int, var ev: AsgiEvent, mut env: R) -> Effect[NoneType, E, R]:
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_mem)
    except err:
        return Effect[NoneType, E, R].refused(err^, on_mem)
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[NoneType, E, R].succeed[on_mem](NoneType(), c.memory())
    if ev.is_lifespan_startup():
        on_startup(env)
        return LifespanHandle.begin(conn).startup_complete[
            Int,
            NoneType,
            E,
            R,
            _lifespan_wait_for_shutdown[E, R, map_err, on_mem, on_shutdown],
        ](c, map_err, 0)
    return Effect[NoneType, E, R].succeed[on_mem](NoneType(), c.memory())


def asgi_run_lifespan[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    map_err: def(AsgiError) thin -> E,
    on_mem: def(MemoryError) thin -> E,
    on_startup: def(mut R) thin -> None = _noop_lifespan_hook[R],
    on_shutdown: def(mut R) thin -> None = _noop_lifespan_hook[R],
](construction: EffectConstruction[E, R],) -> Effect[NoneType, E, R]:
    """Run the standard ASGI 3.0 Lifespan `startup -> park -> shutdown` state machine.

    Drives linear `LifespanHandle` transitions (`receive(lifespan.startup) -> on_startup(env)
    -> startup_complete() -> receive(lifespan.shutdown) -> on_shutdown(env) ->
    shutdown_complete()`) without duplicating lifespan plumbing in every application.
    """
    return asgi_receive[E, R](construction, map_err).flat_map_with_storage[
        Int,
        NoneType,
        _lifespan_on_startup_event[
            E, R, map_err, on_mem, on_startup, on_shutdown
        ],
    ](construction, 0)
