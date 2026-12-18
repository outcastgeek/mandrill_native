"""C-ABI structs, comptime layout locks, and thin `external_call` bindings for `effect_sql_bridge`.

Every struct mirrors `mpkgs/effect_sql/include/effect_sql_bridge.h` and
`mpkgs/effect_sql/rust/src/abi.rs` 1-for-1. `assert_sql_c_abi_layouts()` locks exact
size and alignment at compile time so ABI drift between Rust and Mojo cannot compile.
All C calls pass scalars and pointers only (zero by-value struct arguments).
"""

from std.collections import Array
from std.ffi import c_size_t, external_call
from std.sys import align_of, size_of
from effect.core.capture import UnsafeAuditedCapture
from .config import (
    SqlCapacities,
    SqlSegmentBudget,
    SqlTokioConfig,
)

# Status codes matching `SqlStatus` in `effect_sql_bridge.h`
comptime SQL_OK = Int32(0)
comptime SQL_PENDING = Int32(1)
comptime SQL_ERR_INVALID = Int32(2)
comptime SQL_ERR_MEMORY_NO_SLOT = Int32(3)
comptime SQL_ERR_MEMORY_TOO_LARGE = Int32(4)
comptime SQL_ERR_MEMORY_BUDGET = Int32(5)
comptime SQL_ERR_MEMORY_CLOSED = Int32(6)
comptime SQL_ERR_MEMORY_BUSY = Int32(7)
comptime SQL_ERR_ROW_ABSENT = Int32(8)
comptime SQL_ERR_CONSTRAINT = Int32(9)
comptime SQL_ERR_PROVIDER = Int32(10)
comptime SQL_ERR_DECODE = Int32(11)
comptime SQL_ERR_COMMIT_OUTCOME_UNKNOWN = Int32(12)
comptime SQL_ERR_REPLICA_NOT_AUTHORITATIVE = Int32(13)
comptime SQL_ERR_MAINTENANCE_REQUIRED = Int32(14)
comptime SQL_ERR_INACTIVE_SESSION = Int32(15)
comptime SQL_ERR_CONSUMED = Int32(16)
comptime SQL_ERR_ROW_LIMIT = Int32(17)
comptime SQL_ERR_MIGRATION = Int32(18)
comptime SQL_ERR_CLEANUP = Int32(19)
comptime SQL_ERR_IDENTIFIER = Int32(20)
comptime SQL_ERR_BINDING = Int32(21)
comptime SQL_ERR_CONFIG = Int32(22)
comptime SQL_ERR_NATIVE_MEMORY_UNACKNOWLEDGED = Int32(23)
comptime SQL_ERR_PREPARED_ROW_NO_SLOT = Int32(24)
comptime SQL_ERR_PREPARED_ROW_CAPACITY = Int32(25)
comptime SQL_ERR_UNSUPPORTED_FEATURE = Int32(26)
comptime SQL_ERR_CANCELLED = Int32(27)
comptime SQL_ERR_DEFECT = Int32(28)

# Parameter kind discriminants
comptime SQL_PARAM_NULL = UInt8(0)
comptime SQL_PARAM_INT64 = UInt8(1)
comptime SQL_PARAM_FLOAT64 = UInt8(2)
comptime SQL_PARAM_TEXT = UInt8(3)
comptime SQL_PARAM_BLOB = UInt8(4)

# Migration direction, transaction mode, recovery, experimental & telemetry discriminants
comptime SQL_MIGRATION_DIR_NONE = UInt8(0)
comptime SQL_MIGRATION_DIR_UP = UInt8(1)
comptime SQL_MIGRATION_DIR_DOWN = UInt8(2)

comptime SQL_TX_DEFERRED = UInt8(0)
comptime SQL_TX_IMMEDIATE = UInt8(1)
comptime SQL_TX_EXCLUSIVE = UInt8(2)
comptime SQL_TX_CONCURRENT = UInt8(3)

comptime SQL_RECOVERY_ABORT = UInt8(0)
comptime SQL_RECOVERY_STEP_APPLIED = UInt8(1)
comptime SQL_RECOVERY_STEP_NOT_APPLIED = UInt8(2)

comptime SQL_EXP_ATTACH = UInt32(1) << UInt32(0)
comptime SQL_EXP_CUSTOM_TYPES = UInt32(1) << UInt32(1)
comptime SQL_EXP_GENERATED_COLUMNS = UInt32(1) << UInt32(2)
comptime SQL_EXP_INDEX_METHOD = UInt32(1) << UInt32(3)
comptime SQL_EXP_MATERIALIZED_VIEWS = UInt32(1) << UInt32(4)
comptime SQL_EXP_MULTIPROCESS_WAL = UInt32(1) << UInt32(5)
comptime SQL_EXP_MVCC_PASSIVE_CHECKPOINT = UInt32(1) << UInt32(6)
comptime SQL_EXP_VACUUM = UInt32(1) << UInt32(7)
comptime SQL_EXP_WITHOUT_ROWID = UInt32(1) << UInt32(8)

comptime SQL_OBS_OP_EXECUTE = UInt8(0)
comptime SQL_OBS_OP_QUERY = UInt8(1)
comptime SQL_OBS_OP_FIRST = UInt8(2)
comptime SQL_OBS_OP_SCALAR = UInt8(3)
comptime SQL_OBS_OP_FOLD = UInt8(4)
comptime SQL_OBS_OP_BATCH = UInt8(5)
comptime SQL_OBS_OP_TRANSACTION = UInt8(6)
comptime SQL_OBS_OP_SAVEPOINT = UInt8(7)
comptime SQL_OBS_OP_MIGRATION = UInt8(8)

# C function pointer aliases (thin C ABI)
comptime CMojoAllocFn = def(
    c_size_t, c_size_t, c_size_t, Pointer[Int32, MutUnsafeUntrackedOrigin]
) abi(.c) thin -> c_size_t
comptime CMojoDeallocFn = def(
    c_size_t, c_size_t, c_size_t, c_size_t
) abi(.c) thin -> None
comptime CMojoDropCtxFn = def(c_size_t) abi(.c) thin -> None
comptime CMojoWakeFn = def(c_size_t) abi(.c) thin -> None
comptime CSqlDriverPollFn = def(c_size_t) abi(.c) thin -> Int32
comptime CSqlDriverCancelFn = def(c_size_t) abi(.c) thin -> None
comptime CSqlDriverDestroyFn = def(c_size_t) abi(.c) thin -> None
comptime CSqlDriverInstallWakerFn = def(
    c_size_t, c_size_t, CMojoWakeFn
) abi(.c) thin -> None
comptime CSqlObserverCompletedFn = def(
    c_size_t, Pointer[CSqlCompletionRecord, ImmUnsafeUntrackedOrigin]
) abi(.c) thin -> None


