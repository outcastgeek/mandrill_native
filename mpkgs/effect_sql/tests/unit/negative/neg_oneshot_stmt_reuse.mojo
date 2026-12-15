"""Compile-fail negative test: reusing affine `OneShotStatement` after move MUST fail."""

from effect import EffectConstruction, HasMemory, MemoryError, PreparedMemory
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import OneShotStatement, SqlClient, SqlError


struct _DummyEnv(HasMemory, UnsafeAuditedCapture):
    var mem: PreparedMemory

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, var mem: PreparedMemory):
        self.mem = mem^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


def check_oneshot_reuse(
    client: SqlClient, c: EffectConstruction[SqlError, _DummyEnv]
) raises:
    var stmt = OneShotStatement.static_sql("SELECT 1")
    var e1 = client.execute(c, stmt^)
    _ = e1^
    # Invalid: `stmt` is affine move-only (`OneShotStatement`) and was already moved!
    var e2 = client.execute(c, stmt^)
    _ = e2^
