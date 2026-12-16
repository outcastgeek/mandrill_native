"""Pure PendingOperation implementations returning universal Effect[A, E, R]."""

from std.collections import Array
from std.ffi import c_size_t
from std.memory import unsafe_memcpy
from effect import (
    Clock,
    ClockError,
    ClockTick,
    Defect,
    Duration,
    Effect,
    EffectConstruction,
    FailureReason,
    LibraryDefect,
    MemoryError,
    MonotonicClock,
    Outcome,
    PendingOperation,
    PreparedMemory,
    Refusal,
    RunContext,
    SleepingClock,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.memory.ffi_bridge import (
    MojoWakeBox,
    pin_in_memory,
    pinned_ptr,
    unpin_and_drop,
    wake_mojo_from_rust,
)
from .bytes import (
    ASGI_BYTES_MOJO_OWNED,
    ASGI_BYTES_STATIC,
    AsgiBytes,
)
from .capabilities import HasAsgiRequest
from .errors import AsgiError
from .ffi import (
    ASGI_ERR_CANCELLED,
    ASGI_ERR_DISCONNECTED,
    ASGI_OK,
    ASGI_PENDING,
    CAsgiBlockingJobFn,
    CAsgiHeaderPair,
    CAsgiReceiveEvent,
    CAsgiSlice,
    ffi_bridge_send_http_body_foreign,
    ffi_bridge_send_http_body_owned,
    ffi_bridge_send_http_body_static,
    ffi_bridge_send_http_complete_owned,
    ffi_bridge_send_http_complete_static,
    ffi_bridge_send_http_start,
    ffi_bridge_send_http_trailers,
    ffi_bridge_send_lifespan,
    ffi_bridge_send_ws_accept,
    ffi_bridge_send_ws_close,
    ffi_bridge_send_ws_frame_foreign,
    ffi_bridge_send_ws_frame_owned,
    ffi_bridge_send_ws_frame_static,
    ffi_bridge_try_receive,
    ffi_tokio_blocking_destroy,
    ffi_tokio_blocking_poll,
    ffi_tokio_blocking_start,
    ffi_tokio_sleep_cancel,
    ffi_tokio_sleep_destroy,
    ffi_tokio_sleep_poll,
    ffi_tokio_sleep_start,
)
from .runtime import AsgiTokioRuntime, HasTokioRuntime
from .static_http import StaticHeader
from .types import AsgiEvent


# ---------------------------------------------------------------------------
# Zero-heap inline header buffer (consumer-explicit comptime capacity)
# ---------------------------------------------------------------------------


struct HeaderBuf[MaxHeaders: Int](Copyable, Movable, UnsafeAuditedCapture):
    """Fixed-capacity inline ASGI header list (zero heap allocations)."""

    comptime MAX_HEADERS = Self.MaxHeaders
    var pairs: Array[CAsgiHeaderPair, Self.MaxHeaders]
    var count: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def __init__(out self):
        comptime assert (
            Self.MaxHeaders >= 1
        ), "HeaderBuf MaxHeaders must be >= 1"
        self.pairs = Array[CAsgiHeaderPair, Self.MaxHeaders](uninitialized=True)
        self.count = 0

    @inline(.always)
    def __init__(out self, *, copy: Self):
        comptime assert (
            Self.MaxHeaders >= 1
        ), "HeaderBuf MaxHeaders must be >= 1"
        self.pairs = Array[CAsgiHeaderPair, Self.MaxHeaders](uninitialized=True)
        self.count = copy.count
        if copy.count > 0:
            unsafe_memcpy(
                dest=Pointer(to=self.pairs[0]),
                src=Pointer(to=copy.pairs[0]),
                count=copy.count,
            )

    @inline(.always)
    def __init__(out self, *, deinit move: Self):
        comptime assert (
            Self.MaxHeaders >= 1
        ), "HeaderBuf MaxHeaders must be >= 1"
        self.pairs = Array[CAsgiHeaderPair, Self.MaxHeaders](uninitialized=True)
        self.count = move.count
        if move.count > 0:
            unsafe_memcpy(
                dest=Pointer(to=self.pairs[0]),
                src=Pointer(to=move.pairs[0]),
                count=move.count,
            )

    @inline(.always)
    def push_static[name: StaticString, value: StaticString](mut self) -> Bool:
        """Append a compile-time validated `StaticHeader[name, value]`."""
        if self.count >= Self.MaxHeaders:
            return False
        self.pairs[self.count] = StaticHeader[name, value].to_c_pair()
        self.count += 1
        return True

    @inline(.always)
    def push_raw(mut self, name: CAsgiSlice, value: CAsgiSlice) -> Bool:
        if self.count >= Self.MaxHeaders:
            return False
        self.pairs[self.count] = CAsgiHeaderPair(name, value)
        self.count += 1
        return True

    @inline(.always)
    def _ptr(ref self) -> c_size_t:
        if self.count == 0:
            return c_size_t(0)
        return c_size_t(Int(Pointer(to=self.pairs[0])))


def _status_to_failure[
    Err: Movable & Deinitable
](status: Int32, native_error: def(AsgiError) thin -> Err) -> FailureReason[
    Err
]:
    if status == ASGI_ERR_CANCELLED:
        return FailureReason[Err].interrupted()
    return FailureReason[Err].expected(
        native_error(AsgiError.from_status(status))
    )


# ---------------------------------------------------------------------------
# 1. AsgiReceiveOp: non-blocking pull of HTTP / WebSocket / Lifespan events
# ---------------------------------------------------------------------------


struct _ReceiveOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = AsgiEvent
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        invocation: c_size_t,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[AsgiEvent, FailureReason[Self.Err]]]:
        if context.interrupted():
            return Outcome[AsgiEvent, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        if self.invocation == c_size_t(0):
            return Outcome[AsgiEvent, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].expected(
                    self.native_error(AsgiError.invalid())
                )
            )
        var raw = CAsgiReceiveEvent.empty()
        var st = ffi_bridge_try_receive(self.invocation, raw)
        if st == ASGI_PENDING:
            return None
        if st != ASGI_OK:
            return Outcome[AsgiEvent, FailureReason[Self.Err]].failure(
                _status_to_failure(st, self.native_error)
            )
        return Outcome[AsgiEvent, FailureReason[Self.Err]].success(
            AsgiEvent.from_c(raw)
        )

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


