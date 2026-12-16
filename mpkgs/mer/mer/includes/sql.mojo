"""Opt-in `mer.includes.sql` module: regional SQL (`mpkgs/effect_sql`) over shared Tokio runtime.

Provides:
- `mer_sql()` / `MerSqlInclude`: compile-time `MerConfig` include enabling `MER_EXT_SQL`
  (unlocking `HasSqlClient`, `HasSqlMemory`, `HasSqlTokioRuntime`, and `MerSqlSeg`).
- `validate_mer_sql_budget(...)`: validates `MerSegmentPlan` against exact `query_sql_demand`.
- `prepare_mer_sql(...)`: shares `asgi_rt.shared_tokio_handle()` via `SharedTokioRuntime.from_owned_raw`
  (zero duplicate Tokio thread pools) and opens `SqlClient` inside consumer's `Region[MerSqlSeg]`.
- `run_mer_sql_migrations(...)`: executes checksummed `SqlMigrator.migrate_up` at 0% idle CPU.
- `shutdown_mer_sql(...)`: closes `SqlClient` and drops handles in deterministic reverse order.
"""

from effect import (
    Defect,
    EffectConstruction,
    Finalization,
    MemoryError,
    PreparedMemory,
    ProviderFailure,
    Refusal,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiTokioRuntime
from effect_sql import (
    DirtyMigrationInfo,
    HasSqlMemory,
    HasSqlTokioRuntime,
    MigrationStep,
    SharedTokioRuntime,
    SqlCapacities,
    SqlClient,
    SqlConnectOptions,
    SqlDemand,
    SqlError,
    SqlMemorySnapshot,
    SqlMigrator,
    SqlSegmentBudget,
    run_sql_effect_exit,
)
from ..config import (
    ActionEmpty,
    MER_EXT_SQL,
    MerBudgetError,
    MerConfig,
    MerSegmentPlan,
    validate_sql_demand,
)


# ---------------------------------------------------------------------------
# 1. Compile-Time `MerConfig` Include
# ---------------------------------------------------------------------------

comptime MerSqlInclude = MerConfig[ActionEmpty, MER_EXT_SQL]


def mer_sql() -> MerSqlInclude:
    """Return the opt-in `MerConfig` include enabling `MER_EXT_SQL` (`HasSqlClient`).
    """
    return MerSqlInclude()


# ---------------------------------------------------------------------------
# 2. Internal Zero-Leak Migration Runner Environment & Error Visitors
# ---------------------------------------------------------------------------


def _mer_sql_on_memory(err: MemoryError) -> SqlError:
    return SqlError.from_memory(err)


def _mer_sql_from_expected(err: SqlError) -> SqlError:
    return err


def _mer_sql_from_refusal(r: Refusal) -> SqlError:
    return SqlError.from_refusal(r)


def _mer_sql_from_interrupted() -> SqlError:
    return SqlError.cancelled()


def _mer_sql_from_provider(p: ProviderFailure) -> SqlError:
    _ = p
    return SqlError.from_status(SqlError.Provider)


def _mer_sql_from_defect(d: Defect) -> SqlError:
    _ = d
    return SqlError.defect()


def _mer_sql_from_finalized(f: Finalization[SqlError]) -> SqlError:
    _ = f
    return SqlError.from_status(SqlError.Cleanup)


struct _MerMigrationSqlEnv(
    HasSqlMemory, HasSqlTokioRuntime, UnsafeAuditedCapture
):
    """Minimal consumer-backed Effect environment for executing startup `SqlMigrator` steps.
    """

    var control_mem: PreparedMemory
    var sql_alloc: RegionAllocator
    var tokio_rt: SharedTokioRuntime

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var control_mem: PreparedMemory,
        var sql_alloc: RegionAllocator,
        var tokio_rt: SharedTokioRuntime,
    ):
        self.control_mem = control_mem^
        self.sql_alloc = sql_alloc^
        self.tokio_rt = tokio_rt^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.control_mem

    def sql_control_memory(ref self) -> ref[self] PreparedMemory:
        return self.control_mem

    def sql_segment_allocator(ref self) -> ref[self] RegionAllocator:
        return self.sql_alloc

    def sql_tokio_runtime(ref self) -> ref[self] SharedTokioRuntime:
        return self.tokio_rt


# ---------------------------------------------------------------------------
# 3. Runtime Bundle & Prepare / Migrate / Shutdown Helpers
# ---------------------------------------------------------------------------


