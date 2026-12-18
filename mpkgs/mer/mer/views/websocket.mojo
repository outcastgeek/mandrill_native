"""Conditional-linear ASGI WebSocket session typestate (`MerWebSocketSession[phase]`) for
`@mpkgs/mer` (`mer.views.websocket`).

Wraps `asgi.WebSocketHandle[phase: WsPhase]` with Mojo 1.3.0 conditional linearity
(`Deinitable where phase == .closed else "..."`), preventing protocol misuse at compile time:
- `accept`, `accept_subprotocol`, and `deny` are ONLY callable in `WsPhase.connecting` and
  consume `self` linearly (`deinit self`).
- `receive`, `send_text`, `send_bytes`, `send_json`, `close`, and `close_runtime` are ONLY
  callable in `WsPhase.open`.
- `accept` / `accept_subprotocol` / `receive` / `send_text` / `send_bytes` / `send_json`
  use continuation-passing so the next-phase non-`Deinitable` `MerWebSocketSession[WsPhase.open]`
  is handed straight to the continuation without escaping into `Effect[A, E, R]`.
- `deny` / `close` / `close_runtime` return `Effect[MerWebSocketSession[WsPhase.closed], ...]`
  whose terminal `.closed` phase IS `Deinitable`.
- `abort()` explicitly releases an incomplete handle on unrecoverable refusal paths.
"""

from std.collections.string import StringSpan
from effect import Effect, EffectConstruction, HasMemory, Outcome
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    AsgiEvent,
    AsgiScope,
    HasAsgiRequest,
    HeaderBuf,
    WebSocketHandle,
    WsPhase,
)
from ..http import (
    MerError,
    MerJsonWritable,
    MerRequest,
    encode_writable_json_bytes,
)
from ..http.response import _mer_on_memory


# ---------------------------------------------------------------------------
# Internal Thin Error & Continuation Adapters
# ---------------------------------------------------------------------------


def _mer_ws_native_error[E: Movable & Deinitable](err: AsgiError) -> MerError[E]:
    return MerError[E].from_asgi(err)


