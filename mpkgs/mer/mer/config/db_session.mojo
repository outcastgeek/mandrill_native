"""Pyramid per-request database session (`MerDbSession`) backed by scoped `effect_sql.SqlTransactionBorrow`.

Follows Pyramid's `request.dbsession` + `pyramid_tm` contract strictly inside `Effect[A, E, R]`:
- `MerDbSession` holds a non-owning `SqlTransactionBorrow` borrowed from the active linear
  `SqlTransaction` owned by the `mer_tm` tween's `ensuring_with_storage` finalizer.
- Because `MerDbSession` cannot commit, roll back, or drop the underlying transaction handle,
  transactional lifecycle authority (commit vs. rollback vs. `CommitOutcomeUnknown` preservation
  and async `session.close()`) remains 100% with `mer_tm` — ZERO synchronous `__deinit__` rollback
  shortcuts.
- When `mer_tm` finishes, it calls `invalidate()` on the borrowed session before settling the
  linear transaction, so any escaped copy fails immediately with `SqlError.consumed()`.
- Handlers and business logic may call `dbsession.doom()` (mirroring `transaction.doom()`) to
  veto commit even when returning a 2xx response.
"""

from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    RegionAllocation,
    RegionalText,
)
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import (
    OneShotStatement,
    RowDecoder,
    SqlBatch,
    SqlBatchResultSet,
    SqlCursorLease,
    SqlError,
    SqlRowFoldStep,
    SqlRowSet,
    SqlSavepointLease,
    SqlTransaction,
    SqlTransactionBorrow,
)


struct MerDbSession(Copyable, Movable, UnsafeAuditedCapture):
    """Per-request Pyramid `dbsession` bound inside `MerRequestState` by `mer_tm`.

    Delegates all query, decode, batch, cursor, fold, and savepoint operations directly
    to `effect_sql.SqlTransactionBorrow` without duplicating or bypassing `effect_sql`.
    """

    var _tx: SqlTransactionBorrow
    var _doomed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, tx: SqlTransactionBorrow, doomed: Bool = False):
        self._tx = tx.copy()
        self._doomed = doomed

    def __init__(out self, *, copy: Self):
        self._tx = copy._tx.copy()
        self._doomed = copy._doomed

    @staticmethod
    def from_transaction(tx: SqlTransaction) -> Self:
        """Create a scoped `MerDbSession` borrowing a live linear `SqlTransaction`."""
        return Self(SqlTransactionBorrow.from_transaction(tx), doomed=False)

    def transaction_borrow(self) -> SqlTransactionBorrow:
        """Return a copy of the underlying non-owning `effect_sql.SqlTransactionBorrow`."""
        return self._tx.copy()

    def is_valid(self) -> Bool:
        """Return True while the owning `mer_tm` transaction is still live."""
        return self._tx.is_valid()

    def invalidate(mut self):
        """Revoke query access prior to transaction commit/rollback in `mer_tm`."""
        self._tx.invalidate()

    def doom(mut self):
        """Mark the current request transaction doomed so `mer_tm` unconditionally rolls back.

        Mirrors `transaction.doom()` in `pyramid_tm`.
        """
        self._doomed = True

    def is_doomed(self) -> Bool:
        """Return True iff `doom()` was called on this request transaction."""
        return self._doomed

    # -----------------------------------------------------------------------
    # Delegated `SqlTransactionBorrow` Operations (100% `effect_sql`)
    # -----------------------------------------------------------------------

    def execute[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[UInt64, SqlError, R]:
        return self._tx.execute[R](construction, stmt^)

    def scalar_i64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Int64, SqlError, R]:
        return self._tx.scalar_i64[R](construction, stmt^)

    def scalar_f64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Float64, SqlError, R]:
        return self._tx.scalar_f64[R](construction, stmt^)

    def scalar_text[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[RegionalText, SqlError, R]:
        return self._tx.scalar_text[R](construction, stmt^)

    def scalar_blob[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[RegionAllocation, SqlError, R]:
        return self._tx.scalar_blob[R](construction, stmt^)

    def first[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Optional[SqlRowSet], SqlError, R]:
        return self._tx.first[R](construction, stmt^)

    def first_decoded[
        Dec: RowDecoder, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Optional[Dec.Output], SqlError, R]:
        return self._tx.first_decoded[Dec, R](construction, stmt^)

    def query_rows[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlRowSet, SqlError, R]:
        return self._tx.query_rows[R](construction, stmt^)

    def query_decoded[
        Dec: RowDecoder, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[List[Dec.Output], SqlError, R]:
        return self._tx.query_decoded[Dec, R](construction, stmt^)

    def batch[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var batch: SqlBatch,
    ) -> Effect[UInt64, SqlError, R]:
        return self._tx.batch[R](construction, batch^)

    def batch_with_results[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var batch: SqlBatch,
    ) -> Effect[SqlBatchResultSet, SqlError, R]:
        return self._tx.batch_with_results[R](construction, batch^)

    def open_cursor[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlCursorLease, SqlError, R]:
        return self._tx.open_cursor[R](construction, stmt^)

    def fold_rows[
        Step: SqlRowFoldStep, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
        var initial: Step.Acc,
        var ctx: Step.Ctx,
    ) -> Effect[Step.Acc, SqlError, R]:
        return self._tx.fold_rows[Step, R](construction, stmt^, initial^, ctx^)

    @inline(.always)
    def savepoint[
        R: HasMemory & Deinitable
    ](
        self, construction: EffectConstruction[SqlError, R]
    ) -> Effect[SqlSavepointLease, SqlError, R]:
        return self._tx.savepoint[R](construction)