@fieldwise_init
struct _ErrMapperCapture[Err: Movable & Deinitable](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_receive_op[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    cap: _ErrMapperCapture[Err], mut env: R, ctx: RunContext
) raises MemoryError -> _ReceiveOp[Err]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    return _ReceiveOp[Err](inv, cap.native_error)


def asgi_receive[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
) -> Effect[AsgiEvent, Err, R]:
    """Pull the next ASGI 3.0 event (`http.request`, `websocket.*`, `lifespan.*`).
    """
    return Effect[AsgiEvent, Err, R].pending_reason_with_storage[
        _ErrMapperCapture[Err],
        _ReceiveOp[Err],
        _make_receive_op[Err, R],
    ](construction, _ErrMapperCapture[Err](native_error))


# ---------------------------------------------------------------------------
# 2. HTTP Start / Body / Trailers / Single-Shot Complete Operations
# ---------------------------------------------------------------------------


struct _SendHttpStartOp[Err: Movable & Deinitable, MaxHeaders: Int](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var status: UInt16
    var headers: HeaderBuf[Self.MaxHeaders]
    var has_trailers: Bool
    var native_error: def(AsgiError) thin -> Self.Err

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
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.status = status
        self.headers = headers^
        self.has_trailers = has_trailers
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Self.Err]]]:
        if context.interrupted():
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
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
struct _HttpStartCapture[Err: Movable & Deinitable, MaxHeaders: Int](
    Copyable, Movable, UnsafeAuditedCapture
):
    var status: UInt16
    var headers: HeaderBuf[Self.MaxHeaders]
    var has_trailers: Bool
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_http_start_op[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int,
](
    cap: _HttpStartCapture[Err, MaxHeaders], mut env: R, ctx: RunContext
) raises MemoryError -> _SendHttpStartOp[Err, MaxHeaders]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    return _SendHttpStartOp[Err, MaxHeaders](
        inv,
        cap.status,
        cap.headers.copy(),
        cap.has_trailers,
        cap.native_error,
    )


def asgi_send_http_start[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int,
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    status: UInt16,
    headers: HeaderBuf[MaxHeaders],
    has_trailers: Bool = False,
) -> Effect[NoneType, Err, R]:
    return Effect[NoneType, Err, R].pending_reason_with_storage[
        _HttpStartCapture[Err, MaxHeaders],
        _SendHttpStartOp[Err, MaxHeaders],
        _make_http_start_op[Err, R, MaxHeaders],
    ](
        construction,
        _HttpStartCapture[Err, MaxHeaders](
            status, headers.copy(), has_trailers, native_error
        ),
    )


