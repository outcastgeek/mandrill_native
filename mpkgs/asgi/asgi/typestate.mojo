"""Linear/affine comptime ASGI 3.0 protocol typestate handles ("Pit of Success").

Every handle is move-only (non-Copyable) and phase-parameterized. Invalid protocol
sequences cannot compile:
  - Double `http.response.start`
  - Sending `http.response.body` before `http.response.start` or after `finish_body()`
  - Sending body bytes on bodyless statuses (`1xx`, `204`, `205`, `304`)
  - Sending `http.response.trailers` when `trailers=False` or before `finish_body()`
  - Sending WebSocket frames before `accept()` or after `close()`/`deny()`
  - Sending `lifespan.shutdown.complete` before `lifespan.startup.complete`
"""

from std.ffi import c_size_t
from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from .bytes import AsgiBytes
from .capabilities import HasAsgiRequest
from .errors import AsgiError
from .ffi import (
    ASGI_LIFESPAN_SHUTDOWN_COMPLETE,
    ASGI_LIFESPAN_SHUTDOWN_FAILED,
    ASGI_LIFESPAN_STARTUP_COMPLETE,
    ASGI_LIFESPAN_STARTUP_FAILED,
)
from .operations import (
    HeaderBuf,
    asgi_send_http_body,
    asgi_send_http_complete,
    asgi_send_http_start,
    asgi_send_http_trailers,
    asgi_send_lifespan,
    asgi_send_ws_accept,
    asgi_send_ws_close,
    asgi_send_ws_frame,
)
from .static_http import (
    BodyStatus,
    HttpStatus,
    StaticHeader,
    _is_bodyless_status,
)
from .types import AsgiConnection

# HTTP response phases
comptime HTTP_UNSTARTED = 0
comptime HTTP_STREAMING = 1
comptime HTTP_AWAIT_TRAILERS = 2
comptime HTTP_DONE = 3

# WebSocket session phases
comptime WS_CONNECTING = 0
comptime WS_OPEN = 1
comptime WS_CLOSED = 2

# Lifespan phases
comptime LIFESPAN_STARTING = 0
comptime LIFESPAN_RUNNING = 1
comptime LIFESPAN_DONE = 2