@fieldwise_init
struct CMojoSlice(Copyable, ImplicitlyCopyable, Movable):
    var data: c_size_t
    var len: c_size_t

    @staticmethod
    def empty() -> Self:
        return Self(c_size_t(0), c_size_t(0))

    @staticmethod
    def from_static(s: StaticString) -> Self:
        var raw = s.as_bytes()
        if len(raw) == 0:
            return Self.empty()
        return Self(c_size_t(Int(raw.unsafe_ptr())), c_size_t(len(raw)))

    @staticmethod
    def from_span[origin: ImmOrigin](span: Span[UInt8, origin]) -> Self:
        if len(span) == 0:
            return Self.empty()
        return Self(c_size_t(Int(span.unsafe_ptr())), c_size_t(len(span)))


@fieldwise_init
struct CMojoAllocatorVTable(Copyable, ImplicitlyCopyable, Movable):
    var ctx: c_size_t
    var allocate: CMojoAllocFn
    var deallocate: CMojoDeallocFn
    var drop_ctx: CMojoDropCtxFn


@fieldwise_init
struct CMojoRegionUsage(Copyable, ImplicitlyCopyable, Movable):
    var capacity_bytes: c_size_t
    var active_bytes: c_size_t
    var peak_bytes: c_size_t
    var refusals: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(c_size_t(0), c_size_t(0), c_size_t(0), c_size_t(0))


@fieldwise_init
struct CMojoTokioConfig(Copyable, ImplicitlyCopyable, Movable):
    var worker_threads: UInt32
    var max_blocking_threads: UInt32
    var task_admission_limit: UInt32
    var blocking_admission_limit: UInt32
    var prepared_timers: UInt32
    var install_os_signal_cancel: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var diag_entries: UInt32
    var diag_messages: UInt32
    var diag_bytes_per_message: UInt32
    var diag_snapshots: UInt32

    @staticmethod
    def from_config(cfg: SqlTokioConfig) -> Self:
        return Self(
            cfg.worker_threads,
            cfg.max_blocking_threads,
            cfg.task_admission_limit,
            cfg.blocking_admission_limit,
            cfg.prepared_timers,
            UInt8(1) if cfg.install_os_signal_cancel else UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            cfg.diag_entries,
            cfg.diag_messages,
            cfg.diag_bytes_per_message,
            cfg.diag_snapshots,
        )


@fieldwise_init
struct CSqlCapacities(Copyable, ImplicitlyCopyable, Movable):
    var max_connections: UInt32
    var sessions: UInt32
    var frames_per_session: UInt32
    var row_lanes: UInt32
    var rows_per_lane: UInt32
    var max_columns_per_row: UInt32
    var bytes_per_row: UInt32
    var column_name_bytes: UInt32
    var column_type_bytes: UInt32
    var prepared_statements: UInt32
    var statement_sql_bytes: UInt32
    var statement_bindings: UInt32
    var statement_binding_bytes: UInt32
    var prepared_batches: UInt32
    var statements_per_batch: UInt32
    var result_outputs: UInt32
    var rows_per_output: UInt32
    var cleanup_buffers: UInt32
    var cleanup_retained_entries: UInt32
    var panic_slots: UInt32
    var panic_bytes_per_message: UInt32
    var recipe_frames: UInt32

    @staticmethod
    def from_config(c: SqlCapacities) -> Self:
        return Self(
            c.max_connections,
            c.sessions,
            c.frames_per_session,
            c.row_lanes,
            c.rows_per_lane,
            c.max_columns_per_row,
            c.bytes_per_row,
            c.column_name_bytes,
            c.column_type_bytes,
            c.prepared_statements,
            c.statement_sql_bytes,
            c.statement_bindings,
            c.statement_binding_bytes,
            c.prepared_batches,
            c.statements_per_batch,
            c.result_outputs,
            c.rows_per_output,
            c.cleanup_buffers,
            c.cleanup_retained_entries,
            c.panic_slots,
            c.panic_bytes_per_message,
            c.recipe_frames,
        )


@fieldwise_init
struct CSqlDemand(Copyable, ImplicitlyCopyable, Movable):
    var min_total_bytes: c_size_t
    var required_alignment: c_size_t
    var min_meta_bytes: c_size_t
    var min_sessions_bytes: c_size_t
    var min_row_lanes_bytes: c_size_t
    var min_statements_bytes: c_size_t
    var min_batches_bytes: c_size_t
    var min_rows_bytes: c_size_t
    var min_cleanup_bytes: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
        )


@fieldwise_init
struct CSqlSegmentBudget(Copyable, ImplicitlyCopyable, Movable):
    var total_segment_bytes: c_size_t
    var alignment: c_size_t
    var meta_bytes: c_size_t
    var sessions_bytes: c_size_t
    var row_lanes_bytes: c_size_t
    var statements_bytes: c_size_t
    var batches_bytes: c_size_t
    var rows_bytes: c_size_t
    var cleanup_bytes: c_size_t

    @staticmethod
    def from_config(b: SqlSegmentBudget) -> Self:
        return Self(
            c_size_t(b.total_segment_bytes),
            c_size_t(b.alignment),
            c_size_t(b.meta_bytes),
            c_size_t(b.sessions_bytes),
            c_size_t(b.row_lanes_bytes),
            c_size_t(b.statements_bytes),
            c_size_t(b.batches_bytes),
            c_size_t(b.rows_bytes),
            c_size_t(b.cleanup_bytes),
        )


