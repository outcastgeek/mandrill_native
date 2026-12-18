# expected-error: ServerLimits: sql_pct must be 0 because mer_sql is not enabled
"""Negative proof #24: Passing `sql_pct > 0` when `mer_sql()` is NOT enabled MUST fail to compile."""

from mer import Configurator, GET, MB, ServerLimits


comptime _CFG = Configurator().add_route["home", "/", GET]().commit()


def main() raises:
    # `mer_sql()` is NOT enabled, but `sql_pct=10` was supplied -> MUST fail disabled-region comptime assert!
    var limits = ServerLimits[
        type_of(_CFG),
        memory=104 * MB,
        server_pct=70,
        app_pct=20,
        sql_pct=10,
    ](
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )
    _ = limits^