struct _SendHttpBodyOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var body: Optional[AsgiBytes]
    var more_body: Bool
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        invocation: c_size_t,
        var body: AsgiBytes,
        more_body: Bool,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.body = body^
        self.more_body = more_body
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Self.Err]]]:
        if context.interrupted():
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        if not self.body:
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].expected(
                    self.native_error(AsgiError.invalid())
                )
            )
        ref b = self.body.value()
        var st: Int32
        if b.kind() == ASGI_BYTES_STATIC:
            st = ffi_bridge_send_http_body_static(
                self.invocation, b._as_static_slice(), self.more_body
            )
        elif b.kind() == ASGI_BYTES_MOJO_OWNED:
            st = ffi_bridge_send_http_body_owned(
                self.invocation, b._peek_mojo_owned(), self.more_body
            )
        else:
            st = ffi_bridge_send_http_body_foreign(
                self.invocation, b._peek_foreign(), self.more_body
            )
        if st == ASGI_PENDING:
            # Rust did NOT take ownership; retain `self.body` for the next poll!
            return None
        if st == ASGI_OK:
            b._commit_transferred()
            self.body = None
            return Outcome[NoneType, FailureReason[Self.Err]].success(None)
        self.body = None
        return Outcome[NoneType, FailureReason[Self.Err]].failure(
            _status_to_failure(st, self.native_error)
        )

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


struct _HttpBodyCapture[Err: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var body: Optional[AsgiBytes]
    var more_body: Bool
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        var body: AsgiBytes,
        more_body: Bool,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.body = body^
        self.more_body = more_body
        self.native_error = native_error


def _make_http_body_op[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    var cap: _HttpBodyCapture[Err], mut env: R, ctx: RunContext
) raises MemoryError -> _SendHttpBodyOp[Err]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    var chunk = cap.body.take() if cap.body else AsgiBytes.empty()
    return _SendHttpBodyOp[Err](inv, chunk^, cap.more_body, cap.native_error)


def asgi_send_http_body[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    var body: AsgiBytes,
    more_body: Bool,
) -> Effect[NoneType, Err, R]:
    return Effect[NoneType, Err, R].pending_once_reason_with_storage[
        _HttpBodyCapture[Err],
        _SendHttpBodyOp[Err],
        _make_http_body_op[Err, R],
    ](construction, _HttpBodyCapture[Err](body^, more_body, native_error))


struct _SendHttpTrailersOp[Err: Movable & Deinitable, MaxHeaders: Int](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var headers: HeaderBuf[Self.MaxHeaders]
    var more_trailers: Bool
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        invocation: c_size_t,
        var headers: HeaderBuf[Self.MaxHeaders],
        more_trailers: Bool,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.headers = headers^
        self.more_trailers = more_trailers
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Self.Err]]]:
        if context.interrupted():
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        var st = ffi_bridge_send_http_trailers(
            self.invocation,
            self.headers._ptr(),
            c_size_t(self.headers.count),
            self.more_trailers,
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
struct _HttpTrailersCapture[Err: Movable & Deinitable, MaxHeaders: Int](
    Copyable, Movable, UnsafeAuditedCapture
):
    var headers: HeaderBuf[Self.MaxHeaders]
    var more_trailers: Bool
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_http_trailers_op[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int,
](
    cap: _HttpTrailersCapture[Err, MaxHeaders], mut env: R, ctx: RunContext
) raises MemoryError -> _SendHttpTrailersOp[Err, MaxHeaders]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    return _SendHttpTrailersOp[Err, MaxHeaders](
        inv, cap.headers.copy(), cap.more_trailers, cap.native_error
    )


def asgi_send_http_trailers[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int,
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    headers: HeaderBuf[MaxHeaders],
    more_trailers: Bool = False,
) -> Effect[NoneType, Err, R]:
    return Effect[NoneType, Err, R].pending_reason_with_storage[
        _HttpTrailersCapture[Err, MaxHeaders],
        _SendHttpTrailersOp[Err, MaxHeaders],
        _make_http_trailers_op[Err, R, MaxHeaders],
    ](
        construction,
        _HttpTrailersCapture[Err, MaxHeaders](
            headers.copy(), more_trailers, native_error
        ),
    )


# --- Atomic single-shot HTTP response fast path (1 FFI call, 0 copies) ---


struct _SendHttpCompleteOp[Err: Movable & Deinitable, MaxHeaders: Int](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var status: UInt16
    var headers: HeaderBuf[Self.MaxHeaders]
    var body: Optional[AsgiBytes]
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        invocation: c_size_t,
        status: UInt16,
        var headers: HeaderBuf[Self.MaxHeaders],
        var body: AsgiBytes,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.status = status
        self.headers = headers^
        self.body = body^
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Self.Err]]]:
        if context.interrupted():
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        if not self.body:
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].expected(
                    self.native_error(AsgiError.invalid())
                )
            )
        ref b = self.body.value()
        var st: Int32
        if b.kind() == ASGI_BYTES_STATIC:
            st = ffi_bridge_send_http_complete_static(
                self.invocation,
                self.status,
                self.headers._ptr(),
                c_size_t(self.headers.count),
                b._as_static_slice(),
            )
        elif b.kind() == ASGI_BYTES_MOJO_OWNED:
            st = ffi_bridge_send_http_complete_owned(
                self.invocation,
                self.status,
                self.headers._ptr(),
                c_size_t(self.headers.count),
                b._peek_mojo_owned(),
            )
        else:
            st = ffi_bridge_send_http_start(
                self.invocation,
                self.status,
                self.headers._ptr(),
                c_size_t(self.headers.count),
                False,
            )
            if st == ASGI_OK:
                st = ffi_bridge_send_http_body_foreign(
                    self.invocation, b._peek_foreign(), False
                )
        if st == ASGI_PENDING:
            return None
        if st == ASGI_OK:
            b._commit_transferred()
            self.body = None
            return Outcome[NoneType, FailureReason[Self.Err]].success(None)
        self.body = None
        return Outcome[NoneType, FailureReason[Self.Err]].failure(
            _status_to_failure(st, self.native_error)
        )

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