@fieldwise_init
struct _HandleMintCapture(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var inv: c_size_t

    @staticmethod
    def audit_capture():
        pass


def _mint_http_handle[
    phase: Int, has_trailers: Bool, body_allowed: Bool
](cap: _HandleMintCapture, var ignored: NoneType) -> HttpResponseHandle[
    phase, has_trailers, body_allowed
]:
    return HttpResponseHandle[phase, has_trailers, body_allowed](cap.inv)


def _mint_ws_handle[
    phase: Int
](cap: _HandleMintCapture, var ignored: NoneType) -> WsSessionHandle[phase]:
    return WsSessionHandle[phase](cap.inv)


def _mint_lifespan_handle[
    phase: Int
](cap: _HandleMintCapture, var ignored: NoneType) -> LifespanHandle[phase]:
    return LifespanHandle[phase](cap.inv)


# ---------------------------------------------------------------------------
# 1. Linear HTTP Response Typestate
# ---------------------------------------------------------------------------


struct HttpResponseHandle[
    phase: Int = HTTP_UNSTARTED,
    has_trailers: Bool = False,
    body_allowed: Bool = True,
](Movable, UnsafeAuditedCapture):
    """Linear ASGI HTTP response handle enforcing valid event ordering at compile time.
    """

    var _invocation: c_size_t

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, invocation: c_size_t):
        self._invocation = invocation

    @staticmethod
    def begin(
        conn: AsgiConnection,
    ) -> HttpResponseHandle[HTTP_UNSTARTED, False, True]:
        return HttpResponseHandle[HTTP_UNSTARTED, False, True](
            conn.invocation_handle()
        )

    def complete_static[
        status: Int,
        content_type: StaticString,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        body: StaticString,
    ) -> Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R] where (
        Self.phase == HTTP_UNSTARTED
    ):
        """Atomic single-shot static response (1 FFI call). Rejects 1xx/204/205/304 and invalid headers at compile time.
        """
        var code = BodyStatus[status].raw()
        var headers = HeaderBuf()
        _ = headers.push_static["content-type", content_type]()
        var inv = self._invocation
        return asgi_send_http_complete[E, R](
            construction,
            native_error,
            code,
            headers,
            AsgiBytes.from_static(body),
        ).map_with_storage[
            _HandleMintCapture,
            HttpResponseHandle[HTTP_DONE, False, True],
            _mint_http_handle[HTTP_DONE, False, True],
        ](
            construction, _HandleMintCapture(inv)
        )

    def complete_bytes[
        status: Int,
        content_type: StaticString,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var body: AsgiBytes,
    ) -> Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R] where (
        Self.phase == HTTP_UNSTARTED
    ):
        """Atomic single-shot zero-copy response from Mojo `AsgiPayloadSegment` or `StaticString`.
        """
        var code = BodyStatus[status].raw()
        var headers = HeaderBuf()
        _ = headers.push_static["content-type", content_type]()
        var inv = self._invocation
        return asgi_send_http_complete[E, R](
            construction,
            native_error,
            code,
            headers,
            body^,
        ).map_with_storage[
            _HandleMintCapture,
            HttpResponseHandle[HTTP_DONE, False, True],
            _mint_http_handle[HTTP_DONE, False, True],
        ](
            construction, _HandleMintCapture(inv)
        )

    def complete_empty[
        status: Int,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int = 16,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        headers: HeaderBuf[MaxHeaders] = HeaderBuf[MaxHeaders](),
    ) -> Effect[HttpResponseHandle[HTTP_DONE, False, False], E, R] where (
        Self.phase == HTTP_UNSTARTED
    ):
        """Commit an empty HTTP response (valid for 204, 205, 304, or any 100..=599 status).
        """
        var code = HttpStatus[status].raw()
        var inv = self._invocation
        return asgi_send_http_complete[E, R, MaxHeaders](
            construction,
            native_error,
            code,
            headers,
            AsgiBytes.empty(),
        ).map_with_storage[
            _HandleMintCapture,
            HttpResponseHandle[HTTP_DONE, False, False],
            _mint_http_handle[HTTP_DONE, False, False],
        ](
            construction, _HandleMintCapture(inv)
        )

    def start[
        status: Int,
        trailers: Bool,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int = 16,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        headers: HeaderBuf[MaxHeaders] = HeaderBuf[MaxHeaders](),
    ) -> Effect[
        HttpResponseHandle[
            HTTP_STREAMING, trailers, not _is_bodyless_status(status)
        ],
        E,
        R,
    ] where (
        Self.phase == HTTP_UNSTARTED
    ):
        """Send `http.response.start`; records `trailers` and body allowance in the return type.
        """
        var code = HttpStatus[status].raw()
        var inv = self._invocation
        comptime AllowsBody = not _is_bodyless_status(status)
        return asgi_send_http_start[E, R, MaxHeaders](
            construction, native_error, code, headers, trailers
        ).map_with_storage[
            _HandleMintCapture,
            HttpResponseHandle[HTTP_STREAMING, trailers, AllowsBody],
            _mint_http_handle[HTTP_STREAMING, trailers, AllowsBody],
        ](
            construction, _HandleMintCapture(inv)
        )

    def send_chunk[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var chunk: AsgiBytes,
    ) -> Effect[
        HttpResponseHandle[HTTP_STREAMING, Self.has_trailers, True], E, R
    ] where (
        Self.phase == HTTP_STREAMING and Self.body_allowed
    ):
        """Stream an intermediate body chunk (`more_body=True`); rejected on 204/304 or after finish.
        """
        var inv = self._invocation
        return asgi_send_http_body[E, R](
            construction, native_error, chunk^, True
        ).map_with_storage[
            _HandleMintCapture,
            HttpResponseHandle[HTTP_STREAMING, Self.has_trailers, True],
            _mint_http_handle[HTTP_STREAMING, Self.has_trailers, True],
        ](
            construction, _HandleMintCapture(inv)
        )

    def finish_body[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var final_chunk: AsgiBytes = AsgiBytes.empty(),
    ) -> Effect[
        HttpResponseHandle[
            HTTP_AWAIT_TRAILERS if Self.has_trailers else HTTP_DONE,
            Self.has_trailers,
            True,
        ],
        E,
        R,
    ] where (
        Self.phase == HTTP_STREAMING and Self.body_allowed
    ):
        """Terminate HTTP body (`more_body=False`), transitioning to AWAIT_TRAILERS or DONE.
        """
        var inv = self._invocation
        comptime NextPhase = HTTP_AWAIT_TRAILERS if Self.has_trailers else HTTP_DONE
        return asgi_send_http_body[E, R](
            construction, native_error, final_chunk^, False
        ).map_with_storage[
            _HandleMintCapture,
            HttpResponseHandle[NextPhase, Self.has_trailers, True],
            _mint_http_handle[NextPhase, Self.has_trailers, True],
        ](
            construction, _HandleMintCapture(inv)
        )

    def send_trailers[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int = 16,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        trailers: HeaderBuf[MaxHeaders],
    ) -> Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R] where (
        Self.phase == HTTP_AWAIT_TRAILERS and Self.has_trailers
    ):
        """Send final HTTP trailers; only compiles if `start[..., trailers=True]` and `finish_body()` ran.
        """
        var inv = self._invocation
        return asgi_send_http_trailers[E, R, MaxHeaders](
            construction, native_error, trailers, False
        ).map_with_storage[
            _HandleMintCapture,
            HttpResponseHandle[HTTP_DONE, False, True],
            _mint_http_handle[HTTP_DONE, False, True],
        ](
            construction, _HandleMintCapture(inv)
        )


