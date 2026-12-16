"""Linear typestate WebSocket view abstraction (`MerWebSocketSession`, `MerWsHandler`,
`mer_deny_websocket`) wrapping `asgi.WsSessionHandle` for `@mpkgs/mer`.

Enforces ASGI 3.0 / RFC 6455 WebSocket lifecycle discipline at compile time:
- `accept`, `accept_subprotocol`, `deny`, and `receive_connect` are ONLY valid in
  `WS_CONNECTING` and consume `self` linearly (`deinit self`).
- `receive`, `send_text`, `send_text_static`, `send_text_string`, `send_bytes`, and
  `close[code]` (enforcing RFC 6455 `1000..=4999` at compile time) are ONLY valid in
  `WS_OPEN`.
- `mer_deny_websocket` and `mer_echo_websocket` delegate directly to `asgi.asgi_deny_ws`
  and `asgi.asgi_echo_ws` inside consumer-owned `R` memory budgets.
"""

from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    MemoryError,
    Outcome,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    AsgiEvent,
    AsgiScope,
    HasAsgiRequest,
    HeaderBuf,
    WS_CLOSED,
    WS_CONNECTING,
    WS_OPEN,
    WsSessionHandle,
    asgi_deny_ws,
    asgi_echo_ws,
    asgi_receive,
)
from ..http import MerError, MerRequest


# ---------------------------------------------------------------------------
# Internal Thin Error & Handle Adapters
# ---------------------------------------------------------------------------


def _ws_on_memory[E: Movable & Deinitable](err: MemoryError) -> MerError[E]:
    return MerError[E].from_memory(err)


def _ws_on_asgi[E: Movable & Deinitable](err: AsgiError) -> MerError[E]:
    return MerError[E].from_asgi(err)


def _wrap_ws_session[
    phase: Int
](scope: AsgiScope, var handle: WsSessionHandle[phase]) -> MerWebSocketSession[
    phase
]:
    return MerWebSocketSession[phase](handle^, scope)


def _retire_closed_ws(
    cap: NoneType, var closed: MerWebSocketSession[WS_CLOSED]
) -> NoneType:
    _ = closed^
    return None


# ---------------------------------------------------------------------------
# 1. Linear Typestate WebSocket Session (`MerWebSocketSession[phase]`)
# ---------------------------------------------------------------------------