struct _HttpCompleteCapture[Err: Movable & Deinitable, MaxHeaders: Int](
    Movable, UnsafeAuditedCapture
):
    var status: UInt16
    var headers: HeaderBuf[Self.MaxHeaders]
    var body: Optional[AsgiBytes]
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        status: UInt16,
        var headers: HeaderBuf[Self.MaxHeaders],
        var body: AsgiBytes,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.status = status
        self.headers = headers^
        self.body = body^
        self.native_error = native_error


def _make_http_complete_op[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int,
](
    var cap: _HttpCompleteCapture[Err, MaxHeaders], mut env: R, ctx: RunContext
) raises MemoryError -> _SendHttpCompleteOp[Err, MaxHeaders]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    var payload = cap.body.take() if cap.body else AsgiBytes.empty()
    return _SendHttpCompleteOp[Err, MaxHeaders](
        inv, cap.status, cap.headers.copy(), payload^, cap.native_error
    )


def asgi_send_http_complete[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int,
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    status: UInt16,
    headers: HeaderBuf[MaxHeaders],
    var body: AsgiBytes,
) -> Effect[NoneType, Err, R]:
    return Effect[NoneType, Err, R].pending_once_reason_with_storage[
        _HttpCompleteCapture[Err, MaxHeaders],
        _SendHttpCompleteOp[Err, MaxHeaders],
        _make_http_complete_op[Err, R, MaxHeaders],
    ](
        construction,
        _HttpCompleteCapture[Err, MaxHeaders](
            status, headers.copy(), body^, native_error
        ),
    )


# ---------------------------------------------------------------------------
# 3. WebSocket Accept / Frame / Close & Lifespan Operations
# ---------------------------------------------------------------------------


struct _SendWsAcceptOp[Err: Movable & Deinitable, MaxHeaders: Int](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var subprotocol: CAsgiSlice
    var headers: HeaderBuf[Self.MaxHeaders]
    var native_error: def(AsgiError) thin -> Self.Err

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

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Self.Err]]]:
        if context.interrupted():
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        var st = ffi_bridge_send_ws_accept(
            self.invocation,
            self.subprotocol,
            self.headers._ptr(),
            c_size_t(self.headers.count),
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
struct _WsAcceptCapture[Err: Movable & Deinitable, MaxHeaders: Int](
    Copyable, Movable, UnsafeAuditedCapture
):
    var subprotocol: CAsgiSlice
    var headers: HeaderBuf[Self.MaxHeaders]
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_ws_accept_op[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int,
](
    cap: _WsAcceptCapture[Err, MaxHeaders], mut env: R, ctx: RunContext
) raises MemoryError -> _SendWsAcceptOp[Err, MaxHeaders]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    return _SendWsAcceptOp[Err, MaxHeaders](
        inv, cap.subprotocol, cap.headers.copy(), cap.native_error
    )


def asgi_send_ws_accept[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int = 1,
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    subprotocol: StaticString = "",
    headers: HeaderBuf[MaxHeaders] = HeaderBuf[MaxHeaders](),
) -> Effect[NoneType, Err, R]:
    return Effect[NoneType, Err, R].pending_reason_with_storage[
        _WsAcceptCapture[Err, MaxHeaders],
        _SendWsAcceptOp[Err, MaxHeaders],
        _make_ws_accept_op[Err, R, MaxHeaders],
    ](
        construction,
        _WsAcceptCapture[Err, MaxHeaders](
            CAsgiSlice.from_static(subprotocol), headers.copy(), native_error
        ),
    )


struct _SendWsFrameOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var is_text: Bool
    var body: Optional[AsgiBytes]
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        invocation: c_size_t,
        is_text: Bool,
        var body: AsgiBytes,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.is_text = is_text
        self.body = body^
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Self.Err]]]:
        if context.interrupted():
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        if not self.body:
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].expected(
                    self.native_error(AsgiError.invalid())
                )
            )
        ref b = self.body.value()
        var st: Int32
        if b.kind() == ASGI_BYTES_STATIC:
            st = ffi_bridge_send_ws_frame_static(
                self.invocation, self.is_text, b._as_static_slice()
            )
        elif b.kind() == ASGI_BYTES_MOJO_OWNED:
            st = ffi_bridge_send_ws_frame_owned(
                self.invocation, self.is_text, b._peek_mojo_owned()
            )
        else:
            st = ffi_bridge_send_ws_frame_foreign(
                self.invocation, self.is_text, b._peek_foreign()
            )
        if st == ASGI_PENDING:
            return None
        if st == ASGI_OK:
            b._commit_transferred()
            self.body = None
            return Outcome[NoneType, FailureReason[Self.Err]].success(None)
        self.body = None
        return Outcome[NoneType, FailureReason[Self.Err]].failure(
            _status_to_failure(st, self.native_error)
        )

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


