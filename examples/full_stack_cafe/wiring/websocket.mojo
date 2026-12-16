"""RFC 6455 WebSocket `/ws/orders` view over `MerWebSocketSession` with bounded `SessionAdmission`."""

from std.collections.string import StringSpan
from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiBytes, AsgiEvent, HeaderBuf, WS_CONNECTING, WS_OPEN
from effect_server_web import SessionPermit
from mer import MerError, MerRequest, MerWebSocketSession, mer_deny_websocket
from ..env import CafeEnv
from ..schemas import encode_ws_order_status_bytes
from .errors import CafeError, mer_http_err, on_mer_cafe_mem


struct _WsSessionCap(Movable, UnsafeAuditedCapture):
    """Owns the open `MerWebSocketSession[WS_OPEN]` and linear `SessionPermit` across frames.
    """

    var ws: MerWebSocketSession[WS_OPEN]
    var permit: SessionPermit

    @staticmethod
    def audit_capture():
        MerWebSocketSession[WS_OPEN].audit_capture()
        SessionPermit.audit_capture()

    def __init__(
        out self,
        var ws: MerWebSocketSession[WS_OPEN],
        var permit: SessionPermit,
    ):
        self.ws = ws^
        self.permit = permit^

    def into_parts(
        deinit self,
    ) -> Tuple[MerWebSocketSession[WS_OPEN], SessionPermit]:
        return (self.ws^, self.permit^)


def _ws_after_send(
    var permit: SessionPermit,
    var ws: MerWebSocketSession[WS_OPEN],
    mut env: CafeEnv,
) -> Effect[NoneType, MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        permit^.release()
        _ = ws^
        return Effect[NoneType, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var recv_eff = ws.receive[CafeError, CafeEnv](c)
    return recv_eff^.flat_map_once_with_storage[
        _WsSessionCap, NoneType, _ws_on_event
    ](c, _WsSessionCap(ws^, permit^))


def _ws_on_event(
    var cap: _WsSessionCap,
    var ev: AsgiEvent,
    mut env: CafeEnv,
) -> Effect[NoneType, MerError[CafeError], CafeEnv]:
    var ws, permit = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        permit^.release()
        _ = ws^
        return Effect[NoneType, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    if ev.is_ws_disconnect():
        permit^.release()
        _ = ws^
        return Effect[NoneType, MerError[CafeError], CafeEnv].succeed[
            on_mer_cafe_mem
        ](NoneType(), c.memory())
    var ws_cnt = env.app_state().stats.inc_ws_messages()
    var snap = env.app_state().stats.snapshot()
    try:
        env.prom_host().inc_counter(
            StringSpan("cafe_ws_messages_total"),
            StringSpan("Total WebSocket order messages processed"),
            UInt64(1),
        )
    except prom_err:
        _ = prom_err^
    var out_bytes: AsgiBytes
    try:
        var echo_span = StringSpan(from_utf8=ev.payload.as_span())
        out_bytes = encode_ws_order_status_bytes(
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
            echo_span,
            ws_cnt,
            snap.pickup_orders_collected,
            snap.requests_served,
        )
    except err:
        _ = err
        permit^.release()
        _ = ws^
        return Effect[NoneType, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(500), "ws_encode_failed"), c.memory())
    return ws^.send_text[CafeError, CafeEnv](
        c, out_bytes^
    ).flat_map_once_with_storage[SessionPermit, NoneType, _ws_after_send](
        c, permit^
    )


def _ws_after_connect_event(
    var session: MerWebSocketSession[WS_CONNECTING],
    var ev: AsgiEvent,
    mut env: CafeEnv,
) -> Effect[NoneType, MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        _ = session^
        return Effect[NoneType, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    if not ev.is_ws_connect():
        _ = session^
        return Effect[NoneType, MerError[CafeError], CafeEnv].succeed[
            on_mer_cafe_mem
        ](NoneType(), c.memory())
    var permit: SessionPermit
    try:
        permit = env.app_state().ws_admission.try_acquire()
    except web_err:
        _ = web_err^
        _ = session^
        return mer_deny_websocket[CafeError, CafeEnv](
            c, UInt16(1013), "websocket session limit"
        )
    var ws_hdrs = HeaderBuf[2]()
    _ = ws_hdrs.push_static["x-cafe-ws", "orders"]()
    return session^.accept[CafeError, CafeEnv, 2](
        c, ws_hdrs
    ).flat_map_once_with_storage[SessionPermit, NoneType, _ws_after_send](
        c, permit^
    )


def _ws_on_connect_session(
    var session: MerWebSocketSession[WS_CONNECTING],
    var ignored: NoneType,
    mut env: CafeEnv,
) -> Effect[NoneType, MerError[CafeError], CafeEnv]:
    _ = ignored
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        _ = session^
        return Effect[NoneType, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    if not env.app_state().maintenance.traffic_ready():
        _ = session^
        return mer_deny_websocket[CafeError, CafeEnv](
            c, UInt16(1013), "maintenance mode"
        )
    var recv_eff = session.receive_connect[CafeError, CafeEnv](c)
    return recv_eff^.flat_map_once_with_storage[
        MerWebSocketSession[WS_CONNECTING], NoneType, _ws_after_connect_event
    ](c, session^)


def cafe_ws_view(
    mut req: MerRequest[CafeEnv],
    var session: MerWebSocketSession[WS_CONNECTING],
) -> Effect[NoneType, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` WebSocket view for `/ws/orders`."""
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = req.effect_construction[CafeError]()
    except mem_err:
        _ = session^
        return Effect[NoneType, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    return req.succeed[NoneType, CafeError](
        NoneType()
    ).flat_map_once_with_storage[
        MerWebSocketSession[WS_CONNECTING], NoneType, _ws_on_connect_session
    ](
        c, session^
    )
