"""Negative proof #27: Registering `add_websocket_view[...]` while omitting `ws=WsLimits(...)` MUST fail to compile."""

from mer import Configurator, GET, MB, ServerLimits


struct _DummyWsView:
    pass


comptime _CFG = (
    Configurator()
    .add_route["ws_chat", "/ws", GET]()
    .add_websocket_view[_DummyWsView, route="ws_chat"]()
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