struct _WsFrameCapture[Err: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var is_text: Bool
    var body: Optional[AsgiBytes]
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        is_text: Bool,
        var body: AsgiBytes,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.is_text = is_text
        self.body = body^
        self.native_error = native_error


def _make_ws_frame_op[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    var cap: _WsFrameCapture[Err], mut env: R, ctx: RunContext
) raises MemoryError -> _SendWsFrameOp[Err]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    var payload = cap.body.take() if cap.body else AsgiBytes.empty()
    return _SendWsFrameOp[Err](inv, cap.is_text, payload^, cap.native_error)


def asgi_send_ws_frame[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    is_text: Bool,
    var body: AsgiBytes,
) -> Effect[NoneType, Err, R]:
    return Effect[NoneType, Err, R].pending_once_reason_with_storage[
        _WsFrameCapture[Err],
        _SendWsFrameOp[Err],
        _make_ws_frame_op[Err, R],
    ](construction, _WsFrameCapture[Err](is_text, body^, native_error))


struct _SendWsCloseOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var code: UInt16
    var reason: CAsgiSlice
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        invocation: c_size_t,
        code: UInt16,
        reason: CAsgiSlice,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.code = code
        self.reason = reason
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Self.Err]]]:
        if context.interrupted():
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        var st = ffi_bridge_send_ws_close(
            self.invocation, self.code, self.reason
        )
        if st == ASGI_PENDING:
            return None
        if st != ASGI_OK and st != ASGI_ERR_DISCONNECTED:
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
struct _WsCloseCapture[Err: Movable & Deinitable](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var code: UInt16
    var reason: CAsgiSlice
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_ws_close_op[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    cap: _WsCloseCapture[Err], mut env: R, ctx: RunContext
) raises MemoryError -> _SendWsCloseOp[Err]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    return _SendWsCloseOp[Err](inv, cap.code, cap.reason, cap.native_error)


def asgi_send_ws_close[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    code: UInt16,
    reason: StaticString = "",
) -> Effect[NoneType, Err, R]:
    return Effect[NoneType, Err, R].pending_reason_with_storage[
        _WsCloseCapture[Err],
        _SendWsCloseOp[Err],
        _make_ws_close_op[Err, R],
    ](
        construction,
        _WsCloseCapture[Err](
            code, CAsgiSlice.from_static(reason), native_error
        ),
    )


struct _SendLifespanOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var event_kind: UInt8
    var message: CAsgiSlice
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        invocation: c_size_t,
        event_kind: UInt8,
        message: CAsgiSlice,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.event_kind = event_kind
        self.message = message
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Self.Err]]]:
        var st = ffi_bridge_send_lifespan(
            self.invocation, self.event_kind, self.message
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
struct _LifespanCapture[Err: Movable & Deinitable](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var event_kind: UInt8
    var message: CAsgiSlice
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_lifespan_op[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    cap: _LifespanCapture[Err], mut env: R, ctx: RunContext
) raises MemoryError -> _SendLifespanOp[Err]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    return _SendLifespanOp[Err](
        inv, cap.event_kind, cap.message, cap.native_error
    )


def asgi_send_lifespan[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    event_kind: UInt8,
    message: StaticString = "",
) -> Effect[NoneType, Err, R]:
    return Effect[NoneType, Err, R].pending_reason_with_storage[
        _LifespanCapture[Err],
        _SendLifespanOp[Err],
        _make_lifespan_op[Err, R],
    ](
        construction,
        _LifespanCapture[Err](
            event_kind, CAsgiSlice.from_static(message), native_error
        ),
    )


# ---------------------------------------------------------------------------
# 4. effect_tokio Sleep & Blocking Pool Effect[A, E, R] Bridges (0% idle CPU)
# ---------------------------------------------------------------------------


struct _TokioSleepOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var rt_handle: c_size_t
    var duration_ms: UInt64
    var mem: PreparedMemory
    var native_error: def(AsgiError) thin -> Self.Err
    var timer_handle: c_size_t
    var wake_ctx: c_size_t
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        rt_handle: c_size_t,
        duration_ms: UInt64,
        var mem: PreparedMemory,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.rt_handle = rt_handle
        self.duration_ms = duration_ms
        self.mem = mem^
        self.native_error = native_error
        self.timer_handle = c_size_t(0)
        self.wake_ctx = c_size_t(0)
        self.done = False

    def _cleanup(mut self):
        if self.timer_handle != c_size_t(0):
            ffi_tokio_sleep_destroy(self.timer_handle)
            self.timer_handle = c_size_t(0)
        if self.wake_ctx != c_size_t(0):
            unpin_and_drop[MojoWakeBox](self.wake_ctx)
            self.wake_ctx = c_size_t(0)

    def __deinit__(deinit self):
        self._cleanup()

    def request_interrupt(mut self):
        if self.timer_handle != c_size_t(0):
            ffi_tokio_sleep_cancel(self.timer_handle)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Self.Err]]]:
        if self.done:
            return None
        if context.interrupted():
            self.done = True
            self._cleanup()
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        if self.timer_handle == c_size_t(0):
            try:
                var maybe_waker = context.arm_return_waker()
                self.wake_ctx = pin_in_memory[MojoWakeBox](
                    self.mem, MojoWakeBox(maybe_waker^)
                )
            except err:
                self.done = True
                return Outcome[NoneType, FailureReason[Self.Err]].failure(
                    FailureReason[Self.Err].refused(Refusal.from_memory(err))
                )
            var st = Int32(-1)
            self.timer_handle = ffi_tokio_sleep_start(
                self.rt_handle,
                self.duration_ms,
                self.wake_ctx,
                wake_mojo_from_rust,
                st,
            )
            if self.timer_handle == c_size_t(0) or st != ASGI_OK:
                self.done = True
                self._cleanup()
                return Outcome[NoneType, FailureReason[Self.Err]].failure(
                    _status_to_failure(st, self.native_error)
                )
        var poll_st = ffi_tokio_sleep_poll(self.timer_handle)
        if poll_st == ASGI_PENDING:
            try:
                var maybe_waker = context.arm_return_waker()
                if case .some(var w) = maybe_waker^:
                    pinned_ptr[MojoWakeBox](self.wake_ctx)[].install(w^)
            except mem_err:
                self.done = True
                self._cleanup()
                return Outcome[NoneType, FailureReason[Self.Err]].failure(
                    FailureReason[Self.Err].refused(
                        Refusal.from_memory(mem_err)
                    )
                )
            return None
        self.done = True
        self._cleanup()
        if poll_st == ASGI_OK:
            return Outcome[NoneType, FailureReason[Self.Err]].success(None)
        return Outcome[NoneType, FailureReason[Self.Err]].failure(
            _status_to_failure(poll_st, self.native_error)
        )

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