@fieldwise_init
struct CSqlMemoryReport(Copyable, ImplicitlyCopyable, Movable):
    var committed_bytes: c_size_t
    var root_control_bytes: c_size_t
    var partition_storage_bytes: c_size_t
    var meta: CMojoRegionUsage
    var sessions: CMojoRegionUsage
    var row_lanes: CMojoRegionUsage
    var statements: CMojoRegionUsage
    var batches: CMojoRegionUsage
    var rows: CMojoRegionUsage
    var cleanup: CMojoRegionUsage

    @staticmethod
    def zeroed() -> Self:
        return Self(
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            CMojoRegionUsage.zeroed(),
            CMojoRegionUsage.zeroed(),
            CMojoRegionUsage.zeroed(),
            CMojoRegionUsage.zeroed(),
            CMojoRegionUsage.zeroed(),
            CMojoRegionUsage.zeroed(),
            CMojoRegionUsage.zeroed(),
        )


@fieldwise_init
struct CSqlConnectOptions(Copyable, ImplicitlyCopyable, Movable):
    var url_or_path: CMojoSlice
    var sync_remote_url: CMojoSlice
    var sync_auth_token: CMojoSlice
    var encryption_cipher: CMojoSlice
    var encryption_hexkey: CMojoSlice
    var sync_client_name: CMojoSlice
    var sync_long_poll_timeout_ms: UInt64
    var statement_cache_capacity: UInt32
    var busy_timeout_ms: UInt32
    var experimental_features_mask: UInt32
    var foreign_keys: UInt8
    var create_if_missing: UInt8
    var read_only: UInt8
    var experimental_fts: UInt8
    var acknowledge_native_turso_memory: UInt8
    var in_memory: UInt8
    var mvcc: UInt8
    var sync_bootstrap_if_empty: UInt8
    var sync_logical_mvcc_pull: Int8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8


