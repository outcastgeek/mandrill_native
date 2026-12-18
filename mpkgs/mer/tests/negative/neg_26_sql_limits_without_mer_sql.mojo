# expected-error: ServerLimits: sql= must not be passed because mer_sql is not enabled
"""Negative proof #26: Passing `sql=SqlLimits(...)` when `mer_sql()` is NOT enabled MUST fail to compile."""

from mer import Configurator, GET, MB, ServerLimits, SqlLimits


comptime _CFG = Configurator().add_route["home", "/", GET]().commit()


def main() raises:
    # `mer_sql()` is NOT enabled, but `sql=SqlLimits(...)` was passed -> MUST fail `SqlArg == NoneType` comptime assert!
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
