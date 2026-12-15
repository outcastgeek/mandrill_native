"""Mojo 1.3 `effect_sql` package: bounded-memory regional SQL over `crates/effect_sql` + Turso.

Imports `effect` ONLY (zero HTTP/Axum/ASGI dependency) and bridges untouched `crates/effect_sql`
inside the consumer's dedicated `Region[SqlSegment]` across 7 physically disjoint partitions.
"""

from .capabilities import HasSqlClient, HasSqlMemory
from .client import (
    DirtyMigrationInfo,
    MigrationStep,
    SqlClient,
    SqlCursor,
    SqlMigrator,
    SqlSavepoint,
    SqlSession,
    SqlSyncStatsSnapshot,
    SqlTransaction,
)
from .config import (
    SqlCapacities,
    SqlConnectOptions,
    SqlSegmentBudget,
    SqlTokioConfig,
)
from .demand import SqlDemand, query_sql_demand
from .errors import SqlError
from .ffi import assert_sql_c_abi_layouts
from .memory import SqlMemorySnapshot, SqlPartitionUsage
from .row import BorrowedCursorRow, BorrowedSqlRow, SqlRowSet
from .runtime import (
    HasSqlTokioRuntime,
    SharedTokioRuntime,
    SqlTokioRuntime,
    run_sql_effect,
    run_sql_effect_exit,
)
from .statement import (
    OneShotStatement,
    SqlBatch,
    SqlParamValue,
    SqlPredicate,
    StatementBuilder,
    StaticCol,
    StaticColSpec,
    StaticIdentifier,
    StaticInsert,
    StaticUpdate,
)
