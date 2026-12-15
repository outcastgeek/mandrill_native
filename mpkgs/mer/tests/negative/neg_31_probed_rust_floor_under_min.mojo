"""Negative proof #31: Static `memory=2 * MB` with `server_pct=10` failing `.a`-probed `_NativeFloors.MIN_SERVER_BASE_BYTES` baked into `mer.mojoc` at `comptime`."""

from mer import Configurator, GET, MB, ServerLimits


comptime _CFG = Configurator().add_route["home", "/", GET]().commit()


def main() raises:
    # 90% of 2 MiB satisfies Mojo core slot floors, while 10% (~200 KiB) is strictly below the `.a`-probed baseline floor baked inside `mer.mojoc`!
    var limits = ServerLimits[
        type_of(_CFG),
        memory=2 * MB,
        server_pct=10,
        app_pct=90,
    ](
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )
    _ = limits^
