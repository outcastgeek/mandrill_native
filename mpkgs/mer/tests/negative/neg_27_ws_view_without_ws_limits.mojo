# expected-error: ServerLimits: ws=WsLimits(...) is required because Cfg registers WebSocket views
"""Negative proof #27: Registering `add_websocket_view[...]` while omitting `ws=WsLimits(...)` MUST fail to compile."""

from effect import Effect, EffectConstruction
from asgi import WsPhase
from mer import (
    Configurator,
    CoreEnv,
    GET,
    MB,
    MerError,
    MerRequest,
    MerWebSocketSession,
    ServerLimits,
    mer_on_memory_error,
)


def _ws_chat(
    mut req: MerRequest,
    var session: MerWebSocketSession[WsPhase.connecting],
) -> Effect[MerWebSocketSession[WsPhase.closed], MerError[NoneType], CoreEnv]:
    var c: EffectConstruction[MerError[NoneType], CoreEnv]
    try:
        c = req.effect_construction[NoneType, CoreEnv]()
    except mem_err:
        session^.abort()
        return Effect[
            MerWebSocketSession[WsPhase.closed], MerError[NoneType], CoreEnv
        ].refused(mem_err^, mer_on_memory_error[NoneType])
    return session^.deny[NoneType, CoreEnv](c)


comptime _CFG = (
    Configurator()
    .add_route["ws_chat", "/ws", GET]()
    .add_websocket_view[_ws_chat, route="ws_chat"]()
    .commit()
)


def main() raises:
    # WebSocket view is registered, but `ws=WsLimits(...)` is omitted -> MUST fail `WsArg == WsLimits` comptime assert!
    var limits = ServerLimits[
        type_of(_CFG),
        memory=104 * MB,
        server_pct=80,
        app_pct=20,
    ](
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )
    _ = limits^
