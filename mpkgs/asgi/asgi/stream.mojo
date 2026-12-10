"""High-level Effect[A, E, R] streaming combinators built on effect.core.iteration.iterate."""

from effect import Effect, EffectConstruction, MemoryError
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.iteration import iterate
from .capabilities import HasAsgiRequest
from .errors import AsgiError
from .operations import (
    HeaderBuf,
    asgi_receive,
    asgi_send_http_body,
    asgi_send_http_start,
    asgi_send_http_trailers,
    asgi_send_ws_accept,
    asgi_send_ws_close,
    asgi_send_ws_frame,
)
from .types import AsgiEvent


# ---------------------------------------------------------------------------
# 1. Full-Duplex Zero-Copy HTTP Echo Loop (constant-frame `iterate`)
# ---------------------------------------------------------------------------


struct _HttpEchoState[E: Movable & Deinitable](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var running: Bool
    var native_error: def(AsgiError) thin -> Self.E

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        running: Bool,
        native_error: def(AsgiError) thin -> Self.E,
    ):
        self.running = running
        self.native_error = native_error


def _http_echo_cond[
    E: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](state: _HttpEchoState[E], env: R) -> Bool:
    return state.running


@fieldwise_init
struct _EchoEventCapture[E: Movable & Deinitable](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var native_error: def(AsgiError) thin -> Self.E

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.E]()


def _echo_next_state[
    E: Movable & Deinitable
](cap: _HttpEchoState[E], var ignored: NoneType) -> _HttpEchoState[E]:
    return cap


def _echo_handle_event[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](cap: _EchoEventCapture[E], var event: AsgiEvent, mut env: R) -> Effect[
    _HttpEchoState[E], E, R
]:
    var construction: EffectConstruction[E, R]
    try:
        construction = EffectConstruction[E, R](
            env.memory().try_clone(), on_memory
        )
    except err:
        return Effect[_HttpEchoState[E], E, R].refused(err^, on_memory)
    if event.is_http_request():
        var more = event.more_body
        var body = event^.take_payload()
        return asgi_send_http_body[E, R](
            construction, cap.native_error, body^, more
        ).map_with_storage[
            _HttpEchoState[E],
            _HttpEchoState[E],
            _echo_next_state[E],
        ](
            construction, _HttpEchoState[E](more, cap.native_error)
        )
    return Effect[_HttpEchoState[E], E, R].succeed[on_memory](
        _HttpEchoState[E](False, cap.native_error), construction.memory()
    )


def _http_echo_step[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](var state: _HttpEchoState[E], mut env: R) -> Effect[_HttpEchoState[E], E, R]:
    var construction: EffectConstruction[E, R]
    try:
        construction = EffectConstruction[E, R](
            env.memory().try_clone(), on_memory
        )
    except err:
        return Effect[_HttpEchoState[E], E, R].refused(err^, on_memory)
    return asgi_receive[E, R](
        construction, state.native_error
    ).flat_map_with_storage[
        _EchoEventCapture[E],
        _HttpEchoState[E],
        _echo_handle_event[E, R, on_memory],
    ](
        construction, _EchoEventCapture[E](state.native_error)
    )


@fieldwise_init
struct _EchoStartCapture[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    on_memory: def(MemoryError) thin -> E,
    MaxTrailers: Int = 16,
](Copyable, Movable, UnsafeAuditedCapture):
    var native_error: def(AsgiError) thin -> Self.E
    var has_trailers: Bool
    var trailers: HeaderBuf[Self.MaxTrailers]

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.E]()


def _drop_echo_state[
    E: Movable & Deinitable
](cap: Int, var state: _HttpEchoState[E]) -> NoneType:
    return None