struct MerWebSocketSession[phase: Int = WS_CONNECTING](
    Movable, UnsafeAuditedCapture
):
    """Linear compile-time typestate WebSocket session wrapping `asgi.WsSessionHandle[phase]`.
    """

    var _handle: WsSessionHandle[Self.phase]
    var _scope: AsgiScope

    @staticmethod
    @inline(.always)
    def audit_capture():
        WsSessionHandle[Self.phase].audit_capture()
        AsgiScope.audit_capture()

    def __init__(
        out self, var handle: WsSessionHandle[Self.phase], scope: AsgiScope
    ):
        self._handle = handle^
        self._scope = scope

    @staticmethod
    def begin(conn: AsgiConnection) -> MerWebSocketSession[WS_CONNECTING]:
        """Begin a linear WebSocket session from a bound `AsgiConnection`."""
        return MerWebSocketSession[WS_CONNECTING](
            WsSessionHandle[WS_CONNECTING].begin(conn), conn.scope()
        )

    @staticmethod
    def from_handle(
        var handle: WsSessionHandle[Self.phase], scope: AsgiScope
    ) -> Self:
        """Wrap an existing linear `WsSessionHandle[phase]` alongside its `AsgiScope`.
        """
        return Self(handle^, scope)

    @staticmethod
    def from_request[
        R: HasMemory & Deinitable
    ](req: MerRequest[R]) -> Optional[MerWebSocketSession[WS_CONNECTING]]:
        """Construct a connecting session from a live WebSocket `MerRequest[R]` (`None` otherwise).
        """
        if case .some(conn) = req.connection():
            if conn.scope().is_websocket():
                return MerWebSocketSession[WS_CONNECTING].begin(conn)
        return None

    # -----------------------------------------------------------------------
    # Zero-Copy Scope Inspection (Valid in Every Phase)
    # -----------------------------------------------------------------------

    def scope(self) -> AsgiScope:
        return self._scope

    def subprotocol_count(self) -> Int:
        """Count RFC 6455 `Sec-WebSocket-Protocol` tokens advertised by the peer.
        """
        return self._scope.subprotocol_count()

    def subprotocol_at(self, idx: Int) -> Optional[String]:
        """Return the `idx`-th requested WebSocket subprotocol token, if present.
        """
        return self._scope.subprotocol_at(idx)

    def has_subprotocol(self, expected: StaticString) -> Bool:
        """Return True iff the peer advertised `expected` in `Sec-WebSocket-Protocol`.
        """
        return self._scope.has_subprotocol(expected)

    def into_handle(deinit self) -> WsSessionHandle[Self.phase]:
        """Unwrap the underlying linear `WsSessionHandle[phase]`."""
        return self._handle^

    # -----------------------------------------------------------------------
    # Phase `WS_CONNECTING` Operations (`accept`, `accept_subprotocol`, `deny`)
    # -----------------------------------------------------------------------

    def receive_connect[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](self, construction: EffectConstruction[MerError[E], R]) -> Effect[
        AsgiEvent, MerError[E], R
    ] where (Self.phase == WS_CONNECTING):
        """Pull the initial ASGI `websocket.connect` event before accepting or denying.
        """
        return asgi_receive[MerError[E], R](construction, _ws_on_asgi[E])

    def accept[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int = 1,
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        headers: HeaderBuf[MaxHeaders] = HeaderBuf[MaxHeaders](),
    ) -> Effect[MerWebSocketSession[WS_OPEN], MerError[E], R] where (
        Self.phase == WS_CONNECTING
    ):
        """Accept the WebSocket handshake without a subprotocol (`WS_CONNECTING` -> `WS_OPEN`).
        """
        var scope = self._scope
        return self._handle^.accept[MerError[E], R, MaxHeaders](
            construction, _ws_on_asgi[E], StaticString(""), headers
        ).map_with_storage[
            AsgiScope,
            MerWebSocketSession[WS_OPEN],
            _wrap_ws_session[WS_OPEN],
        ](
            construction, scope
        )

    def accept_subprotocol[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int = 1,
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        subprotocol: StaticString,
        headers: HeaderBuf[MaxHeaders] = HeaderBuf[MaxHeaders](),
    ) -> Effect[MerWebSocketSession[WS_OPEN], MerError[E], R] where (
        Self.phase == WS_CONNECTING
    ):
        """Accept the WebSocket handshake negotiating `subprotocol` (`WS_CONNECTING` -> `WS_OPEN`).
        """
        var scope = self._scope
        return self._handle^.accept[MerError[E], R, MaxHeaders](
            construction, _ws_on_asgi[E], subprotocol, headers
        ).map_with_storage[
            AsgiScope,
            MerWebSocketSession[WS_OPEN],
            _wrap_ws_session[WS_OPEN],
        ](
            construction, scope
        )

    def deny[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        code: UInt16 = UInt16(1008),
        reason: StaticString = "",
    ) -> Effect[MerWebSocketSession[WS_CLOSED], MerError[E], R] where (
        Self.phase == WS_CONNECTING
    ):
        """Deny the WebSocket upgrade prior to accept (`WS_CONNECTING` -> `WS_CLOSED`).
        """
        var scope = self._scope
        return self._handle^.deny[MerError[E], R](
            construction, _ws_on_asgi[E], code, reason
        ).map_with_storage[
            AsgiScope,
            MerWebSocketSession[WS_CLOSED],
            _wrap_ws_session[WS_CLOSED],
        ](
            construction, scope
        )

    # -----------------------------------------------------------------------
    # Phase `WS_OPEN` Operations (`receive`, `send_text`, `send_bytes`, `close`)
    # -----------------------------------------------------------------------

    def receive[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](self, construction: EffectConstruction[MerError[E], R]) -> Effect[
        AsgiEvent, MerError[E], R
    ] where (Self.phase == WS_OPEN):
        """Receive the next inbound WebSocket frame (`websocket.receive` or `websocket.disconnect`).
        """
        return asgi_receive[MerError[E], R](construction, _ws_on_asgi[E])

    def send_text[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        var body: AsgiBytes,
    ) -> Effect[MerWebSocketSession[WS_OPEN], MerError[E], R] where (
        Self.phase == WS_OPEN
    ):
        """Send a zero-copy UTF-8 text WebSocket frame (`AsgiBytes`) with full backpressure.
        """
        var scope = self._scope
        return self._handle^.send_text[MerError[E], R](
            construction, _ws_on_asgi[E], body^
        ).map_with_storage[
            AsgiScope,
            MerWebSocketSession[WS_OPEN],
            _wrap_ws_session[WS_OPEN],
        ](
            construction, scope
        )

    def send_text_static[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        text: StaticString,
    ) -> Effect[MerWebSocketSession[WS_OPEN], MerError[E], R] where (
        Self.phase == WS_OPEN
    ):
        """Send a zero-copy static UTF-8 text WebSocket frame (`ASGI_BYTES_STATIC`).
        """
        return self^.send_text[E, R](construction, AsgiBytes.from_static(text))

    def send_text_string[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        text: String,
        payload_alloc: RegionAllocator,
    ) -> Effect[MerWebSocketSession[WS_OPEN], MerError[E], R] where (
        Self.phase == WS_OPEN
    ):
        """Copy UTF-8 `text` into consumer `payload_alloc` and send as a text WebSocket frame.
        """
        var body: AsgiBytes
        if text.byte_length() == 0:
            body = AsgiBytes.empty()
        else:
            try:
                body = AsgiBytes.copy_from_bytes(payload_alloc, text.as_bytes())
            except mem_err:
                _ = self^
                return Effect[
                    MerWebSocketSession[WS_OPEN], MerError[E], R
                ].from_result_once_with_storage(
                    construction,
                    Outcome[MerWebSocketSession[WS_OPEN], MerError[E]].failure(
                        MerError[E].from_memory(mem_err)
                    ),
                )
        return self^.send_text[E, R](construction, body^)

    def send_bytes[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        var body: AsgiBytes,
    ) -> Effect[MerWebSocketSession[WS_OPEN], MerError[E], R] where (
        Self.phase == WS_OPEN
    ):
        """Send a zero-copy binary WebSocket frame (`AsgiBytes`) with full backpressure.
        """
        var scope = self._scope
        return self._handle^.send_bytes[MerError[E], R](
            construction, _ws_on_asgi[E], body^
        ).map_with_storage[
            AsgiScope,
            MerWebSocketSession[WS_OPEN],
            _wrap_ws_session[WS_OPEN],
        ](
            construction, scope
        )

    def close[
        code: Int,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        reason: StaticString = "",
    ) -> Effect[MerWebSocketSession[WS_CLOSED], MerError[E], R] where (
        Self.phase == WS_OPEN
    ):
        """Close the WebSocket with compile-time-validated RFC 6455 `code` (`1000..=4999`).
        """
        comptime assert (
            code >= 1000 and code <= 4999
        ), "WebSocket close code must be in RFC 6455 range 1000..=4999"
        var scope = self._scope
        return self._handle^.close[code, MerError[E], R](
            construction, _ws_on_asgi[E], reason
        ).map_with_storage[
            AsgiScope,
            MerWebSocketSession[WS_CLOSED],
            _wrap_ws_session[WS_CLOSED],
        ](
            construction, scope
        )

    def close_normal[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        reason: StaticString = "",
    ) -> Effect[MerWebSocketSession[WS_CLOSED], MerError[E], R] where (
        Self.phase == WS_OPEN
    ):
        """Close the WebSocket cleanly with RFC 6455 normal closure code `1000`.
        """
        return self^.close[1000, E, R](construction, reason)


