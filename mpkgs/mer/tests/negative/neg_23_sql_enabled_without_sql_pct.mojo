# expected-error: ServerLimits: sql_pct must be > 0 because mer_sql is enabled
"""Negative proof #23: `mer_sql()` enabled on `Configurator` with `sql_pct` omitted (`0`) MUST fail to compile."""

from mer import Configurator, GET, MB, ServerLimits, SqlLimits, mer_sql


comptime _CFG = (
    Configurator()
    .include["sql"](mer_sql())
    .add_route["home", "/", GET]()
    .commit()
)


def main() raises:
    # `mer_sql()` is enabled, but `sql_pct` is omitted (0) -> MUST fail feature-region comptime assert!
    var limits = ServerLimits[
        type_of(_CFG),
        memory=104 * MB,
        server_pct=80,
        app_pct=20,
    ](
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
        sql=SqlLimits(
            db_path=String(":memory:"),
            max_connections=2,
            max_sessions=4,
            max_rows_per_query=16,
            max_row_bytes=256,
            max_prepared_statements=4,
        ),
    )
    _ = limits^