def _finish_echo_with_trailers[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    on_memory: def(MemoryError) thin -> E,
    MaxTrailers: Int = 16,
](
    cap: _EchoStartCapture[E, R, on_memory, MaxTrailers],
    var state: _HttpEchoState[E],
    mut env: R,
) -> Effect[NoneType, E, R]:
    var construction: EffectConstruction[E, R]
    try:
        construction = EffectConstruction[E, R](
            env.memory().try_clone(), on_memory
        )
    except err:
        return Effect[NoneType, E, R].refused(err^, on_memory)
    if cap.has_trailers:
        return asgi_send_http_trailers[E, R, MaxTrailers](
            construction, cap.native_error, cap.trailers, False
        )
    return Effect[NoneType, E, R].succeed[on_memory](
        NoneType(), construction.memory()
    )


def _run_echo_loop[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    on_memory: def(MemoryError) thin -> E,
    MaxTrailers: Int = 16,
](
    cap: _EchoStartCapture[E, R, on_memory, MaxTrailers],
    var ignored: NoneType,
    mut env: R,
) -> Effect[NoneType, E, R]:
    var construction: EffectConstruction[E, R]
    try:
        construction = EffectConstruction[E, R](
            env.memory().try_clone(), on_memory
        )
    except err:
        return Effect[NoneType, E, R].refused(err^, on_memory)
    var init = Effect[_HttpEchoState[E], E, R].succeed[on_memory](
        _HttpEchoState[E](True, cap.native_error), construction.memory()
    )
    var looped = iterate[
        _HttpEchoState[E],
        E,
        R,
        _http_echo_cond[E, R],
        _http_echo_step[E, R, on_memory],
        on_memory,
    ](init^, construction.memory())
    if cap.has_trailers:
        return looped^.flat_map_with_storage[
            _EchoStartCapture[E, R, on_memory, MaxTrailers],
            NoneType,
            _finish_echo_with_trailers[E, R, on_memory, MaxTrailers],
        ](construction, cap.copy())
    return looped^.map_with_storage[Int, NoneType, _drop_echo_state[E]](
        construction, 0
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
    """Full-duplex zero-copy HTTP streaming echo built on constant-frame `iterate`.
    """
    return asgi_send_http_start[E, R, MaxHeaders](
        construction, native_error, status, headers, has_trailers
    ).flat_map_with_storage[
        _EchoStartCapture[E, R, on_memory, MaxTrailers],
        NoneType,
        _run_echo_loop[E, R, on_memory, MaxTrailers],
    ](
        construction,
        _EchoStartCapture[E, R, on_memory, MaxTrailers](
            native_error, has_trailers, trailers.copy()
        ),
    )


# ---------------------------------------------------------------------------
# 2. Full-Duplex Zero-Copy WebSocket Echo Loop (constant-frame `iterate`)
# ---------------------------------------------------------------------------


struct _WsEchoState[E: Movable & Deinitable](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var running: Bool
    var native_error: def(AsgiError) thin -> Self.E

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        running: Bool,
        native_error: def(AsgiError) thin -> Self.E,
    ):
        self.running = running
        self.native_error = native_error


def _ws_echo_cond[
    E: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](state: _WsEchoState[E], env: R) -> Bool:
    return state.running


def _ws_next_state[
    E: Movable & Deinitable
](cap: _WsEchoState[E], var ignored: NoneType) -> _WsEchoState[E]:
    return cap


def _ws_handle_event[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](cap: _EchoEventCapture[E], var event: AsgiEvent, mut env: R) -> Effect[
    _WsEchoState[E], E, R
]:
    var construction: EffectConstruction[E, R]
    try:
        construction = EffectConstruction[E, R](
            env.memory().try_clone(), on_memory
        )
    except err:
        return Effect[_WsEchoState[E], E, R].refused(err^, on_memory)
    if event.is_ws_text() or event.is_ws_bytes():
        var is_text = event.is_ws_text()
        var body = event^.take_payload()
        return asgi_send_ws_frame[E, R](
            construction, cap.native_error, is_text, body^
        ).map_with_storage[
            _WsEchoState[E],
            _WsEchoState[E],
            _ws_next_state[E],
        ](
            construction, _WsEchoState[E](True, cap.native_error)
        )
    return Effect[_WsEchoState[E], E, R].succeed[on_memory](
        _WsEchoState[E](False, cap.native_error), construction.memory()
    )


def _ws_echo_step[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](var state: _WsEchoState[E], mut env: R) -> Effect[_WsEchoState[E], E, R]:
    var construction: EffectConstruction[E, R]
    try:
        construction = EffectConstruction[E, R](
            env.memory().try_clone(), on_memory
        )
    except err:
        return Effect[_WsEchoState[E], E, R].refused(err^, on_memory)
    return asgi_receive[E, R](
        construction, state.native_error
    ).flat_map_with_storage[
        _EchoEventCapture[E],
        _WsEchoState[E],
        _ws_handle_event[E, R, on_memory],
    ](
        construction, _EchoEventCapture[E](state.native_error)
    )


def _drop_ws_state[
    E: Movable & Deinitable
](cap: Int, var state: _WsEchoState[E]) -> NoneType:
    return None


@fieldwise_init
struct _WsAcceptAndLoopCapture[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    on_memory: def(MemoryError) thin -> E,
    MaxHeaders: Int = 16,
](Copyable, Movable, UnsafeAuditedCapture):
    var native_error: def(AsgiError) thin -> Self.E
    var subprotocol: StaticString
    var headers: HeaderBuf[Self.MaxHeaders]

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.E]()