@fieldwise_init
struct _SleepCapture[Err: Movable & Deinitable](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var duration_ms: UInt64
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_sleep_op[
    Err: Movable & Deinitable, R: HasTokioRuntime & Deinitable
](
    cap: _SleepCapture[Err], mut env: R, ctx: RunContext
) raises MemoryError -> _TokioSleepOp[Err]:
    return _TokioSleepOp[Err](
        env.tokio_runtime().raw_handle(),
        cap.duration_ms,
        env.memory().try_clone(),
        cap.native_error,
    )


def asgi_tokio_sleep[
    Err: Movable & Deinitable, R: HasTokioRuntime & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    duration_ms: UInt64,
) -> Effect[NoneType, Err, R]:
    """Non-blocking `effect_tokio` sleep returning universal `Effect[NoneType, Err, R]`.
    """
    return Effect[NoneType, Err, R].pending_reason_with_storage[
        _SleepCapture[Err],
        _TokioSleepOp[Err],
        _make_sleep_op[Err, R],
    ](construction, _SleepCapture[Err](duration_ms, native_error))


struct _TokioBlockingOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = Int32
    comptime E = FailureReason[Self.Err]

    var rt_handle: c_size_t
    var job_ctx: c_size_t
    var job_fn: CAsgiBlockingJobFn
    var mem: PreparedMemory
    var native_error: def(AsgiError) thin -> Self.Err
    var job_handle: c_size_t
    var wake_ctx: c_size_t
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        rt_handle: c_size_t,
        job_ctx: c_size_t,
        job_fn: CAsgiBlockingJobFn,
        var mem: PreparedMemory,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.rt_handle = rt_handle
        self.job_ctx = job_ctx
        self.job_fn = job_fn
        self.mem = mem^
        self.native_error = native_error
        self.job_handle = c_size_t(0)
        self.wake_ctx = c_size_t(0)
        self.done = False

    def _cleanup(mut self):
        if self.job_handle != c_size_t(0):
            ffi_tokio_blocking_destroy(self.job_handle)
            self.job_handle = c_size_t(0)
        if self.wake_ctx != c_size_t(0):
            unpin_and_drop[MojoWakeBox](self.wake_ctx)
            self.wake_ctx = c_size_t(0)

    def __deinit__(deinit self):
        self._cleanup()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int32, FailureReason[Self.Err]]]:
        if self.done:
            return None
        if self.job_handle == c_size_t(0):
            if context.interrupted():
                self.done = True
                return Outcome[Int32, FailureReason[Self.Err]].failure(
                    FailureReason[Self.Err].interrupted()
                )
            try:
                var maybe_waker = context.arm_return_waker()
                self.wake_ctx = pin_in_memory[MojoWakeBox](
                    self.mem, MojoWakeBox(maybe_waker^)
                )
            except err:
                self.done = True
                return Outcome[Int32, FailureReason[Self.Err]].failure(
                    FailureReason[Self.Err].refused(Refusal.from_memory(err))
                )
            var st = Int32(-1)
            self.job_handle = ffi_tokio_blocking_start(
                self.rt_handle,
                self.job_ctx,
                self.job_fn,
                self.wake_ctx,
                wake_mojo_from_rust,
                st,
            )
            if self.job_handle == c_size_t(0) or st != ASGI_OK:
                self.done = True
                self._cleanup()
                return Outcome[Int32, FailureReason[Self.Err]].failure(
                    _status_to_failure(st, self.native_error)
                )
        var job_res = Int32(0)
        var poll_st = ffi_tokio_blocking_poll(self.job_handle, job_res)
        if poll_st == ASGI_PENDING:
            try:
                var maybe_waker = context.arm_return_waker()
                if case .some(var w) = maybe_waker^:
                    pinned_ptr[MojoWakeBox](self.wake_ctx)[].install(w^)
            except mem_err:
                self.done = True
                self._cleanup()
                return Outcome[Int32, FailureReason[Self.Err]].failure(
                    FailureReason[Self.Err].refused(
                        Refusal.from_memory(mem_err)
                    )
                )
            return None
        self.done = True
        self._cleanup()
        if poll_st == ASGI_OK:
            if context.interrupted():
                return Outcome[Int32, FailureReason[Self.Err]].failure(
                    FailureReason[Self.Err].interrupted()
                )
            return Outcome[Int32, FailureReason[Self.Err]].success(job_res)
        return Outcome[Int32, FailureReason[Self.Err]].failure(
            _status_to_failure(poll_st, self.native_error)
        )

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


