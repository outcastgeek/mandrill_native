"""Mojo 1.3.0 `effect_sql` package: bounded-memory regional SQL over `crates/effect_sql` + Turso.

Imports `effect` ONLY (zero HTTP/Axum/ASGI dependency) and bridges untouched `crates/effect_sql`
inside the consumer's dedicated `Region[SqlSegment]` across 7 physically disjoint partitions.
Supports native Turso MVCC (`SqlTransactionMode.concurrent`), linear session/transaction/
savepoint/cursor/down-plan/recovery handles (`not Deinitable else "..."`), pure-Mojo `comptime`
`SqlSchema` + typed query DSL, and `--interpreter-libs` real Turso `comptime` verification.
"""

from .capabilities import HasSqlClient, HasSqlMemory
from .client import (
    DirtyMigrationInfo,
    DownPlan,
    DownPlanLease,
    SqlClient,
    SqlCompletion,
    SqlCursor,
    SqlCursorLease,
    SqlMigrator,
    SqlRecoveryAssessor,
    SqlRecoveryLease,
    SqlRecoverySession,
    SqlRowFoldStep,
    SqlSavepoint,
    SqlSavepointLease,
    SqlSession,
    SqlSessionLease,
    SqlSyncStatsSnapshot,
    SqlTransaction,
    SqlTransactionBorrow,
    SqlTransactionLease,
    SqlTransactionRef,
    SqlVerificationQuery,
    SqlVerificationReport,
    fold_rows_effect,
    fold_rows_on_transaction_effect,
    verify_catalog_and_queries_effect,
    with_managed_transaction_effect,
    with_recovery_effect,
    with_savepoint_effect,
    with_session_effect,
    with_session_transaction_effect,
    with_transaction_effect,
)
from .comptime_demand import (
    SqlComptimeDemand,
    comptime_assert_sql_budget,
    comptime_query_sql_demand,
)
from .comptime_verify import (
    CheckedSqlQuery,
    MigrationVerificationProof,
    checked_raw_sql,
    verify_migrations_comptime,
    verify_schema_query_comptime,
)
from .config import (
    RecoveryDecision,
    SqlCapacities,
    SqlColType,
    SqlConnectOptions,
    SqlOperationKind,
    SqlSegmentBudget,
    SqlTokioConfig,
    SqlTransactionMode,
    TursoExperimentalFeature,
)
from .demand import SqlDemand, query_sql_demand
from .errors import SqlError, SqlErrorKind
from .ffi import (
    CMojoDropCtxFn,
    CSqlCompletionRecord,
    CSqlObserverCallbacks,
    CSqlObserverCompletedFn,
    SQL_EXP_ATTACH,
    SQL_EXP_CUSTOM_TYPES,
    SQL_EXP_GENERATED_COLUMNS,
    SQL_EXP_INDEX_METHOD,
    SQL_EXP_MATERIALIZED_VIEWS,
    SQL_EXP_MULTIPROCESS_WAL,
    SQL_EXP_MVCC_PASSIVE_CHECKPOINT,
    SQL_EXP_VACUUM,
    SQL_EXP_WITHOUT_ROWID,
    SQL_TX_CONCURRENT,
    SQL_TX_DEFERRED,
    SQL_TX_EXCLUSIVE,
    SQL_TX_IMMEDIATE,
    assert_sql_c_abi_layouts,
)
from .memory import SqlMemorySnapshot, SqlPartitionUsage
from .row import (
    BatchItemInfo,
    BorrowedBatchRow,
    BorrowedCursorRow,
    BorrowedSqlRow,
    CellCodec,
    RowDecoder,
    SqlBatchResultSet,
    SqlRowSet,
    SqlRowView,
    StaticChoices,
)
from .runtime import (
    HasSqlTokioRuntime,
    SharedTokioRuntime,
    SqlTokioRuntime,
    run_sql_effect,
    run_sql_effect_exit,
)
from .schema import (
    Cols,
    MigrationCatalogSpec,
    SQL_BLOB,
    SQL_BOOL,
    SQL_INT64,
    SQL_NULL,
    SQL_REAL,
    SQL_TEXT,
    SchemaDeleteQuery,
    SchemaInsertQuery,
    SchemaQuerySpec,
    SchemaSelectQuery,
    SchemaUpdateQuery,
    SqlCol,
    SqlColSpec,
    SqlNull,
    SqlSchema,
    SqlTable,
    SqlTableSpec,
    StaticMigrationCatalog,
    StaticMigrationStep,
    StaticMigrationStepSpec,
)
from .statement import (
    MigrationStep,
    OneShotStatement,
    SqlBatch,
    SqlParam,
    SqlParamValue,
    SqlPredicate,
    StatementBuilder,
    StaticCol,
    StaticColSpec,
    StaticIdentifier,
    StaticInsert,
    StaticUpdate,
)
