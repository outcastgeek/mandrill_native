"""Shared linear `SqlSession` + `SqlTransaction` Effect combinators for Cafe SQL workflows."""

from effect import Effect, EffectConstruction, HasMemory
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect_sql import OneShotStatement, SqlClient, SqlError, SqlRowSet, SqlSession, SqlTransaction
from .models import on_sql_mem
from .queries import fail_sql_effect


struct TxSessionCap[Cap: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var session: SqlSession
    var cap: Self.Cap

    @staticmethod
    def audit_capture():
        SqlSession.audit_capture()
        require_owned_capture[Self.Cap]()

    def __init__(out self, var session: SqlSession, var cap: Self.Cap):
        self.session = session^
        self.cap = cap^

    def into_parts(deinit self) -> Tuple[SqlSession, Self.Cap]:
        return (self.session^, self.cap^)


struct TxLiveCap[Cap: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var session: SqlSession
    var tx: SqlTransaction
    var cap: Self.Cap

    @staticmethod
    def audit_capture():
        SqlSession.audit_capture()
        SqlTransaction.audit_capture()
        require_owned_capture[Self.Cap]()

    def __init__(out self, var session: SqlSession, var tx: SqlTransaction, var cap: Self.Cap):
        self.session = session^
        self.tx = tx^
        self.cap = cap^

    def into_parts(deinit self) -> Tuple[SqlSession, SqlTransaction, Self.Cap]:
        return (self.session^, self.tx^, self.cap^)


def _return_tx_value[A: Movable & Deinitable, R: HasMemory & Deinitable](
    var val: A, var ignored: NoneType, mut env: R
) -> Effect[A, SqlError, R]:
    _ = ignored
    return Effect[A, SqlError, R].succeed_once[on_sql_mem](val^, env.memory())


def _close_session_then_return[A: Movable & Deinitable, R: HasMemory & Deinitable](
    var cap: TxSessionCap[A], var ignored: NoneType, mut env: R
) -> Effect[A, SqlError, R]:
    _ = ignored
    var session, result = cap^.into_parts()
    var c: EffectConstruction[SqlError, R]
    try:
        c = EffectConstruction[SqlError, R](env.memory().try_clone(), on_sql_mem)
    except err:
        return Effect[A, SqlError, R].refused(err^, on_sql_mem)
    return session^.close(c).flat_map_once_with_storage[A, A, _return_tx_value[A, R]](c, result^)


def commit_and_close[A: Movable & Deinitable, R: HasMemory & Deinitable](
    c: EffectConstruction[SqlError, R], var tx: SqlTransaction, var session: SqlSession, var result: A
) -> Effect[A, SqlError, R]:
    """Linearly commit `tx`, close `session`, and return `result`."""
    return tx^.commit(c).flat_map_once_with_storage[TxSessionCap[A], A, _close_session_then_return[A, R]](
        c, TxSessionCap[A](session^, result^)
    )


def rollback_and_close[A: Movable & Deinitable, R: HasMemory & Deinitable](
    c: EffectConstruction[SqlError, R], var tx: SqlTransaction, var session: SqlSession, var result: A
) -> Effect[A, SqlError, R]:
    """Linearly roll back `tx`, close `session`, and return `result`."""
    return tx^.rollback(c).flat_map_once_with_storage[TxSessionCap[A], A, _close_session_then_return[A, R]](
        c, TxSessionCap[A](session^, result^)
    )


def _invoke_tx_body[
    Cap: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Body: def(var Cap, var SqlSession, var SqlTransaction, EffectConstruction[SqlError, R]) thin -> Effect[A, SqlError, R],
](var cap: TxSessionCap[Cap], var tx: SqlTransaction, mut env: R) -> Effect[A, SqlError, R]:
    var session, inner = cap^.into_parts()
    var c: EffectConstruction[SqlError, R]
    try:
        c = EffectConstruction[SqlError, R](env.memory().try_clone(), on_sql_mem)
    except err:
        return Effect[A, SqlError, R].refused(err^, on_sql_mem)
    return Body(inner^, session^, tx^, c)


def _begin_tx_step[
    Cap: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Body: def(var Cap, var SqlSession, var SqlTransaction, EffectConstruction[SqlError, R]) thin -> Effect[A, SqlError, R],
](var cap: Cap, var session: SqlSession, mut env: R) -> Effect[A, SqlError, R]:
    var c: EffectConstruction[SqlError, R]
    try:
        c = EffectConstruction[SqlError, R](env.memory().try_clone(), on_sql_mem)
    except err:
        return Effect[A, SqlError, R].refused(err^, on_sql_mem)
    var eff = session.begin_transaction(c)
    return eff^.flat_map_once_with_storage[TxSessionCap[Cap], A, _invoke_tx_body[Cap, A, R, Body]](
        c, TxSessionCap[Cap](session^, cap^)
    )


def run_in_tx[
    Cap: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Body: def(var Cap, var SqlSession, var SqlTransaction, EffectConstruction[SqlError, R]) thin -> Effect[A, SqlError, R],
](sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R], var cap: Cap) -> Effect[A, SqlError, R]:
    """Open a `SqlSession`, begin a linear `BEGIN IMMEDIATE` `SqlTransaction`, and invoke `Body`."""
    return sql_client.open_session(sql_c).flat_map_once_with_storage[Cap, A, _begin_tx_step[Cap, A, R, Body]](
        sql_c, cap^
    )


def _after_tx_rows[
    Cap: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    OnRows: def(var Cap, var SqlSession, var SqlTransaction, var SqlRowSet, EffectConstruction[SqlError, R]) thin -> Effect[A, SqlError, R],
](var cap: TxLiveCap[Cap], var rows: SqlRowSet, mut env: R) -> Effect[A, SqlError, R]:
    var session, tx, inner = cap^.into_parts()
    var c: EffectConstruction[SqlError, R]
    try:
        c = EffectConstruction[SqlError, R](env.memory().try_clone(), on_sql_mem)
    except err:
        return Effect[A, SqlError, R].refused(err^, on_sql_mem)
    return OnRows(inner^, session^, tx^, rows^, c)


def _run_tx_query[
    Cap: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    MakeStmt: def(Cap) thin raises SqlError -> OneShotStatement,
    OnRows: def(var Cap, var SqlSession, var SqlTransaction, var SqlRowSet, EffectConstruction[SqlError, R]) thin -> Effect[A, SqlError, R],
](var cap: Cap, var session: SqlSession, var tx: SqlTransaction, c: EffectConstruction[SqlError, R]) -> Effect[A, SqlError, R]:
    var stmt: OneShotStatement
    try:
        stmt = MakeStmt(cap)
    except err:
        return fail_sql_effect[A, R](c, err)
    var eff = tx.query_rows(c, stmt^)
    return eff^.flat_map_once_with_storage[TxLiveCap[Cap], A, _after_tx_rows[Cap, A, R, OnRows]](
        c, TxLiveCap[Cap](session^, tx^, cap^)
    )


def query_in_tx[
    Cap: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    MakeStmt: def(Cap) thin raises SqlError -> OneShotStatement,
    OnRows: def(var Cap, var SqlSession, var SqlTransaction, var SqlRowSet, EffectConstruction[SqlError, R]) thin -> Effect[A, SqlError, R],
](sql_client: SqlClient, sql_c: EffectConstruction[SqlError, R], var cap: Cap) -> Effect[A, SqlError, R]:
    """Begin a linear `SqlTransaction`, run `MakeStmt(cap)` via `query_rows`, and pass rows to `OnRows`."""
    return run_in_tx[Cap, A, R, _run_tx_query[Cap, A, R, MakeStmt, OnRows]](sql_client, sql_c, cap^)


def _commit_after_exec[A: Movable & Deinitable, R: HasMemory & Deinitable](
    var cap: TxLiveCap[A], var affected: UInt64, mut env: R
) -> Effect[A, SqlError, R]:
    _ = affected
    var session, tx, result = cap^.into_parts()
    var c: EffectConstruction[SqlError, R]
    try:
        c = EffectConstruction[SqlError, R](env.memory().try_clone(), on_sql_mem)
    except err:
        return Effect[A, SqlError, R].refused(err^, on_sql_mem)
    return commit_and_close[A, R](c, tx^, session^, result^)


def execute_and_commit[A: Movable & Deinitable, R: HasMemory & Deinitable](
    c: EffectConstruction[SqlError, R], var session: SqlSession, var tx: SqlTransaction, var stmt: OneShotStatement, var result: A
) -> Effect[A, SqlError, R]:
    """Execute `stmt` inside `tx`, linearly commit, close `session`, and return `result`."""
    var eff = tx.execute(c, stmt^)
    return eff^.flat_map_once_with_storage[TxLiveCap[A], A, _commit_after_exec[A, R]](
        c, TxLiveCap[A](session^, tx^, result^)
    )


def _commit_after_rowid[
    Cap: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    BuildResult: def(var Cap, Int64) thin -> A,
](var cap: TxLiveCap[Cap], var row_id: Int64, mut env: R) -> Effect[A, SqlError, R]:
    var session, tx, inner = cap^.into_parts()
    var c: EffectConstruction[SqlError, R]
    try:
        c = EffectConstruction[SqlError, R](env.memory().try_clone(), on_sql_mem)
    except err:
        return Effect[A, SqlError, R].refused(err^, on_sql_mem)
    var result = BuildResult(inner^, row_id)
    return commit_and_close[A, R](c, tx^, session^, result^)


def _query_rowid_step[
    Cap: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    BuildResult: def(var Cap, Int64) thin -> A,
](var cap: TxLiveCap[Cap], var affected: UInt64, mut env: R) -> Effect[A, SqlError, R]:
    _ = affected
    var session, tx, inner = cap^.into_parts()
    var c: EffectConstruction[SqlError, R]
    try:
        c = EffectConstruction[SqlError, R](env.memory().try_clone(), on_sql_mem)
    except err:
        return Effect[A, SqlError, R].refused(err^, on_sql_mem)
    var stmt: OneShotStatement
    try:
        stmt = OneShotStatement.static_sql("SELECT last_insert_rowid()")
    except err:
        return fail_sql_effect[A, R](c, err)
    var eff = tx.scalar_i64(c, stmt^)
    return eff^.flat_map_once_with_storage[TxLiveCap[Cap], A, _commit_after_rowid[Cap, A, R, BuildResult]](
        c, TxLiveCap[Cap](session^, tx^, inner^)
    )


def execute_insert_rowid_and_commit[
    Cap: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    BuildResult: def(var Cap, Int64) thin -> A,
](
    c: EffectConstruction[SqlError, R], var session: SqlSession, var tx: SqlTransaction, var stmt: OneShotStatement, var cap: Cap
) -> Effect[A, SqlError, R]:
    """Execute an INSERT inside `tx`, query `last_insert_rowid()`, commit, and close `session`."""
    var eff = tx.execute(c, stmt^)
    return eff^.flat_map_once_with_storage[TxLiveCap[Cap], A, _query_rowid_step[Cap, A, R, BuildResult]](
        c, TxLiveCap[Cap](session^, tx^, cap^)
    )