@fieldwise_init
struct _BlockingCapture[Err: Movable & Deinitable](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var job_ctx: c_size_t
    var job_fn: CAsgiBlockingJobFn
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_blocking_op[
    Err: Movable & Deinitable, R: HasTokioRuntime & Deinitable
](
    cap: _BlockingCapture[Err], mut env: R, ctx: RunContext
) raises MemoryError -> _TokioBlockingOp[Err]:
    return _TokioBlockingOp[Err](
        env.tokio_runtime().raw_handle(),
        cap.job_ctx,
        cap.job_fn,
        env.memory().try_clone(),
        cap.native_error,
    )


def asgi_tokio_blocking[
    Err: Movable & Deinitable, R: HasTokioRuntime & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    job_ctx: c_size_t,
    job_fn: CAsgiBlockingJobFn,
) -> Effect[Int32, Err, R]:
    """Run a blocking C-ABI callback on `effect_tokio`'s blocking thread pool.
    """
    return Effect[Int32, Err, R].pending_reason_with_storage[
        _BlockingCapture[Err],
        _TokioBlockingOp[Err],
        _make_blocking_op[Err, R],
    ](construction, _BlockingCapture[Err](job_ctx, job_fn, native_error))


# ---------------------------------------------------------------------------
# Genuine `effect.time.SleepingClock` backed by `effect_tokio::TokioClock`
# ---------------------------------------------------------------------------


struct TokioClockSleep(PendingOperation, UnsafeAuditedCapture):
    """0%-idle-CPU `PendingOperation` implementing `SleepingClock.Sleep` on Tokio.
    """

    comptime A = ClockTick
    comptime E = ClockError

    var rt: AsgiTokioRuntime
    var duration_ms: UInt64
    var mem: PreparedMemory
    var timer_handle: c_size_t
    var wake_ctx: c_size_t
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var rt: AsgiTokioRuntime,
        duration_ms: UInt64,
        var mem: PreparedMemory,
    ):
        self.rt = rt^
        self.duration_ms = duration_ms
        self.mem = mem^
        self.timer_handle = c_size_t(0)
        self.wake_ctx = c_size_t(0)
        self.done = False

    def _cleanup(mut self):
        if self.timer_handle != c_size_t(0):
            ffi_tokio_sleep_destroy(self.timer_handle)
            self.timer_handle = c_size_t(0)
        if self.wake_ctx != c_size_t(0):
            unpin_and_drop[MojoWakeBox](self.wake_ctx)
            self.wake_ctx = c_size_t(0)

    def __deinit__(deinit self):
        self._cleanup()

    def request_interrupt(mut self):
        if self.timer_handle != c_size_t(0):
            ffi_tokio_sleep_cancel(self.timer_handle)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[ClockTick, ClockError]]:
        if self.done:
            return None
        if context.interrupted():
            self.done = True
            self._cleanup()
            return Outcome[ClockTick, ClockError].failure(
                ClockError.interrupted()
            )
        if self.timer_handle == c_size_t(0):
            try:
                var maybe_waker = context.arm_return_waker()
                self.wake_ctx = pin_in_memory[MojoWakeBox](
                    self.mem, MojoWakeBox(maybe_waker^)
                )
            except err:
                self.done = True
                return Outcome[ClockTick, ClockError].failure(
                    ClockError.defect(Defect.from_memory(err))
                )
            var st = Int32(-1)
            self.timer_handle = ffi_tokio_sleep_start(
                self.rt.raw_handle(),
                self.duration_ms,
                self.wake_ctx,
                wake_mojo_from_rust,
                st,
            )
            if self.timer_handle == c_size_t(0) or st != ASGI_OK:
                self.done = True
                self._cleanup()
                if st == ASGI_ERR_CANCELLED:
                    return Outcome[ClockTick, ClockError].failure(
                        ClockError.interrupted()
                    )
                return Outcome[ClockTick, ClockError].failure(
                    ClockError.defect(
                        Defect.library(LibraryDefect.ExternalIoFailure)
                    )
                )
        var poll_st = ffi_tokio_sleep_poll(self.timer_handle)
        if poll_st == ASGI_PENDING:
            try:
                var maybe_waker = context.arm_return_waker()
                if case .some(var w) = maybe_waker^:
                    pinned_ptr[MojoWakeBox](self.wake_ctx)[].install(w^)
            except mem_err:
                self.done = True
                self._cleanup()
                return Outcome[ClockTick, ClockError].failure(
                    ClockError.defect(Defect.from_memory(mem_err))
                )
            return None
        self.done = True
        self._cleanup()
        if poll_st == ASGI_OK:
            return Outcome[ClockTick, ClockError].success(ClockTick())
        if poll_st == ASGI_ERR_CANCELLED:
            return Outcome[ClockTick, ClockError].failure(
                ClockError.interrupted()
            )
        return Outcome[ClockTick, ClockError].failure(
            ClockError.defect(Defect.library(LibraryDefect.ExternalIoFailure))
        )

    def cancelled(self) -> ClockError:
        return ClockError.interrupted()

    def driver_lost(self) -> ClockError:
        return ClockError.defect(Defect.library(LibraryDefect.RunDriverDropped))


struct TokioSleepingClock(SleepingClock, UnsafeAuditedCapture):
    """Genuine `effect.time.SleepingClock` backed by `AsgiTokioRuntime` (`effect_tokio::TokioClock`).

    Enables `effect.time.timeout`, `retry`, `repeat`, `Schedule`, and `sleep_with_storage`
    to park natively at 0% idle CPU on the consumer's shared Tokio runtime.
    """

    comptime Sleep = TokioClockSleep

    var _rt: AsgiTokioRuntime
    var _monotonic: MonotonicClock

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var rt: AsgiTokioRuntime):
        self._rt = rt^
        self._monotonic = MonotonicClock()

    def now(self) -> Duration:
        return self._monotonic.now()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._rt.try_clone())

    def sleep(
        self, duration: Duration, context: RunContext, memory: PreparedMemory
    ) raises MemoryError -> TokioClockSleep:
        return TokioClockSleep(
            self._rt.try_clone(),
            duration.as_milliseconds(),
            memory.try_clone(),
        )
