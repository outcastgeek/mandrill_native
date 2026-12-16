"""Public linear `SqlTransaction` entrypoints (`collect_pickup_order`, `create_pickup_order`)."""

from effect import Effect, EffectConstruction, HasMemory
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import OneShotStatement, SqlClient, SqlError, SqlSession, SqlTransaction
from .queries import build_insert_pickup_order_stmt, fail_sql_effect
from .tx_steps import execute_insert_rowid_and_commit, run_in_tx


@fieldwise_init
struct _SimpleOrderCap(Movable, UnsafeAuditedCapture):
    var username: String
    var item_slug: String
    var status: String
    var note: String

    @staticmethod
    def audit_capture():
        pass


def _take_row_id(var ignored: NoneType, row_id: Int64) -> Int64:
    _ = ignored
    return row_id


def _insert_simple_order_body[R: HasMemory & Deinitable](
    var cap: _SimpleOrderCap, var session: SqlSession, var tx: SqlTransaction, c: EffectConstruction[SqlError, R]
) -> Effect[Int64, SqlError, R]:
    var stmt: OneShotStatement
    try:
        stmt = build_insert_pickup_order_stmt(cap.username, cap.item_slug, cap.status, cap.note)
    except err:
        return fail_sql_effect[Int64, R](c, err)
    return execute_insert_rowid_and_commit[NoneType, Int64, R, _take_row_id](
        c, session^, tx^, stmt^, NoneType()
    )


def _insert_simple_order[R: HasMemory & Deinitable](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R], username: String, item_slug: String, status: StaticString, note: String
) -> Effect[Int64, SqlError, R]:
    return run_in_tx[_SimpleOrderCap, Int64, R, _insert_simple_order_body[R]](
        sql_client, sql_c, _SimpleOrderCap(username.copy(), item_slug.copy(), String(status), note.copy())
    )


def collect_pickup_order[R: HasMemory & Deinitable](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R], username: String, item_slug: String, note: String
) -> Effect[Int64, SqlError, R]:
    """Record a collected pickup order atomically inside a linear `SqlTransaction` (`BEGIN IMMEDIATE` -> `commit()`)."""
    return _insert_simple_order(sql_client, sql_c, username, item_slug, "collected", note)


def create_pickup_order[R: HasMemory & Deinitable](
    sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R], username: String, item_slug: String, note: String
) -> Effect[Int64, SqlError, R]:
    """Create a pending pickup order atomically inside a linear `SqlTransaction`."""
    return _insert_simple_order(sql_client, sql_c, username, item_slug, "ready", note)
