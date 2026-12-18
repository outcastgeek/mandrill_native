# expected-error: make_server: InitAppState=... is required when Cfg configures with_app_state[T]()
"""Negative proof #35: Calling `make_server(...)` on a `Configurator` with `.with_app_state[MyState]()` while omitting `InitAppState=...` MUST fail `noop_init_app_state` at compile time."""

from effect.core.capture import UnsafeAuditedCapture
from mer import Configurator, GET, MB, make_server


@fieldwise_init
struct MyState(Movable, UnsafeAuditedCapture):
    var counter: Int

    @staticmethod
    def audit_capture():
        pass


comptime _CFG = (
    Configurator()
    .with_app_state[MyState]()
    .add_route["home", "/", GET]()
    .commit()
)


def main() raises:
    var app = _CFG.make_asgi_app()
    var limits = _CFG.limits[
        memory=104 * MB,
        server_pct=80,
        app_pct=20,
    ](
        max_concurrency=4,
        max_response_headers=16,
        drain_timeout_ms=1000,
    )
    # Missing `InitAppState=...` while `AppState == MyState != NoneType` MUST fail `noop_init_app_state`!
    var srv = make_server(String("127.0.0.1"), 0, app^, limits^)
    _ = srv^
