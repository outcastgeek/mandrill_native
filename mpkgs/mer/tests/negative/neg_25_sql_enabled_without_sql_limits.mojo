# expected-error: ServerLimits: sql=SqlLimits(...) is required because mer_sql is enabled
"""Negative proof #25: `mer_sql()` enabled with `sql_pct=10` but `sql=SqlLimits(...)` omitted MUST fail to compile."""

from mer import Configurator, GET, MB, ServerLimits, mer_sql


comptime _CFG = (
    Configurator()
    .include["sql"](mer_sql())
    .add_route["home", "/", GET]()
    .commit()
)


def main() raises:
    # `mer_sql()` + `sql_pct=10` set, but `sql=SqlLimits(...)` omitted -> MUST fail `SqlArg == SqlLimits` comptime assert!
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