struct _MerWsContCap[C: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var user_cap: Self.C
    var scope: AsgiScope

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        AsgiScope.audit_capture()

    def __init__(out self, var user_cap: Self.C, scope: AsgiScope):
        self.user_cap = user_cap^
        self.scope = scope

    def into_parts(deinit self) -> Tuple[Self.C, AsgiScope]:
        return (self.user_cap^, self.scope)


def _run_ws_open_cont[
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    cont: def(var C, var MerWebSocketSession[WsPhase.open], mut R) thin -> Effect[
        B, MerError[E], R
    ],
](
    var cap: _MerWsContCap[C],
    var ws: WebSocketHandle[WsPhase.open],
    mut env: R,
) -> Effect[B, MerError[E], R]:
    var user_cap, scope = cap^.into_parts()
    var session = MerWebSocketSession[WsPhase.open](ws^, scope)
    return cont(user_cap^, session^, env)


def _run_ws_recv_cont[
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    cont: def(
        var C, var MerWebSocketSession[WsPhase.open], var AsgiEvent, mut R
    ) thin -> Effect[B, MerError[E], R],
](
    var cap: _MerWsContCap[C],
    var ws: WebSocketHandle[WsPhase.open],
    var ev: AsgiEvent,
    mut env: R,
) -> Effect[B, MerError[E], R]:
    var user_cap, scope = cap^.into_parts()
    var session = MerWebSocketSession[WsPhase.open](ws^, scope)
    return cont(user_cap^, session^, ev^, env)


def _wrap_closed_ws_session(
    scope: AsgiScope, var handle: WebSocketHandle[WsPhase.closed]
) -> MerWebSocketSession[WsPhase.closed]:
    return MerWebSocketSession[WsPhase.closed](handle^, scope)


def _retire_closed_ws_session(
    cap: NoneType, var closed: MerWebSocketSession[WsPhase.closed]
) -> NoneType:
    _ = cap
    _ = closed^
    return NoneType()


# ---------------------------------------------------------------------------
# 1. Conditional Linear `MerWebSocketSession[phase: WsPhase]`
# ---------------------------------------------------------------------------


struct MerWebSocketSession[phase: Int = WsPhase.connecting](
    Movable,
    UnsafeAuditedCapture,
    Deinitable where phase == WsPhase.closed else (
        "MerWebSocketSession must be closed with close(), close_runtime(), "
        "deny(), or abort() before leaving scope"
    ),
):
    """Conditional linear WebSocket session typestate over `asgi.WebSocketHandle[phase]`."""

    var _handle: WebSocketHandle[Self.phase]
    var _scope: AsgiScope

    @staticmethod
    @inline(.always)
    def audit_capture():
        AsgiScope.audit_capture()

    def __init__(
        out self, var handle: WebSocketHandle[Self.phase], scope: AsgiScope
    ):
        self._handle = handle^
        self._scope = scope

    @staticmethod
    def begin(conn: AsgiConnection) -> MerWebSocketSession[WsPhase.connecting]:
        """Begin a linear WebSocket session in `WsPhase.connecting` from a live `AsgiConnection`."""
        return MerWebSocketSession[WsPhase.connecting](
            WebSocketHandle[WsPhase.connecting].begin(conn), conn.scope()
        )

    def abort(deinit self):
        """Explicitly discard an unclosed WebSocket session on an unrecoverable refusal path."""
        self._handle^.abort()

    # -----------------------------------------------------------------------
    # Metadata Inspection (Valid in Every Phase)
    # -----------------------------------------------------------------------

    def scope(self) -> AsgiScope:
        return self._scope

    def path(self) -> String:
        return self._scope.path_string()

    def query_string(self) -> String:
        return self._scope.query_string()

    def subprotocol_header(self) -> Optional[String]:
        var count = self._scope.header_count()
        for i in range(count):
            if case .some(hdr) = self._scope.header_at(i):
                if hdr.name_equals("sec-websocket-protocol"):
                    return hdr.value_string()
        return None

    # -----------------------------------------------------------------------
    # Phase `WsPhase.connecting` Operations (`accept`, `accept_subprotocol`, `deny`)
    # -----------------------------------------------------------------------

    def accept[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerWebSocketSession[WsPhase.open], mut R
        ) thin -> Effect[B, MerError[E], R],
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        var capture: C,
    ) -> Effect[B, MerError[E], R] where Self.phase == WsPhase.connecting:
        """Accept the WebSocket handshake without a subprotocol (`connecting` -> `open`)."""
        var scope = self._scope
        return self._handle^.accept[
            _MerWsContCap[C],
            B,
            MerError[E],
            R,
            _run_ws_open_cont[C, B, E, R, cont],
        ](
            construction,
            _mer_ws_native_error[E],
            _MerWsContCap[C](capture^, scope),
        )

    def accept_subprotocol[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerWebSocketSession[WsPhase.open], mut R
        ) thin -> Effect[B, MerError[E], R],
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        subprotocol: StaticString,
        var capture: C,
    ) -> Effect[B, MerError[E], R] where Self.phase == WsPhase.connecting:
        """Accept the WebSocket handshake negotiating `subprotocol` (`connecting` -> `open`)."""
        var scope = self._scope
        return self._handle^.accept[
            _MerWsContCap[C],
            B,
            MerError[E],
            R,
            _run_ws_open_cont[C, B, E, R, cont],
        ](
            construction,
            _mer_ws_native_error[E],
            _MerWsContCap[C](capture^, scope),
            subprotocol=subprotocol,
        )

    def accept_with_headers[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerWebSocketSession[WsPhase.open], mut R
        ) thin -> Effect[B, MerError[E], R],
        MaxHeaders: Int,
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        var capture: C,
        headers: HeaderBuf[MaxHeaders],
        subprotocol: StaticString = StaticString(""),
    ) -> Effect[B, MerError[E], R] where Self.phase == WsPhase.connecting:
        """Accept the WebSocket handshake with custom headers & optional subprotocol."""
        var scope = self._scope
        return self._handle^.accept[
            _MerWsContCap[C],
            B,
            MerError[E],
            R,
            _run_ws_open_cont[C, B, E, R, cont],
            MaxHeaders,
        ](
            construction,
            _mer_ws_native_error[E],
            _MerWsContCap[C](capture^, scope),
            subprotocol=subprotocol,
            headers=headers,
        )

    def deny[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        code: UInt16 = UInt16(1000),
        reason: StaticString = StaticString(""),
    ) -> Effect[MerWebSocketSession[WsPhase.closed], MerError[E], R] where (
        Self.phase == WsPhase.connecting
    ):
        """Deny the WebSocket upgrade prior to accept (`connecting` -> `closed`)."""
        var scope = self._scope
        var closed_eff = self._handle^.deny[MerError[E], R](
            construction, _mer_ws_native_error[E], code=code, reason=reason
        )
        return closed_eff^.map_with_storage[
            AsgiScope,
            MerWebSocketSession[WsPhase.closed],
            _wrap_closed_ws_session,
        ](construction, scope)

    # -----------------------------------------------------------------------
    # Phase `WsPhase.open` Operations (`receive`, `send_text`, `send_bytes`, `send_json`, `close`)
    # -----------------------------------------------------------------------

    def receive[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerWebSocketSession[WsPhase.open], var AsgiEvent, mut R
        ) thin -> Effect[B, MerError[E], R],
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        var capture: C,
    ) -> Effect[B, MerError[E], R] where Self.phase == WsPhase.open:
        """Receive the next WebSocket client event (`open` -> `open` via continuation)."""
        var scope = self._scope
        return self._handle^.receive[
            _MerWsContCap[C],
            B,
            MerError[E],
            R,
            _run_ws_recv_cont[C, B, E, R, cont],
        ](
            construction,
            _mer_ws_native_error[E],
            _MerWsContCap[C](capture^, scope),
        )

    def send_text[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerWebSocketSession[WsPhase.open], mut R
        ) thin -> Effect[B, MerError[E], R],
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        var text: AsgiBytes,
        var capture: C,
    ) -> Effect[B, MerError[E], R] where Self.phase == WsPhase.open:
        """Send a UTF-8 WebSocket text frame (`open` -> `open` via continuation)."""
        var scope = self._scope
        return self._handle^.send_text[
            _MerWsContCap[C],
            B,
            MerError[E],
            R,
            _run_ws_open_cont[C, B, E, R, cont],
        ](
            construction,
            _mer_ws_native_error[E],
            text^,
            _MerWsContCap[C](capture^, scope),
        )

    def send_text_static[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerWebSocketSession[WsPhase.open], mut R
        ) thin -> Effect[B, MerError[E], R],
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        text: StaticString,
        var capture: C,
    ) -> Effect[B, MerError[E], R] where Self.phase == WsPhase.open:
        """Send a zero-copy static UTF-8 WebSocket text frame."""
        return self^.send_text[C, B, E, R, cont](
            construction, AsgiBytes.from_static(text), capture^
        )

    def send_json[
        T: MerJsonWritable,
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerWebSocketSession[WsPhase.open], mut R
        ) thin -> Effect[B, MerError[E], R],
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        req: MerRequest,
        value: T,
        var capture: C,
    ) -> Effect[B, MerError[E], R] where Self.phase == WsPhase.open:
        """Serialize `value` strictly via `effect.schema` (`MerJsonWritable`) into `req.payload_allocator()`
        and transmit as a WebSocket UTF-8 text frame (zero hand-built JSON strings).
        """
        var encoded: AsgiBytes
        try:
            encoded = encode_writable_json_bytes[T, E](
                value,
                req.construction_memory(),
                req.payload_allocator(),
                req.max_render_bytes,
            )
        except err:
            self^.abort()
            _ = capture^
            return Effect[B, MerError[E], R].from_result_once_with_storage(
                construction, Outcome[B, MerError[E]].failure(err^)
            )
        return self^.send_text[C, B, E, R, cont](
            construction, encoded^, capture^
        )

    def send_bytes[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerWebSocketSession[WsPhase.open], mut R
        ) thin -> Effect[B, MerError[E], R],
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        var data: AsgiBytes,
        var capture: C,
    ) -> Effect[B, MerError[E], R] where Self.phase == WsPhase.open:
        """Send a binary WebSocket frame (`open` -> `open` via continuation)."""
        var scope = self._scope
        return self._handle^.send_bytes[
            _MerWsContCap[C],
            B,
            MerError[E],
            R,
            _run_ws_open_cont[C, B, E, R, cont],
        ](
            construction,
            _mer_ws_native_error[E],
            data^,
            _MerWsContCap[C](capture^, scope),
        )

    def close[
        code: Int,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        reason: StaticString = StaticString(""),
    ) -> Effect[MerWebSocketSession[WsPhase.closed], MerError[E], R] where (
        Self.phase == WsPhase.open
    ):
        """Close the WebSocket with compile-time-verified RFC 6455 close code (`open` -> `closed`)."""
        var scope = self._scope
        var closed_eff = self._handle^.close[code, MerError[E], R](
            construction, _mer_ws_native_error[E], reason=reason
        )
        return closed_eff^.map_with_storage[
            AsgiScope,
            MerWebSocketSession[WsPhase.closed],
            _wrap_closed_ws_session,
        ](construction, scope)

    def close_runtime[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        code: UInt16 = UInt16(1000),
        reason: StaticString = StaticString(""),
    ) -> Effect[MerWebSocketSession[WsPhase.closed], MerError[E], R] where (
        Self.phase == WsPhase.open
    ):
        """Close the WebSocket with runtime-validated RFC 6455 close code (`open` -> `closed`)."""
        var scope = self._scope
        var closed_eff = self._handle^.close_runtime[MerError[E], R](
            construction, _mer_ws_native_error[E], code=code, reason=reason
        )
        return closed_eff^.map_with_storage[
            AsgiScope,
            MerWebSocketSession[WsPhase.closed],
            _wrap_closed_ws_session,
        ](construction, scope)