# ---------------------------------------------------------------------------
# 2. Canonical Thin WebSocket Handler Signatures & Delegated Helpers
# ---------------------------------------------------------------------------

comptime MerWsHandler[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
] = def(
    mut MerRequest[R], var MerWebSocketSession[WS_CONNECTING]
) thin -> Effect[
    NoneType, MerError[E], R
]

comptime MerLinearWsHandler[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
] = def(
    mut MerRequest[R], var MerWebSocketSession[WS_CONNECTING]
) thin -> Effect[
    MerWebSocketSession[WS_CLOSED], MerError[E], R
]


def mer_deny_websocket[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
](
    construction: EffectConstruction[MerError[E], R],
    code: UInt16 = UInt16(1008),
    reason: StaticString = "",
) -> Effect[NoneType, MerError[E], R]:
    """Deny an incoming WebSocket upgrade delegating directly to `asgi.asgi_deny_ws`.
    """
    return asgi_deny_ws[MerError[E], R, _ws_on_memory[E]](
        construction, _ws_on_asgi[E], code, reason
    )


def mer_echo_websocket[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int = 1,
](
    construction: EffectConstruction[MerError[E], R],
    subprotocol: StaticString = "",
    headers: HeaderBuf[MaxHeaders] = HeaderBuf[MaxHeaders](),
) -> Effect[NoneType, MerError[E], R]:
    """Zero-copy WebSocket echo loop delegating directly to fused `asgi.asgi_echo_ws`.
    """
    return asgi_echo_ws[MerError[E], R, _ws_on_memory[E], MaxHeaders](
        construction, _ws_on_asgi[E], subprotocol, headers
    )


def mer_retire_websocket_closed[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
](
    var eff: Effect[MerWebSocketSession[WS_CLOSED], MerError[E], R],
    construction: EffectConstruction[MerError[E], R],
) -> Effect[NoneType, MerError[E], R]:
    """Retire a terminal `Effect[MerWebSocketSession[WS_CLOSED], ...]` into `Effect[NoneType, ...]`.
    """
    return eff^.map_with_storage[NoneType, NoneType, _retire_closed_ws](
        construction, NoneType()
    )