@fieldwise_init
struct CSqlParam(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    var kind: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var pad5: UInt8
    var pad6: UInt8
    var i64_val: Int64
    var f64_val: Float64
    var bytes: CMojoSlice

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def null() -> Self:
        return Self(
            SQL_PARAM_NULL,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            Int64(0),
            Float64(0.0),
            CMojoSlice.empty(),
        )

    @staticmethod
    def int64(val: Int64) -> Self:
        return Self(
            SQL_PARAM_INT64,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            val,
            Float64(0.0),
            CMojoSlice.empty(),
        )

    @staticmethod
    def float64(val: Float64) -> Self:
        return Self(
            SQL_PARAM_FLOAT64,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            Int64(0),
            val,
            CMojoSlice.empty(),
        )

    @staticmethod
    def text(slice: CMojoSlice) -> Self:
        return Self(
            SQL_PARAM_TEXT,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            Int64(0),
            Float64(0.0),
            slice,
        )

    @staticmethod
    def blob(slice: CMojoSlice) -> Self:
        return Self(
            SQL_PARAM_BLOB,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            Int64(0),
            Float64(0.0),
            slice,
        )


@fieldwise_init
struct CSqlBatchStatement(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var sql: CMojoSlice
    var params: c_size_t
    var param_count: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct CSqlMigrationEntry(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var version: Int64
    var no_tx: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var pad5: UInt8
    var pad6: UInt8
    var name: CMojoSlice
    var up_sql: CMojoSlice
    var down_sql: CMojoSlice

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


# Authoritative C-ABI fixed buffer capacities matching `effect_sql_bridge.h` / `rust/src/abi.rs`.
comptime DIRTY_MIGRATION_NAME_BUF_LEN = 128
comptime DIRTY_MIGRATION_CHECKSUM_BUF_LEN = 48


@fieldwise_init
struct CSqlDirtyMigrationInfo(Copyable, Movable):
    var version: Int64
    var present: UInt8
    var direction: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var pad5: UInt8
    var name_len: c_size_t
    var checksum_len: c_size_t
    var name_buf: Array[UInt8, DIRTY_MIGRATION_NAME_BUF_LEN]
    var checksum_buf: Array[UInt8, DIRTY_MIGRATION_CHECKSUM_BUF_LEN]

    @staticmethod
    def zeroed() -> Self:
        return Self(
            Int64(0),
            UInt8(0),
            SQL_MIGRATION_DIR_NONE,
            0,
            0,
            0,
            0,
            0,
            0,
            c_size_t(0),
            c_size_t(0),
            Array[UInt8, DIRTY_MIGRATION_NAME_BUF_LEN](fill=UInt8(0)),
            Array[UInt8, DIRTY_MIGRATION_CHECKSUM_BUF_LEN](fill=UInt8(0)),
        )


@fieldwise_init
struct CSqlSyncStats(Copyable, ImplicitlyCopyable, Movable):
    var cdc_operations: Int64
    var main_wal_bytes: UInt64
    var revert_wal_bytes: UInt64
    var last_pull_unix_seconds: Int64
    var last_push_unix_seconds: Int64
    var network_sent_bytes: c_size_t
    var network_received_bytes: c_size_t
    var has_last_pull: UInt8
    var has_last_push: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var pad5: UInt8

    @staticmethod
    def zeroed() -> Self:
        return Self(
            Int64(0),
            UInt64(0),
            UInt64(0),
            Int64(0),
            Int64(0),
            c_size_t(0),
            c_size_t(0),
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
        )


@fieldwise_init
struct CSqlOpOutcome(Copyable, ImplicitlyCopyable, Movable):
    var status: Int32
    var migration_phase: UInt8
    var outcome_uncertain: UInt8
    var bool_val: UInt8
    var has_migration_version: UInt8
    var u64_val: UInt64
    var i64_val: Int64
    var f64_val: Float64
    var handle: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(
            SQL_PENDING,
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt64(0),
            Int64(0),
            Float64(0.0),
            c_size_t(0),
        )


@fieldwise_init
struct CSqlCompletionRecord(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var operation: UInt8
    var succeeded: UInt8
    var defected: UInt8
    var interrupted: UInt8
    var cleanup_failed: UInt8
    var has_result_count: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var duration_nanos: UInt64
    var result_count: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct CSqlObserverCallbacks(Copyable, ImplicitlyCopyable, Movable):
    var ctx: c_size_t
    var on_completed: CSqlObserverCompletedFn
    var drop_ctx: CMojoDropCtxFn


@fieldwise_init
struct CSqlVerificationQueryEntry(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var name: CMojoSlice
    var sql: CMojoSlice
    var expected_params: Int64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct CSqlVerificationSummary(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var migrations_applied: c_size_t
    var queries_verified: c_size_t
    var reversibility_verified: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var pad5: UInt8
    var pad6: UInt8

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def zeroed() -> Self:
        return Self(
            c_size_t(0),
            c_size_t(0),
            UInt8(0),
            0,
            0,
            0,
            0,
            0,
            0,
            0,
        )


def assert_sql_c_abi_layouts():
    """Compile-time C-ABI layout lock paired verbatim with `effect_sql_bridge.h` and `rust/src/abi.rs`.
    """
    comptime PTR = size_of[c_size_t]()
    comptime assert size_of[CMojoSlice]() == 2 * PTR, "CMojoSlice size drift"
    comptime assert (
        align_of[CMojoSlice]() == align_of[c_size_t]()
    ), "CMojoSlice align drift"
    comptime assert (
        size_of[CMojoAllocatorVTable]() == 4 * PTR
    ), "CMojoAllocatorVTable size drift"
    comptime assert (
        align_of[CMojoAllocatorVTable]() == align_of[c_size_t]()
    ), "CMojoAllocatorVTable align drift"
    comptime assert (
        size_of[CMojoRegionUsage]() == 4 * PTR
    ), "CMojoRegionUsage size drift"
    comptime assert (
        align_of[CMojoRegionUsage]() == align_of[c_size_t]()
    ), "CMojoRegionUsage align drift"
    comptime assert (
        size_of[CMojoTokioConfig]() == 40
    ), "CMojoTokioConfig size drift"
    comptime assert (
        align_of[CMojoTokioConfig]() == 4
    ), "CMojoTokioConfig align drift"
    comptime assert (
        size_of[CSqlCapacities]() == 22 * 4
    ), "CSqlCapacities size drift"
    comptime assert (
        align_of[CSqlCapacities]() == 4
    ), "CSqlCapacities align drift"
    comptime assert size_of[CSqlDemand]() == 9 * PTR, "CSqlDemand size drift"
    comptime assert (
        align_of[CSqlDemand]() == align_of[c_size_t]()
    ), "CSqlDemand align drift"
    comptime assert (
        size_of[CSqlSegmentBudget]() == 9 * PTR
    ), "CSqlSegmentBudget size drift"
    comptime assert (
        align_of[CSqlSegmentBudget]() == align_of[c_size_t]()
    ), "CSqlSegmentBudget align drift"
    comptime assert (
        size_of[CSqlMemoryReport]() == 31 * PTR
    ), "CSqlMemoryReport size drift"
    comptime assert (
        align_of[CSqlMemoryReport]() == align_of[c_size_t]()
    ), "CSqlMemoryReport align drift"
    comptime assert (
        size_of[CSqlConnectOptions]() == 12 * PTR + 32
    ), "CSqlConnectOptions size drift"
    comptime assert (
        align_of[CSqlConnectOptions]() == 8
    ), "CSqlConnectOptions align drift"
    comptime assert size_of[CSqlParam]() == 24 + 2 * PTR, "CSqlParam size drift"
    comptime assert align_of[CSqlParam]() == 8, "CSqlParam align drift"
    comptime assert (
        size_of[CSqlBatchStatement]() == 4 * PTR
    ), "CSqlBatchStatement size drift"
    comptime assert (
        align_of[CSqlBatchStatement]() == align_of[c_size_t]()
    ), "CSqlBatchStatement align drift"
    comptime assert (
        size_of[CSqlMigrationEntry]() == 16 + 6 * PTR
    ), "CSqlMigrationEntry size drift"
    comptime assert (
        align_of[CSqlMigrationEntry]() == 8
    ), "CSqlMigrationEntry align drift"
    comptime assert (
        size_of[CSqlDirtyMigrationInfo]() == 192 + 2 * PTR
    ), "CSqlDirtyMigrationInfo size drift"
    comptime assert (
        align_of[CSqlDirtyMigrationInfo]() == 8
    ), "CSqlDirtyMigrationInfo align drift"
    comptime assert (
        size_of[CSqlSyncStats]() == 48 + 2 * PTR
    ), "CSqlSyncStats size drift"
    comptime assert align_of[CSqlSyncStats]() == 8, "CSqlSyncStats align drift"
    comptime assert (
        size_of[CSqlOpOutcome]() == 32 + PTR
    ), "CSqlOpOutcome size drift"
    comptime assert align_of[CSqlOpOutcome]() == 8, "CSqlOpOutcome align drift"
    comptime assert (
        size_of[CSqlCompletionRecord]() == 24
    ), "CSqlCompletionRecord size drift"
    comptime assert (
        align_of[CSqlCompletionRecord]() == 8
    ), "CSqlCompletionRecord align drift"
    comptime assert (
        size_of[CSqlObserverCallbacks]() == 3 * PTR
    ), "CSqlObserverCallbacks size drift"
    comptime assert (
        align_of[CSqlObserverCallbacks]() == align_of[c_size_t]()
    ), "CSqlObserverCallbacks align drift"
    comptime assert (
        size_of[CSqlVerificationQueryEntry]() == 4 * PTR + 8
    ), "CSqlVerificationQueryEntry size drift"
    comptime assert (
        align_of[CSqlVerificationQueryEntry]() == 8
    ), "CSqlVerificationQueryEntry align drift"
    comptime assert (
        size_of[CSqlVerificationSummary]() == 2 * PTR + 8
    ), "CSqlVerificationSummary size drift"
    comptime assert (
        align_of[CSqlVerificationSummary]() == 8
    ), "CSqlVerificationSummary align drift"


# ---------------------------------------------------------------------------
# Thin external_call wrappers (pointer & scalar parameters only)
# ---------------------------------------------------------------------------


def ffi_bridge_tokio_create(
    vtable: CMojoAllocatorVTable,
    segment_bytes: c_size_t,
    alignment: c_size_t,
    config: CMojoTokioConfig,
    mut out_status: Int32,
) -> c_size_t:
    assert_sql_c_abi_layouts()
    var vt = vtable
    var cfg = config
    return external_call["mojo_bridge_tokio_create", c_size_t](
        Pointer(to=vt),
        segment_bytes,
        alignment,
        Pointer(to=cfg),
        Pointer(to=out_status),
    )


def ffi_bridge_tokio_shared_handle(rt: c_size_t) -> c_size_t:
    return external_call["mojo_bridge_tokio_shared_handle", c_size_t](rt)


def ffi_bridge_shared_tokio_destroy(handle: c_size_t):
    external_call["mojo_bridge_shared_tokio_destroy", NoneType](handle)


def ffi_bridge_tokio_destroy(rt: c_size_t):
    external_call["mojo_bridge_tokio_destroy", NoneType](rt)


def ffi_sql_query_demand(
    capacities: CSqlCapacities, mut out_demand: CSqlDemand
) -> Int32:
    assert_sql_c_abi_layouts()
    var cap = capacities
    return external_call["effect_sql_query_demand", Int32](
        Pointer(to=cap), Pointer(to=out_demand)
    )


def ffi_sql_memory_report(
    client: c_size_t, mut out_report: CSqlMemoryReport
) -> Int32:
    return external_call["effect_sql_memory_report", Int32](
        client, Pointer(to=out_report)
    )


def ffi_sql_client_open(
    vtable: CMojoAllocatorVTable,
    shared_tokio: c_size_t,
    capacities: CSqlCapacities,
    budget: CSqlSegmentBudget,
    options: CSqlConnectOptions,
    mut out_status: Int32,
) -> c_size_t:
    assert_sql_c_abi_layouts()
    var vt = vtable
    var cap = capacities
    var bg = budget
    var opt = options
    return external_call["effect_sql_client_open", c_size_t](
        Pointer(to=vt),
        shared_tokio,
        Pointer(to=cap),
        Pointer(to=bg),
        Pointer(to=opt),
        Pointer(to=out_status),
    )


def ffi_sql_client_close(client: c_size_t):
    external_call["effect_sql_client_close", NoneType](client)


def ffi_sql_client_destroy(client: c_size_t):
    external_call["effect_sql_client_destroy", NoneType](client)


def ffi_sql_client_kernel_ptr(client: c_size_t) -> c_size_t:
    return external_call["effect_sql_client_kernel_ptr", c_size_t](client)


def ffi_sql_client_ptr(client: c_size_t) -> c_size_t:
    return external_call["effect_sql_client_ptr", c_size_t](client)


def ffi_sql_client_is_sync_replica(client: c_size_t) -> UInt8:
    return external_call["effect_sql_client_is_sync_replica", UInt8](client)


def ffi_sql_set_observer(
    client: c_size_t, callbacks: CSqlObserverCallbacks
) -> Int32:
    var cb = callbacks
    return external_call["effect_sql_set_observer", Int32](
        client, Pointer(to=cb)
    )


def ffi_sql_run_mojo_effect_blocking(
    shared_tokio: c_size_t,
    mojo_driver: c_size_t,
    poll_fn: CSqlDriverPollFn,
    cancel_fn: CSqlDriverCancelFn,
    destroy_fn: CSqlDriverDestroyFn,
    install_waker_fn: CSqlDriverInstallWakerFn,
) -> Int32:
    return external_call["effect_sql_run_mojo_effect_blocking", Int32](
        shared_tokio,
        mojo_driver,
        poll_fn,
        cancel_fn,
        destroy_fn,
        install_waker_fn,
    )


@inline(.always)
def ffi_sql_op_poll(op: c_size_t, mut out_outcome: CSqlOpOutcome) -> Int32:
    return external_call["effect_sql_op_poll", Int32](
        op, Pointer(to=out_outcome)
    )


@inline(.always)
def ffi_sql_op_cancel(op: c_size_t):
    external_call["effect_sql_op_cancel", NoneType](op)


@inline(.always)
def ffi_sql_op_destroy(op: c_size_t):
    external_call["effect_sql_op_destroy", NoneType](op)


def ffi_sql_execute_start(
    client: c_size_t,
    session_opt: c_size_t,
    sql: CMojoSlice,
    params_ptr: c_size_t,
    param_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var s = sql
    return external_call["effect_sql_execute_start", c_size_t](
        client,
        session_opt,
        Pointer(to=s),
        params_ptr,
        param_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_sql_scalar_i64_start(
    client: c_size_t,
    session_opt: c_size_t,
    sql: CMojoSlice,
    params_ptr: c_size_t,
    param_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var s = sql
    return external_call["effect_sql_scalar_i64_start", c_size_t](
        client,
        session_opt,
        Pointer(to=s),
        params_ptr,
        param_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_sql_scalar_f64_start(
    client: c_size_t,
    session_opt: c_size_t,
    sql: CMojoSlice,
    params_ptr: c_size_t,
    param_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var s = sql
    return external_call["effect_sql_scalar_f64_start", c_size_t](
        client,
        session_opt,
        Pointer(to=s),
        params_ptr,
        param_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_sql_first_row_start(
    client: c_size_t,
    session_opt: c_size_t,
    sql: CMojoSlice,
    params_ptr: c_size_t,
    param_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var s = sql
    return external_call["effect_sql_first_row_start", c_size_t](
        client,
        session_opt,
        Pointer(to=s),
        params_ptr,
        param_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_sql_query_rows_start(
    client: c_size_t,
    session_opt: c_size_t,
    sql: CMojoSlice,
    params_ptr: c_size_t,
    param_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var s = sql
    return external_call["effect_sql_query_rows_start", c_size_t](
        client,
        session_opt,
        Pointer(to=s),
        params_ptr,
        param_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_sql_batch_start(
    client: c_size_t,
    session_opt: c_size_t,
    stmts_ptr: c_size_t,
    stmt_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_batch_start", c_size_t](
        client,
        session_opt,
        stmts_ptr,
        stmt_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_sql_batch_results_start(
    client: c_size_t,
    session_opt: c_size_t,
    stmts_ptr: c_size_t,
    stmt_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_batch_results_start", c_size_t](
        client,
        session_opt,
        stmts_ptr,
        stmt_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_sql_cursor_open_start(
    client: c_size_t,
    session_opt: c_size_t,
    sql: CMojoSlice,
    params_ptr: c_size_t,
    param_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var s = sql
    return external_call["effect_sql_cursor_open_start", c_size_t](
        client,
        session_opt,
        Pointer(to=s),
        params_ptr,
        param_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_sql_cursor_next_start(
    cursor: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_cursor_next_start", c_size_t](
        cursor, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_cursor_close_start(
    cursor: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_cursor_close_start", c_size_t](
        cursor, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_cursor_destroy(cursor: c_size_t):
    external_call["effect_sql_cursor_destroy", NoneType](cursor)


def ffi_sql_session_open_start(
    client: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_session_open_start", c_size_t](
        client, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_session_close_start(
    session: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_session_close_start", c_size_t](
        session, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_session_destroy(session: c_size_t):
    external_call["effect_sql_session_destroy", NoneType](session)


def ffi_sql_tx_begin_with_mode_start(
    session: c_size_t,
    mode_code: UInt8,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_tx_begin_with_mode_start", c_size_t](
        session, mode_code, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_tx_begin_start(
    session: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_tx_begin_start", c_size_t](
        session, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_tx_commit_start(
    tx: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_tx_commit_start", c_size_t](
        tx, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_tx_rollback_start(
    tx: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_tx_rollback_start", c_size_t](
        tx, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_savepoint_begin_start(
    parent: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_savepoint_begin_start", c_size_t](
        parent, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_savepoint_release_start(
    sp: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_savepoint_release_start", c_size_t](
        sp, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_savepoint_rollback_to_start(
    sp: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_savepoint_rollback_to_start", c_size_t](
        sp, wake_ctx, wake_fn, Pointer(to=out_status)
    )


@inline(.always)
def ffi_sql_rows_len(rows: c_size_t) -> c_size_t:
    return external_call["effect_sql_rows_len", c_size_t](rows)


@inline(.always)
def ffi_sql_rows_column_count(rows: c_size_t, row_idx: c_size_t) -> c_size_t:
    return external_call["effect_sql_rows_column_count", c_size_t](
        rows, row_idx
    )


@inline(.always)
def ffi_sql_rows_column_name(
    rows: c_size_t,
    row_idx: c_size_t,
    col_idx: c_size_t,
    mut out_slice: CMojoSlice,
) -> Int32:
    return external_call["effect_sql_rows_column_name", Int32](
        rows, row_idx, col_idx, Pointer(to=out_slice)
    )


@inline(.always)
def ffi_sql_rows_column_index(
    rows: c_size_t,
    row_idx: c_size_t,
    name: CMojoSlice,
    mut out_col_idx: c_size_t,
) -> Int32:
    var n = name
    return external_call["effect_sql_rows_column_index", Int32](
        rows, row_idx, Pointer(to=n), Pointer(to=out_col_idx)
    )


@inline(.always)
def ffi_sql_rows_is_null(
    rows: c_size_t,
    row_idx: c_size_t,
    col_idx: c_size_t,
    mut out_is_null: UInt8,
) -> Int32:
    return external_call["effect_sql_rows_is_null", Int32](
        rows, row_idx, col_idx, Pointer(to=out_is_null)
    )


@inline(.always)
def ffi_sql_rows_get_i64(
    rows: c_size_t, row_idx: c_size_t, col_idx: c_size_t, mut out_val: Int64
) -> Int32:
    return external_call["effect_sql_rows_get_i64", Int32](
        rows, row_idx, col_idx, Pointer(to=out_val)
    )


@inline(.always)
def ffi_sql_rows_get_f64(
    rows: c_size_t, row_idx: c_size_t, col_idx: c_size_t, mut out_val: Float64
) -> Int32:
    return external_call["effect_sql_rows_get_f64", Int32](
        rows, row_idx, col_idx, Pointer(to=out_val)
    )


@inline(.always)
def ffi_sql_rows_get_text(
    rows: c_size_t,
    row_idx: c_size_t,
    col_idx: c_size_t,
    mut out_slice: CMojoSlice,
) -> Int32:
    return external_call["effect_sql_rows_get_text", Int32](
        rows, row_idx, col_idx, Pointer(to=out_slice)
    )


@inline(.always)
def ffi_sql_rows_get_blob(
    rows: c_size_t,
    row_idx: c_size_t,
    col_idx: c_size_t,
    mut out_slice: CMojoSlice,
) -> Int32:
    return external_call["effect_sql_rows_get_blob", Int32](
        rows, row_idx, col_idx, Pointer(to=out_slice)
    )


def ffi_sql_rows_destroy(rows: c_size_t):
    external_call["effect_sql_rows_destroy", NoneType](rows)


@inline(.always)
def ffi_sql_batch_results_len(results: c_size_t) -> c_size_t:
    return external_call["effect_sql_batch_results_len", c_size_t](results)


@inline(.always)
def ffi_sql_batch_results_item_info(
    results: c_size_t,
    item_idx: c_size_t,
    mut out_statement_idx: c_size_t,
    mut out_is_row: UInt8,
    mut out_rows_affected: UInt64,
    mut out_last_insert_rowid: Int64,
) -> Int32:
    return external_call["effect_sql_batch_results_item_info", Int32](
        results,
        item_idx,
        Pointer(to=out_statement_idx),
        Pointer(to=out_is_row),
        Pointer(to=out_rows_affected),
        Pointer(to=out_last_insert_rowid),
    )


@inline(.always)
def ffi_sql_batch_results_row_column_count(
    results: c_size_t, item_idx: c_size_t
) -> c_size_t:
    return external_call["effect_sql_batch_results_row_column_count", c_size_t](
        results, item_idx
    )


@inline(.always)
def ffi_sql_batch_results_row_column_name(
    results: c_size_t,
    item_idx: c_size_t,
    col_idx: c_size_t,
    mut out_slice: CMojoSlice,
) -> Int32:
    return external_call["effect_sql_batch_results_row_column_name", Int32](
        results, item_idx, col_idx, Pointer(to=out_slice)
    )


@inline(.always)
def ffi_sql_batch_results_row_column_index(
    results: c_size_t,
    item_idx: c_size_t,
    name: CMojoSlice,
    mut out_col_idx: c_size_t,
) -> Int32:
    var n = name
    return external_call["effect_sql_batch_results_row_column_index", Int32](
        results, item_idx, Pointer(to=n), Pointer(to=out_col_idx)
    )


@inline(.always)
def ffi_sql_batch_results_row_is_null(
    results: c_size_t,
    item_idx: c_size_t,
    col_idx: c_size_t,
    mut out_is_null: UInt8,
) -> Int32:
    return external_call["effect_sql_batch_results_row_is_null", Int32](
        results, item_idx, col_idx, Pointer(to=out_is_null)
    )


@inline(.always)
def ffi_sql_batch_results_row_get_i64(
    results: c_size_t,
    item_idx: c_size_t,
    col_idx: c_size_t,
    mut out_val: Int64,
) -> Int32:
    return external_call["effect_sql_batch_results_row_get_i64", Int32](
        results, item_idx, col_idx, Pointer(to=out_val)
    )


@inline(.always)
def ffi_sql_batch_results_row_get_f64(
    results: c_size_t,
    item_idx: c_size_t,
    col_idx: c_size_t,
    mut out_val: Float64,
) -> Int32:
    return external_call["effect_sql_batch_results_row_get_f64", Int32](
        results, item_idx, col_idx, Pointer(to=out_val)
    )


@inline(.always)
def ffi_sql_batch_results_row_get_text(
    results: c_size_t,
    item_idx: c_size_t,
    col_idx: c_size_t,
    mut out_slice: CMojoSlice,
) -> Int32:
    return external_call["effect_sql_batch_results_row_get_text", Int32](
        results, item_idx, col_idx, Pointer(to=out_slice)
    )


@inline(.always)
def ffi_sql_batch_results_row_get_blob(
    results: c_size_t,
    item_idx: c_size_t,
    col_idx: c_size_t,
    mut out_slice: CMojoSlice,
) -> Int32:
    return external_call["effect_sql_batch_results_row_get_blob", Int32](
        results, item_idx, col_idx, Pointer(to=out_slice)
    )


def ffi_sql_batch_results_destroy(results: c_size_t):
    external_call["effect_sql_batch_results_destroy", NoneType](results)


@inline(.always)
def ffi_sql_cursor_row_column_count(cursor: c_size_t) -> c_size_t:
    return external_call["effect_sql_cursor_row_column_count", c_size_t](cursor)


@inline(.always)
def ffi_sql_cursor_row_column_name(
    cursor: c_size_t, col_idx: c_size_t, mut out_slice: CMojoSlice
) -> Int32:
    return external_call["effect_sql_cursor_row_column_name", Int32](
        cursor, col_idx, Pointer(to=out_slice)
    )


@inline(.always)
def ffi_sql_cursor_row_column_index(
    cursor: c_size_t, name: CMojoSlice, mut out_col_idx: c_size_t
) -> Int32:
    var n = name
    return external_call["effect_sql_cursor_row_column_index", Int32](
        cursor, Pointer(to=n), Pointer(to=out_col_idx)
    )


@inline(.always)
def ffi_sql_cursor_row_is_null(
    cursor: c_size_t, col_idx: c_size_t, mut out_is_null: UInt8
) -> Int32:
    return external_call["effect_sql_cursor_row_is_null", Int32](
        cursor, col_idx, Pointer(to=out_is_null)
    )


@inline(.always)
def ffi_sql_cursor_row_get_i64(
    cursor: c_size_t, col_idx: c_size_t, mut out_val: Int64
) -> Int32:
    return external_call["effect_sql_cursor_row_get_i64", Int32](
        cursor, col_idx, Pointer(to=out_val)
    )


@inline(.always)
def ffi_sql_cursor_row_get_f64(
    cursor: c_size_t, col_idx: c_size_t, mut out_val: Float64
) -> Int32:
    return external_call["effect_sql_cursor_row_get_f64", Int32](
        cursor, col_idx, Pointer(to=out_val)
    )


@inline(.always)
def ffi_sql_cursor_row_get_text(
    cursor: c_size_t, col_idx: c_size_t, mut out_slice: CMojoSlice
) -> Int32:
    return external_call["effect_sql_cursor_row_get_text", Int32](
        cursor, col_idx, Pointer(to=out_slice)
    )


@inline(.always)
def ffi_sql_cursor_row_get_blob(
    cursor: c_size_t, col_idx: c_size_t, mut out_slice: CMojoSlice
) -> Int32:
    return external_call["effect_sql_cursor_row_get_blob", Int32](
        cursor, col_idx, Pointer(to=out_slice)
    )


def ffi_sql_migrator_create_with_options(
    client: c_size_t,
    journal_name: CMojoSlice,
    entries_ptr: c_size_t,
    entry_count: c_size_t,
    allow_local_maintenance: UInt8,
    mut out_status: Int32,
) -> c_size_t:
    var j = journal_name
    return external_call["effect_sql_migrator_create_with_options", c_size_t](
        client,
        Pointer(to=j),
        entries_ptr,
        entry_count,
        allow_local_maintenance,
        Pointer(to=out_status),
    )


def ffi_sql_migrator_create(
    client: c_size_t,
    journal_name: CMojoSlice,
    entries_ptr: c_size_t,
    entry_count: c_size_t,
    mut out_status: Int32,
) -> c_size_t:
    var j = journal_name
    return external_call["effect_sql_migrator_create", c_size_t](
        client,
        Pointer(to=j),
        entries_ptr,
        entry_count,
        Pointer(to=out_status),
    )


def ffi_sql_migrator_initialize_start(
    migrator: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_migrator_initialize_start", c_size_t](
        migrator, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_migrator_plan_up_start(
    migrator: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_migrator_plan_up_start", c_size_t](
        migrator, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_version_list_len(list: c_size_t) -> c_size_t:
    return external_call["effect_sql_version_list_len", c_size_t](list)


def ffi_sql_version_list_get(
    list: c_size_t, idx: c_size_t, mut out_version: Int64
) -> Int32:
    return external_call["effect_sql_version_list_get", Int32](
        list, idx, Pointer(to=out_version)
    )


def ffi_sql_version_list_destroy(list: c_size_t):
    external_call["effect_sql_version_list_destroy", NoneType](list)


def ffi_sql_migrator_up_start(
    migrator: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_migrator_up_start", c_size_t](
        migrator, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_migrator_plan_down_start(
    migrator: c_size_t,
    count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_migrator_plan_down_start", c_size_t](
        migrator, count, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_down_plan_len(plan: c_size_t) -> c_size_t:
    return external_call["effect_sql_down_plan_len", c_size_t](plan)


def ffi_sql_down_plan_version_at(
    plan: c_size_t, idx: c_size_t, mut out_version: Int64
) -> Int32:
    return external_call["effect_sql_down_plan_version_at", Int32](
        plan, idx, Pointer(to=out_version)
    )


def ffi_sql_down_plan_destroy(plan: c_size_t):
    external_call["effect_sql_down_plan_destroy", NoneType](plan)


def ffi_sql_migrator_down_plan_start(
    migrator: c_size_t,
    plan: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_migrator_down_plan_start", c_size_t](
        migrator, plan, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_migrator_down_start(
    migrator: c_size_t,
    count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_migrator_down_start", c_size_t](
        migrator, count, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_migrator_inspect_dirty_start(
    migrator: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_migrator_inspect_dirty_start", c_size_t](
        migrator, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_dirty_handle_read(
    handle: c_size_t, mut out_info: CSqlDirtyMigrationInfo
) -> Int32:
    return external_call["effect_sql_dirty_handle_read", Int32](
        handle, Pointer(to=out_info)
    )


def ffi_sql_dirty_handle_destroy(handle: c_size_t):
    external_call["effect_sql_dirty_handle_destroy", NoneType](handle)


def ffi_sql_migrator_inspect_dirty_blocking(
    migrator: c_size_t, mut out_info: CSqlDirtyMigrationInfo
) -> Int32:
    return external_call["effect_sql_migrator_inspect_dirty_blocking", Int32](
        migrator, Pointer(to=out_info)
    )


def ffi_sql_migrator_recover_start(
    migrator: c_size_t,
    decision_code: UInt8,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_migrator_recover_start", c_size_t](
        migrator, decision_code, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_migrator_recover_begin_start(
    migrator: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_migrator_recover_begin_start", c_size_t](
        migrator, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_recovery_dirty_info(
    session: c_size_t, mut out_info: CSqlDirtyMigrationInfo
) -> Int32:
    return external_call["effect_sql_recovery_dirty_info", Int32](
        session, Pointer(to=out_info)
    )


def ffi_sql_recovery_query_rows_start(
    session: c_size_t,
    sql: CMojoSlice,
    params_ptr: c_size_t,
    param_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var s = sql
    return external_call["effect_sql_recovery_query_rows_start", c_size_t](
        session,
        Pointer(to=s),
        params_ptr,
        param_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_sql_recovery_scalar_i64_start(
    session: c_size_t,
    sql: CMojoSlice,
    params_ptr: c_size_t,
    param_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var s = sql
    return external_call["effect_sql_recovery_scalar_i64_start", c_size_t](
        session,
        Pointer(to=s),
        params_ptr,
        param_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_sql_recovery_execute_start(
    session: c_size_t,
    sql: CMojoSlice,
    params_ptr: c_size_t,
    param_count: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var s = sql
    return external_call["effect_sql_recovery_execute_start", c_size_t](
        session,
        Pointer(to=s),
        params_ptr,
        param_count,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_sql_recovery_settle_start(
    session: c_size_t,
    decision_code: UInt8,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_recovery_settle_start", c_size_t](
        session, decision_code, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_recovery_destroy(session: c_size_t):
    external_call["effect_sql_recovery_destroy", NoneType](session)


def ffi_sql_verify_catalog_start(
    client: c_size_t,
    journal_name: CMojoSlice,
    entries_ptr: c_size_t,
    entry_count: c_size_t,
    queries_ptr: c_size_t,
    query_count: c_size_t,
    verify_reversibility: UInt8,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var j = journal_name
    return external_call["effect_sql_verify_catalog_start", c_size_t](
        client,
        Pointer(to=j),
        entries_ptr,
        entry_count,
        queries_ptr,
        query_count,
        verify_reversibility,
        wake_ctx,
        wake_fn,
        Pointer(to=out_status),
    )


def ffi_sql_verify_summary_read(
    summary: c_size_t, mut out_summary: CSqlVerificationSummary
) -> Int32:
    return external_call["effect_sql_verify_summary_read", Int32](
        summary, Pointer(to=out_summary)
    )


def ffi_sql_verify_summary_destroy(summary: c_size_t):
    external_call["effect_sql_verify_summary_destroy", NoneType](summary)


def ffi_sql_migrator_destroy(migrator: c_size_t):
    external_call["effect_sql_migrator_destroy", NoneType](migrator)


def ffi_sql_sync_push_start(
    client: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_sync_push_start", c_size_t](
        client, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_sync_pull_start(
    client: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_sync_pull_start", c_size_t](
        client, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_sync_checkpoint_start(
    client: c_size_t,
    wake_ctx: c_size_t,
    wake_fn: CMojoWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["effect_sql_sync_checkpoint_start", c_size_t](
        client, wake_ctx, wake_fn, Pointer(to=out_status)
    )


def ffi_sql_sync_stats_blocking(
    client: c_size_t, mut out_stats: CSqlSyncStats
) -> Int32:
    return external_call["effect_sql_sync_stats_blocking", Int32](
        client, Pointer(to=out_stats)
    )


def ffi_sql_execute_blocking(
    client: c_size_t,
    session_opt: c_size_t,
    sql: CMojoSlice,
    params_ptr: c_size_t,
    param_count: c_size_t,
    mut out_affected: UInt64,
) -> Int32:
    var s = sql
    return external_call["effect_sql_execute_blocking", Int32](
        client,
        session_opt,
        Pointer(to=s),
        params_ptr,
        param_count,
        Pointer(to=out_affected),
    )


def ffi_sql_scalar_i64_blocking(
    client: c_size_t,
    session_opt: c_size_t,
    sql: CMojoSlice,
    params_ptr: c_size_t,
    param_count: c_size_t,
    mut out_val: Int64,
) -> Int32:
    var s = sql
    return external_call["effect_sql_scalar_i64_blocking", Int32](
        client,
        session_opt,
        Pointer(to=s),
        params_ptr,
        param_count,
        Pointer(to=out_val),
    )


def ffi_sql_query_rows_blocking(
    client: c_size_t,
    session_opt: c_size_t,
    sql: CMojoSlice,
    params_ptr: c_size_t,
    param_count: c_size_t,
    mut out_status: Int32,
) -> c_size_t:
    var s = sql
    return external_call["effect_sql_query_rows_blocking", c_size_t](
        client,
        session_opt,
        Pointer(to=s),
        params_ptr,
        param_count,
        Pointer(to=out_status),
    )
