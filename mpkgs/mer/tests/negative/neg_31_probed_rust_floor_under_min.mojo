# expected-error: ServerLimits: server_pct slice is below minimum ASGI Rust baseline demand floor
"""Negative proof #31: Static `memory=4 * MB` with `server_pct=1` failing live `mandrill_comptime` Rust ASGI baseline demand floor at `mojo build` `comptime`."""

from mer import Configurator, GET, MB, ServerLimits


comptime _CFG = Configurator().add_route["home", "/", GET]().commit()


def main() raises:
    # 99% of 4 MiB (~3.96 MiB) comfortably satisfies Mojo core slot floors, while 1% (~40 KiB)
    # is strictly below the live `comptime_query_asgi_demand` baseline floor evaluated via
    # `--interpreter-libs` (`mandrill_comptime_query_demand_v1`)!
    var limits = ServerLimits[
        type_of(_CFG),
        memory=4 * MB,
        server_pct=1,
        app_pct=99,
    ](
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )
    _ = limits^