def _ws_after_accept[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    on_memory: def(MemoryError) thin -> E,
    MaxHeaders: Int = 16,
](
    cap: _WsAcceptAndLoopCapture[E, R, on_memory, MaxHeaders],
    var ignored: NoneType,
    mut env: R,
) -> Effect[NoneType, E, R]:
    var construction: EffectConstruction[E, R]
    try:
        construction = EffectConstruction[E, R](
            env.memory().try_clone(), on_memory
        )
    except err:
        return Effect[NoneType, E, R].refused(err^, on_memory)
    var init = Effect[_WsEchoState[E], E, R].succeed[on_memory](
        _WsEchoState[E](True, cap.native_error), construction.memory()
    )
    return iterate[
        _WsEchoState[E],
        E,
        R,
        _ws_echo_cond[E, R],
        _ws_echo_step[E, R, on_memory],
        on_memory,
    ](init^, construction.memory()).map_with_storage[
        Int, NoneType, _drop_ws_state[E]
    ](
        construction, 0
    )


def _ws_after_connect[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    on_memory: def(MemoryError) thin -> E,
    MaxHeaders: Int = 16,
](
    cap: _WsAcceptAndLoopCapture[E, R, on_memory, MaxHeaders],
    var event: AsgiEvent,
    mut env: R,
) -> Effect[NoneType, E, R]:
    var construction: EffectConstruction[E, R]
    try:
        construction = EffectConstruction[E, R](
            env.memory().try_clone(), on_memory
        )
    except err:
        return Effect[NoneType, E, R].refused(err^, on_memory)
    if not event.is_ws_connect():
        return Effect[NoneType, E, R].succeed[on_memory](
            NoneType(), construction.memory()
        )
    return asgi_send_ws_accept[E, R, MaxHeaders](
        construction, cap.native_error, cap.subprotocol, cap.headers
    ).flat_map_with_storage[
        _WsAcceptAndLoopCapture[E, R, on_memory, MaxHeaders],
        NoneType,
        _ws_after_accept[E, R, on_memory, MaxHeaders],
    ](
        construction, cap.copy()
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
    return asgi_receive[E, R](construction, native_error).flat_map_with_storage[
        _WsAcceptAndLoopCapture[E, R, on_memory, MaxHeaders],
        NoneType,
        _ws_after_connect[E, R, on_memory, MaxHeaders],
    ](
        construction,
        _WsAcceptAndLoopCapture[E, R, on_memory, MaxHeaders](
            native_error, subprotocol, headers.copy()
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