# ---------------------------------------------------------------------------
# 2. Linear WebSocket Session Typestate
# ---------------------------------------------------------------------------


struct WsSessionHandle[phase: Int = WS_CONNECTING](
    Movable, UnsafeAuditedCapture
):
    """Linear ASGI WebSocket session handle preventing sends before accept or after close.
    """

    var _invocation: c_size_t

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, invocation: c_size_t):
        self._invocation = invocation

    @staticmethod
    def begin(conn: AsgiConnection) -> WsSessionHandle[WS_CONNECTING]:
        return WsSessionHandle[WS_CONNECTING](conn.invocation_handle())

    def accept[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int = 16,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        subprotocol: StaticString = "",
        headers: HeaderBuf[MaxHeaders] = HeaderBuf[MaxHeaders](),
    ) -> Effect[WsSessionHandle[WS_OPEN], E, R] where (
        Self.phase == WS_CONNECTING
    ):
        var inv = self._invocation
        return asgi_send_ws_accept[E, R, MaxHeaders](
            construction, native_error, subprotocol, headers
        ).map_with_storage[
            _HandleMintCapture,
            WsSessionHandle[WS_OPEN],
            _mint_ws_handle[WS_OPEN],
        ](
            construction, _HandleMintCapture(inv)
        )

    def deny[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        code: UInt16 = UInt16(1008),
        reason: StaticString = "",
    ) -> Effect[WsSessionHandle[WS_CLOSED], E, R] where (
        Self.phase == WS_CONNECTING
    ):
        var inv = self._invocation
        return asgi_send_ws_close[E, R](
            construction, native_error, code, reason
        ).map_with_storage[
            _HandleMintCapture,
            WsSessionHandle[WS_CLOSED],
            _mint_ws_handle[WS_CLOSED],
        ](
            construction, _HandleMintCapture(inv)
        )

    def send_text[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var body: AsgiBytes,
    ) -> Effect[WsSessionHandle[WS_OPEN], E, R] where (Self.phase == WS_OPEN):
        var inv = self._invocation
        return asgi_send_ws_frame[E, R](
            construction, native_error, True, body^
        ).map_with_storage[
            _HandleMintCapture,
            WsSessionHandle[WS_OPEN],
            _mint_ws_handle[WS_OPEN],
        ](
            construction, _HandleMintCapture(inv)
        )

    def send_bytes[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var body: AsgiBytes,
    ) -> Effect[WsSessionHandle[WS_OPEN], E, R] where (Self.phase == WS_OPEN):
        var inv = self._invocation
        return asgi_send_ws_frame[E, R](
            construction, native_error, False, body^
        ).map_with_storage[
            _HandleMintCapture,
            WsSessionHandle[WS_OPEN],
            _mint_ws_handle[WS_OPEN],
        ](
            construction, _HandleMintCapture(inv)
        )

    def close[
        code: Int,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        reason: StaticString = "",
    ) -> Effect[WsSessionHandle[WS_CLOSED], E, R] where (Self.phase == WS_OPEN):
        comptime assert (
            code >= 1000 and code <= 4999
        ), "WebSocket close code must be in RFC 6455 range 1000..=4999"
        var inv = self._invocation
        return asgi_send_ws_close[E, R](
            construction, native_error, UInt16(code), reason
        ).map_with_storage[
            _HandleMintCapture,
            WsSessionHandle[WS_CLOSED],
            _mint_ws_handle[WS_CLOSED],
        ](
            construction, _HandleMintCapture(inv)
        )


