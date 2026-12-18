"""RFC 6455 WebSocket `/ws/orders` view over conditional-linear `MerWebSocketSession[WsPhase]`."""

from std.collections.string import StringSpan
from effect import Effect, EffectConstruction
from asgi import AsgiBytes, AsgiEvent, HeaderBuf, WsPhase
from effect_server_web import SessionPermit
from mer import MerError, MerWebSocketSession
from ..env import CafeEnv
from ..schemas import encode_ws_order_status_bytes
from .errors import CafeError, mer_http_err, on_mer_cafe_mem


def _ws_after_accept(
    var permit: SessionPermit,
    var ws: MerWebSocketSession[WsPhase.open],
    mut env: CafeEnv,
) -> Effect[MerWebSocketSession[WsPhase.closed], MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        permit^.release()
        ws^.abort()
        return Effect[
            MerWebSocketSession[WsPhase.closed], MerError[CafeError], CafeEnv
        ].refused(err^, on_mer_cafe_mem)
    return ws^.receive[
        SessionPermit,
        MerWebSocketSession[WsPhase.closed],
        CafeError,
        CafeEnv,
        _ws_on_event,
    ](c, permit^)


def _ws_on_event(
    var permit: SessionPermit,
    var ws: MerWebSocketSession[WsPhase.open],
    var ev: AsgiEvent,
    mut env: CafeEnv,
) -> Effect[MerWebSocketSession[WsPhase.closed], MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        permit^.release()
        ws^.abort()
        return Effect[
            MerWebSocketSession[WsPhase.closed], MerError[CafeError], CafeEnv
        ].refused(err^, on_mer_cafe_mem)
    if ev.is_ws_connect():
        return ws^.receive[
            SessionPermit,
            MerWebSocketSession[WsPhase.closed],
            CafeError,
            CafeEnv,
            _ws_on_event,
        ](c, permit^)
    if ev.is_ws_disconnect():
        permit^.release()
        return ws^.close[1000, CafeError, CafeEnv](c)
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
        ws^.abort()
        return Effect[
            MerWebSocketSession[WsPhase.closed], MerError[CafeError], CafeEnv
        ].fail_once[on_mer_cafe_mem](
            mer_http_err(UInt16(500), "ws_encode_failed"), c.memory()
        )
    return ws^.send_text[
        SessionPermit,
        MerWebSocketSession[WsPhase.closed],
        CafeError,
        CafeEnv,
        _ws_after_accept,
    ](c, out_bytes^, permit^)


def cafe_ws_view(
    mut env: CafeEnv,
    var session: MerWebSocketSession[WsPhase.connecting],
) -> Effect[MerWebSocketSession[WsPhase.closed], MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` env-first linear WebSocket view for `/ws/orders` (`permission="orders.read"`)."""
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except mem_err:
        session^.abort()
        return Effect[
            MerWebSocketSession[WsPhase.closed], MerError[CafeError], CafeEnv
        ].refused(mem_err^, on_mer_cafe_mem)
    if not env.app_state().maintenance.traffic_ready():
        return session^.deny[CafeError, CafeEnv](
            c, code=UInt16(1013), reason="maintenance mode"
        )
    var permit: SessionPermit
    try:
        permit = env.app_state().ws_admission.try_acquire()
    except web_err:
        _ = web_err^
        return session^.deny[CafeError, CafeEnv](
            c, code=UInt16(1013), reason="websocket session limit"
        )
    var ws_hdrs = HeaderBuf[2]()
    _ = ws_hdrs.push_static["x-cafe-ws", "orders"]()
    return session^.accept_with_headers[
        SessionPermit,
        MerWebSocketSession[WsPhase.closed],
        CafeError,
        CafeEnv,
        _ws_after_accept,
        2,
    ](c, permit^, ws_hdrs)
