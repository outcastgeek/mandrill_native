# expected-error: ServerLimits: ws= must not be passed because Cfg registers no WebSocket views
"""Negative proof #28: Passing `ws=WsLimits(...)` when no WebSocket views are registered MUST fail to compile."""

from mer import Configurator, GET, MB, ServerLimits, WsLimits


comptime _CFG = Configurator().add_route["home", "/", GET]().commit()


def main() raises:
    # No WebSocket views registered, but `ws=WsLimits(...)` passed -> MUST fail `WsArg == NoneType` comptime assert!
    var limits = ServerLimits[
        type_of(_CFG),
        memory=104 * MB,
        server_pct=80,
        app_pct=20,
    ](
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
        ws=WsLimits(max_connections=4, max_message_bytes=4096),
    )
    _ = limits^