# ---------------------------------------------------------------------------
# 3. Linear Lifespan Typestate
# ---------------------------------------------------------------------------


struct LifespanHandle[phase: Int = LIFESPAN_STARTING](
    Movable, UnsafeAuditedCapture
):
    """Linear ASGI lifespan handle enforcing startup before shutdown at compile time.
    """

    var _invocation: c_size_t

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, invocation: c_size_t):
        self._invocation = invocation

    @staticmethod
    def begin(conn: AsgiConnection) -> LifespanHandle[LIFESPAN_STARTING]:
        return LifespanHandle[LIFESPAN_STARTING](conn.invocation_handle())

    def startup_complete[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
    ) -> Effect[LifespanHandle[LIFESPAN_RUNNING], E, R] where (
        Self.phase == LIFESPAN_STARTING
    ):
        var inv = self._invocation
        return asgi_send_lifespan[E, R](
            construction, native_error, ASGI_LIFESPAN_STARTUP_COMPLETE, ""
        ).map_with_storage[
            _HandleMintCapture,
            LifespanHandle[LIFESPAN_RUNNING],
            _mint_lifespan_handle[LIFESPAN_RUNNING],
        ](
            construction, _HandleMintCapture(inv)
        )

    def startup_failed[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        message: StaticString,
    ) -> Effect[LifespanHandle[LIFESPAN_DONE], E, R] where (
        Self.phase == LIFESPAN_STARTING
    ):
        var inv = self._invocation
        return asgi_send_lifespan[E, R](
            construction, native_error, ASGI_LIFESPAN_STARTUP_FAILED, message
        ).map_with_storage[
            _HandleMintCapture,
            LifespanHandle[LIFESPAN_DONE],
            _mint_lifespan_handle[LIFESPAN_DONE],
        ](
            construction, _HandleMintCapture(inv)
        )

    def shutdown_complete[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
    ) -> Effect[LifespanHandle[LIFESPAN_DONE], E, R] where (
        Self.phase == LIFESPAN_RUNNING
    ):
        var inv = self._invocation
        return asgi_send_lifespan[E, R](
            construction, native_error, ASGI_LIFESPAN_SHUTDOWN_COMPLETE, ""
        ).map_with_storage[
            _HandleMintCapture,
            LifespanHandle[LIFESPAN_DONE],
            _mint_lifespan_handle[LIFESPAN_DONE],
        ](
            construction, _HandleMintCapture(inv)
        )

    def shutdown_failed[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        message: StaticString,
    ) -> Effect[LifespanHandle[LIFESPAN_DONE], E, R] where (
        Self.phase == LIFESPAN_RUNNING
    ):
        var inv = self._invocation
        return asgi_send_lifespan[E, R](
            construction, native_error, ASGI_LIFESPAN_SHUTDOWN_FAILED, message
        ).map_with_storage[
            _HandleMintCapture,
            LifespanHandle[LIFESPAN_DONE],
            _mint_lifespan_handle[LIFESPAN_DONE],
        ](
            construction, _HandleMintCapture(inv)
        )
