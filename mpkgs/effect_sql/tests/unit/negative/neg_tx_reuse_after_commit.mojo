"""Compile-fail negative test: reusing linear `SqlTransaction` after `commit` MUST fail."""

from std.ffi import c_size_t
from effect import EffectConstruction, HasMemory, MemoryError, PreparedMemory
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import OneShotStatement, SqlError, SqlTransaction


struct _DummyEnv(HasMemory, UnsafeAuditedCapture):
    var mem: PreparedMemory

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, var mem: PreparedMemory):
        self.mem = mem^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


def _on_mem(err: MemoryError) -> SqlError:
    return SqlError.from_memory(err)


def check_tx_reuse(
    var tx: SqlTransaction, c: EffectConstruction[SqlError, _DummyEnv]
) raises:
    var e1 = tx^.commit(c)
    _ = e1^
    # Invalid: `tx` was linearly consumed by `commit(deinit self)` above!
    var e2 = tx.execute(c, OneShotStatement.static_sql("SELECT 1"))
    _ = e2^