struct MerSqlRuntime(Movable, UnsafeAuditedCapture):
    """Owned SQL runtime pairing the shared `SharedTokioRuntime` handle with `SqlClient`.

    Guarantees zero duplicate Tokio thread pools when prepared from an `AsgiTokioRuntime`.
    """

    var shared_tokio: SharedTokioRuntime
    var client: SqlClient

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var shared_tokio: SharedTokioRuntime,
        var client: SqlClient,
    ):
        self.shared_tokio = shared_tokio^
        self.client = client^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.shared_tokio.try_clone(), self.client.try_clone())

    def close(self):
        """Close the underlying `SqlClient` pool explicitly (idempotent)."""
        self.client.close()

    def memory_report(self) raises SqlError -> SqlMemorySnapshot:
        """Snapshot exact active/peak usage across all 7 SQL partitions."""
        return self.client.memory_report()

    def into_parts(deinit self) -> Tuple[SharedTokioRuntime, SqlClient]:
        return (self.shared_tokio^, self.client^)


def validate_mer_sql_budget(
    plan: MerSegmentPlan,
    sql_caps: SqlCapacities,
) raises MerBudgetError -> SqlDemand:
    """Validate `plan`'s `MerSqlSeg` bytes & alignment against exact `query_sql_demand`.
    """
    return validate_sql_demand(plan, sql_caps)


def prepare_mer_sql(
    asgi_rt: AsgiTokioRuntime,
    sql_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    sql_budget: SqlSegmentBudget,
    sql_caps: SqlCapacities,
    connect_opts: SqlConnectOptions,
) raises SqlError -> MerSqlRuntime:
    """Prepare `SqlClient` inside `sql_alloc` sharing `asgi_rt`'s Tokio pool (zero duplicate pools).
    """
    var shared_tokio = SharedTokioRuntime.from_owned_raw(
        asgi_rt.shared_tokio_handle(), control_mem
    )
    var client = SqlClient.open(
        sql_alloc,
        control_mem,
        shared_tokio,
        sql_caps,
        sql_budget,
        connect_opts,
    )
    return MerSqlRuntime(shared_tokio^, client^)


def prepare_mer_sql_with_shared_tokio(
    shared_tokio: SharedTokioRuntime,
    sql_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    sql_budget: SqlSegmentBudget,
    sql_caps: SqlCapacities,
    connect_opts: SqlConnectOptions,
) raises SqlError -> SqlClient:
    """Open `SqlClient` inside `sql_alloc` over an already-attached `SharedTokioRuntime`.
    """
    return SqlClient.open(
        sql_alloc,
        control_mem,
        shared_tokio,
        sql_caps,
        sql_budget,
        connect_opts,
    )


def run_mer_sql_migrations(
    client: SqlClient,
    shared_tokio: SharedTokioRuntime,
    sql_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    journal_name: StaticString,
    steps: List[MigrationStep],
) raises SqlError -> UInt64:
    """Execute checksummed forward `SqlMigrator` migrations at 0% idle CPU on `shared_tokio`.

    Returns the exact number of newly applied migration steps.
    """
    var migrator = SqlMigrator.create(client, journal_name, steps)
    var ctrl_c: PreparedMemory
    var ctrl_env: PreparedMemory
    var alloc_env: RegionAllocator
    var tokio_env: SharedTokioRuntime
    try:
        ctrl_c = control_mem.try_clone()
        ctrl_env = control_mem.try_clone()
        alloc_env = sql_alloc.try_clone()
        tokio_env = shared_tokio.try_clone()
    except mem_err:
        _ = migrator^
        raise SqlError.from_memory(mem_err)

    var sql_c = EffectConstruction[SqlError, _MerMigrationSqlEnv](
        ctrl_c^, _mer_sql_on_memory
    )
    var env = _MerMigrationSqlEnv(ctrl_env^, alloc_env^, tokio_env^)
    var eff = migrator.migrate_up(sql_c)
    var exit = run_sql_effect_exit(eff^, env^)
    _ = sql_c^
    _ = migrator^
    try:
        return exit^.take()
    except reason:
        raise reason.visit[SqlError](
            _mer_sql_from_expected,
            _mer_sql_from_refusal,
            _mer_sql_from_interrupted,
            _mer_sql_from_provider,
            _mer_sql_from_defect,
            _mer_sql_from_finalized,
        )


def inspect_mer_sql_dirty_migration(
    client: SqlClient,
    journal_name: StaticString,
    steps: List[MigrationStep],
) raises SqlError -> DirtyMigrationInfo:
    """Inspect whether the migration journal contains an incomplete/dirty entry.
    """
    var migrator = SqlMigrator.create(client, journal_name, steps)
    var info = migrator.inspect_dirty()
    _ = migrator^
    return info^


def shutdown_mer_sql(var runtime: MerSqlRuntime):
    """Close `SqlClient` and drop `client` strictly before `shared_tokio` (0-leak teardown).
    """
    var shared_tokio, client = runtime^.into_parts()
    client.close()
    _ = client^
    _ = shared_tokio^
