# expected-error: ConfigurationError: add_view, add_websocket_view, or set_default_permission declares a permission without a configured SecurityPolicy
"""Negative proof #58: `add_websocket_view[..., permission="orders.read"]()` without `set_security_policy[...]` MUST fail at `.commit()`."""

from effect import Effect, EffectConstruction
from asgi import WsPhase
from mer import (
    Configurator,
    CoreEnv,
    MerError,
    MerRequest,
    MerWebSocketSession,
    mer_on_memory_error,
)


def ws_handler(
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


def main():
    var cfg = (
        Configurator()
        .add_permission["orders.read"]()
        .add_route["ws_orders", "/ws/orders"]()
        .add_websocket_view[
            ws_handler, route="ws_orders", permission="orders.read"
        ]()
        .commit()
    )
    _ = cfg