# ---------------------------------------------------------------------------
# 2. WebSocket Handler Signatures & Linear Completion Retirement
# ---------------------------------------------------------------------------

comptime MerWsHandler[
    E: Movable & Deinitable, R: HasAsgiRequest & Deinitable
] = def(
    mut MerRequest, var MerWebSocketSession[WsPhase.connecting]
) thin -> Effect[MerWebSocketSession[WsPhase.closed], MerError[E], R]

comptime MerEnvWsHandler[
    E: Movable & Deinitable, R: HasAsgiRequest & Deinitable
] = def(
    mut R, var MerWebSocketSession[WsPhase.connecting]
) thin -> Effect[MerWebSocketSession[WsPhase.closed], MerError[E], R]


def begin_websocket_session(
    req: MerRequest,
) raises MerError[NoneType] -> MerWebSocketSession[WsPhase.connecting]:
    """Construct a linear `MerWebSocketSession[WsPhase.connecting]` from a live WebSocket `MerRequest`."""
    guard req.is_websocket() else:
        raise MerError[NoneType].config(
            String("begin_websocket_session called on non-WebSocket request")
        )
    guard case .some(conn) = req.connection() else:
        raise MerError[NoneType].config(
            String("begin_websocket_session called on dummy/disconnected request")
        )
    return MerWebSocketSession[WsPhase.connecting].begin(conn)


def is_websocket_upgrade(req: MerRequest) -> Bool:
    """Return True iff `req` is an ASGI WebSocket upgrade request."""
    return req.is_websocket()


def retire_ws_session[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    var eff: Effect[MerWebSocketSession[WsPhase.closed], MerError[E], R],
    construction: EffectConstruction[MerError[E], R],
) -> Effect[NoneType, MerError[E], R]:
    """Retire a terminal `Effect[MerWebSocketSession[WsPhase.closed], ...]` into `Effect[NoneType, ...]`."""
    return eff^.map_with_storage[
        NoneType, NoneType, _retire_closed_ws_session
    ](construction, NoneType())


def mer_deny_websocket[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
](
    var session: MerWebSocketSession[WsPhase.connecting],
    construction: EffectConstruction[MerError[E], R],
    code: UInt16 = UInt16(1000),
    reason: StaticString = StaticString(""),
) -> Effect[NoneType, MerError[E], R]:
    """Linearly deny a connecting WebSocket session and retire the closed handle."""
    var closed_eff = session^.deny[E, R](construction, code=code, reason=reason)
    return retire_ws_session[E, R](closed_eff^, construction)
