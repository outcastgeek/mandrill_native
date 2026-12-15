#ifndef EFFECT_SQL_BRIDGE_H
#define EFFECT_SQL_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Shared zero-HTTP Mojo <-> Rust Effect C-ABI primitives (mojo_effect_bridge) */
typedef struct MojoSlice {
    const uint8_t* data;
    size_t len;
} MojoSlice;

typedef uint8_t* (*MojoAllocFn)(void* ctx, size_t size, size_t align, int32_t* out_err);
typedef void (*MojoDeallocFn)(void* ctx, uint8_t* ptr, size_t size, size_t align);
typedef void (*MojoDropCtxFn)(void* ctx);
typedef void (*MojoWakeFn)(void* ctx);

typedef struct MojoAllocatorVTable {
    void* ctx;
    MojoAllocFn allocate;
    MojoDeallocFn deallocate;
    MojoDropCtxFn drop_ctx;
} MojoAllocatorVTable;

typedef struct MojoRegionUsage {
    size_t capacity_bytes;
    size_t active_bytes;
    size_t peak_bytes;
    size_t refusals;
} MojoRegionUsage;

typedef struct MojoTokioConfig {
    uint32_t worker_threads;
    uint32_t max_blocking_threads;
    uint32_t task_admission_limit;
    uint32_t blocking_admission_limit;
    uint32_t prepared_timers;
    uint8_t install_os_signal_cancel;
    uint8_t pad[3];
    uint32_t diag_entries;
    uint32_t diag_messages;
    uint32_t diag_bytes_per_message;
    uint32_t diag_snapshots;
} MojoTokioConfig;

typedef int32_t (*SqlDriverPollFn)(void* driver);
typedef void (*SqlDriverCancelFn)(void* driver);
typedef void (*SqlDriverDestroyFn)(void* driver);
typedef void (*SqlDriverInstallWakerFn)(void* driver, void* wake_ctx, MojoWakeFn wake_fn);

/* SQL bridge status codes matching `SqlStatus` in `rust/src/abi.rs` */
typedef enum SqlStatus {
    SQL_OK = 0,
    SQL_PENDING = 1,
    SQL_ERR_INVALID = 2,
    SQL_ERR_MEMORY_NO_SLOT = 3,
    SQL_ERR_MEMORY_TOO_LARGE = 4,
    SQL_ERR_MEMORY_BUDGET = 5,
    SQL_ERR_MEMORY_CLOSED = 6,
    SQL_ERR_MEMORY_BUSY = 7,
    SQL_ERR_ROW_ABSENT = 8,
    SQL_ERR_CONSTRAINT = 9,
    SQL_ERR_PROVIDER = 10,
    SQL_ERR_DECODE = 11,
    SQL_ERR_COMMIT_OUTCOME_UNKNOWN = 12,
    SQL_ERR_REPLICA_NOT_AUTHORITATIVE = 13,
    SQL_ERR_MAINTENANCE_REQUIRED = 14,
    SQL_ERR_INACTIVE_SESSION = 15,
    SQL_ERR_CONSUMED = 16,
    SQL_ERR_ROW_LIMIT = 17,
    SQL_ERR_MIGRATION = 18,
    SQL_ERR_CLEANUP = 19,
    SQL_ERR_IDENTIFIER = 20,
    SQL_ERR_BINDING = 21,
    SQL_ERR_CONFIG = 22,
    SQL_ERR_NATIVE_MEMORY_UNACKNOWLEDGED = 23,
    SQL_ERR_PREPARED_ROW_NO_SLOT = 24,
    SQL_ERR_PREPARED_ROW_CAPACITY = 25,
    SQL_ERR_UNSUPPORTED_FEATURE = 26,
    SQL_ERR_CANCELLED = 27,
    SQL_ERR_DEFECT = 28
} SqlStatus;

/* Parameter kind discriminants */
#define SQL_PARAM_NULL    ((uint8_t)0)
#define SQL_PARAM_INT64   ((uint8_t)1)
#define SQL_PARAM_FLOAT64 ((uint8_t)2)
#define SQL_PARAM_TEXT    ((uint8_t)3)
#define SQL_PARAM_BLOB    ((uint8_t)4)

/* Migration direction & recovery discriminants */
#define SQL_MIGRATION_DIR_NONE ((uint8_t)0)
#define SQL_MIGRATION_DIR_UP   ((uint8_t)1)
#define SQL_MIGRATION_DIR_DOWN ((uint8_t)2)

#define SQL_RECOVERY_STEP_APPLIED     ((uint8_t)1)
#define SQL_RECOVERY_STEP_NOT_APPLIED ((uint8_t)2)

typedef struct SqlCapacities {
    uint32_t max_connections;
    uint32_t sessions;
    uint32_t frames_per_session;
    uint32_t row_lanes;
    uint32_t rows_per_lane;
    uint32_t max_columns_per_row;
    uint32_t bytes_per_row;
    uint32_t column_name_bytes;
    uint32_t column_type_bytes;
    uint32_t prepared_statements;
    uint32_t statement_sql_bytes;
    uint32_t statement_bindings;
    uint32_t statement_binding_bytes;
    uint32_t prepared_batches;
    uint32_t statements_per_batch;
    uint32_t result_outputs;
    uint32_t rows_per_output;
    uint32_t cleanup_buffers;
    uint32_t cleanup_retained_entries;
    uint32_t panic_slots;
    uint32_t panic_bytes_per_message;
    uint32_t recipe_frames;
} SqlCapacities;

typedef struct SqlDemand {
    size_t min_total_bytes;
    size_t required_alignment;
    size_t min_meta_bytes;
    size_t min_sessions_bytes;
    size_t min_row_lanes_bytes;
    size_t min_statements_bytes;
    size_t min_batches_bytes;
    size_t min_rows_bytes;
    size_t min_cleanup_bytes;
} SqlDemand;

typedef struct SqlSegmentBudget {
    size_t total_segment_bytes;
    size_t alignment;
    size_t meta_bytes;
    size_t sessions_bytes;
    size_t row_lanes_bytes;
    size_t statements_bytes;
    size_t batches_bytes;
    size_t rows_bytes;
    size_t cleanup_bytes;
} SqlSegmentBudget;

typedef struct SqlMemoryReport {
    size_t committed_bytes;
    size_t root_control_bytes;
    size_t partition_storage_bytes;
    MojoRegionUsage meta;
    MojoRegionUsage sessions;
    MojoRegionUsage row_lanes;
    MojoRegionUsage statements;
    MojoRegionUsage batches;
    MojoRegionUsage rows;
    MojoRegionUsage cleanup;
} SqlMemoryReport;

typedef struct SqlConnectOptions {
    MojoSlice url_or_path;
    MojoSlice sync_remote_url;
    MojoSlice sync_auth_token;
    uint32_t statement_cache_capacity;
    uint32_t busy_timeout_ms;
    uint8_t foreign_keys;
    uint8_t create_if_missing;
    uint8_t read_only;
    uint8_t experimental_fts;
    uint8_t acknowledge_native_turso_memory;
    uint8_t in_memory;
    uint8_t pad[2];
} SqlConnectOptions;

typedef struct SqlParam {
    uint8_t kind;
    uint8_t pad[7];
    int64_t i64_val;
    double f64_val;
    MojoSlice bytes;
} SqlParam;

typedef struct SqlBatchStatement {
    MojoSlice sql;
    const SqlParam* params;
    size_t param_count;
} SqlBatchStatement;

typedef struct SqlMigrationEntry {
    int64_t version;
    uint8_t no_tx;
    uint8_t pad[7];
    MojoSlice name;
    MojoSlice up_sql;
    MojoSlice down_sql;
} SqlMigrationEntry;

typedef struct SqlDirtyMigrationInfo {
    int64_t version;
    uint8_t present;
    uint8_t direction;
    uint8_t pad[6];
    size_t name_len;
    size_t checksum_len;
    uint8_t name_buf[128];
    uint8_t checksum_buf[48];
} SqlDirtyMigrationInfo;

typedef struct SqlSyncStats {
    int64_t cdc_operations;
    uint64_t main_wal_bytes;
    uint64_t revert_wal_bytes;
    int64_t last_pull_unix_seconds;
    int64_t last_push_unix_seconds;
    size_t network_sent_bytes;
    size_t network_received_bytes;
    uint8_t has_last_pull;
    uint8_t has_last_push;
    uint8_t pad[6];
} SqlSyncStats;

typedef struct SqlOpOutcome {
    int32_t status;
    uint8_t migration_phase;
    uint8_t outcome_uncertain;
    uint8_t bool_val;
    uint8_t has_migration_version;
    uint64_t u64_val;
    int64_t i64_val;
    void* handle;
} SqlOpOutcome;

/* Opaque bridge handles */
typedef struct StandaloneTokioRuntime StandaloneTokioRuntime;
typedef struct SharedTokioHandle SharedTokioHandle;
typedef struct SqlBridgeClient SqlBridgeClient;
typedef struct SqlSessionHandle SqlSessionHandle;
typedef struct SqlRowSet SqlRowSet;
typedef struct SqlCursorHandle SqlCursorHandle;
typedef struct SqlAsyncOp SqlAsyncOp;
typedef struct SqlMigratorHandle SqlMigratorHandle;

/* Shared standalone Tokio runtime (from mojo_effect_bridge) */
StandaloneTokioRuntime* mojo_bridge_tokio_create(
    const MojoAllocatorVTable* vtable,
    size_t segment_bytes,
    size_t alignment,
    const MojoTokioConfig* config,
    int32_t* out_status
);
SharedTokioHandle* mojo_bridge_tokio_shared_handle(const StandaloneTokioRuntime* rt);
void mojo_bridge_shared_tokio_destroy(SharedTokioHandle* handle);
void mojo_bridge_tokio_destroy(StandaloneTokioRuntime* rt);

/* Demand & memory report */
int32_t effect_sql_query_demand(const SqlCapacities* capacities, SqlDemand* out_demand);
int32_t effect_sql_memory_report(const SqlBridgeClient* client, SqlMemoryReport* out_report);

/* Client lifecycle & shared SqlKernel accessors */
SqlBridgeClient* effect_sql_client_open(
    const MojoAllocatorVTable* vtable,
    const SharedTokioHandle* shared_tokio,
    const SqlCapacities* capacities,
    const SqlSegmentBudget* budget,
    const SqlConnectOptions* options,
    int32_t* out_status
);
void effect_sql_client_close(SqlBridgeClient* client);
void effect_sql_client_destroy(SqlBridgeClient* client);
const void* effect_sql_client_kernel_ptr(const SqlBridgeClient* client);
const void* effect_sql_client_ptr(const SqlBridgeClient* client);
uint8_t effect_sql_client_is_sync_replica(const SqlBridgeClient* client);

/* Outer 0%-CPU Mojo Effect runner */
int32_t effect_sql_run_mojo_effect_blocking(
    const SharedTokioHandle* shared_tokio,
    void* mojo_driver,
    SqlDriverPollFn poll_fn,
    SqlDriverCancelFn cancel_fn,
    SqlDriverDestroyFn destroy_fn,
    SqlDriverInstallWakerFn install_waker_fn
);

/* Async op lifecycle */
int32_t effect_sql_op_poll(SqlAsyncOp* op, SqlOpOutcome* out_outcome);
void effect_sql_op_cancel(SqlAsyncOp* op);
void effect_sql_op_destroy(SqlAsyncOp* op);

/* Non-blocking async SQL operations */
SqlAsyncOp* effect_sql_execute_start(
    const SqlBridgeClient* client,
    const SqlSessionHandle* session_opt,
    const MojoSlice* sql,
    const SqlParam* params,
    size_t param_count,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_scalar_i64_start(
    const SqlBridgeClient* client,
    const SqlSessionHandle* session_opt,
    const MojoSlice* sql,
    const SqlParam* params,
    size_t param_count,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_query_rows_start(
    const SqlBridgeClient* client,
    const SqlSessionHandle* session_opt,
    const MojoSlice* sql,
    const SqlParam* params,
    size_t param_count,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_batch_start(
    const SqlBridgeClient* client,
    const SqlSessionHandle* session_opt,
    const SqlBatchStatement* stmts,
    size_t stmt_count,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);

/* Incremental streaming cursor */
SqlAsyncOp* effect_sql_cursor_open_start(
    const SqlBridgeClient* client,
    const SqlSessionHandle* session_opt,
    const MojoSlice* sql,
    const SqlParam* params,
    size_t param_count,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_cursor_next_start(
    const SqlCursorHandle* cursor,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_cursor_close_start(
    const SqlCursorHandle* cursor,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
void effect_sql_cursor_destroy(SqlCursorHandle* cursor);

/* Session, BEGIN IMMEDIATE transaction & nested savepoint operations */
SqlAsyncOp* effect_sql_session_open_start(
    const SqlBridgeClient* client,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_session_close_start(
    const SqlSessionHandle* session,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
void effect_sql_session_destroy(SqlSessionHandle* session);
SqlAsyncOp* effect_sql_tx_begin_start(
    const SqlSessionHandle* session,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_tx_commit_start(
    const SqlSessionHandle* tx,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_tx_rollback_start(
    const SqlSessionHandle* tx,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_savepoint_begin_start(
    const SqlSessionHandle* parent,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_savepoint_release_start(
    const SqlSessionHandle* sp,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_savepoint_rollback_to_start(
    const SqlSessionHandle* sp,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);

/* Zero-copy borrowed row accessors (SqlRowSet) */
size_t effect_sql_rows_len(const SqlRowSet* rows);
size_t effect_sql_rows_column_count(const SqlRowSet* rows, size_t row_idx);
int32_t effect_sql_rows_column_name(
    const SqlRowSet* rows, size_t row_idx, size_t col_idx, MojoSlice* out_slice
);
int32_t effect_sql_rows_column_index(
    const SqlRowSet* rows, size_t row_idx, const MojoSlice* name, size_t* out_col_idx
);
int32_t effect_sql_rows_is_null(
    const SqlRowSet* rows, size_t row_idx, size_t col_idx, uint8_t* out_is_null
);
int32_t effect_sql_rows_get_i64(
    const SqlRowSet* rows, size_t row_idx, size_t col_idx, int64_t* out_val
);
int32_t effect_sql_rows_get_f64(
    const SqlRowSet* rows, size_t row_idx, size_t col_idx, double* out_val
);
int32_t effect_sql_rows_get_text(
    const SqlRowSet* rows, size_t row_idx, size_t col_idx, MojoSlice* out_slice
);
int32_t effect_sql_rows_get_blob(
    const SqlRowSet* rows, size_t row_idx, size_t col_idx, MojoSlice* out_slice
);
void effect_sql_rows_destroy(SqlRowSet* rows);

/* Zero-copy borrowed row accessors (SqlCursorHandle current row) */
size_t effect_sql_cursor_row_column_count(const SqlCursorHandle* cursor);
int32_t effect_sql_cursor_row_column_name(
    const SqlCursorHandle* cursor, size_t col_idx, MojoSlice* out_slice
);
int32_t effect_sql_cursor_row_is_null(
    const SqlCursorHandle* cursor, size_t col_idx, uint8_t* out_is_null
);
int32_t effect_sql_cursor_row_get_i64(
    const SqlCursorHandle* cursor, size_t col_idx, int64_t* out_val
);
int32_t effect_sql_cursor_row_get_f64(
    const SqlCursorHandle* cursor, size_t col_idx, double* out_val
);
int32_t effect_sql_cursor_row_get_text(
    const SqlCursorHandle* cursor, size_t col_idx, MojoSlice* out_slice
);
int32_t effect_sql_cursor_row_get_blob(
    const SqlCursorHandle* cursor, size_t col_idx, MojoSlice* out_slice
);

/* SqlMigrator */
SqlMigratorHandle* effect_sql_migrator_create(
    const SqlBridgeClient* client,
    const MojoSlice* journal_name,
    const SqlMigrationEntry* entries,
    size_t entry_count,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_migrator_up_start(
    const SqlMigratorHandle* migrator,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_migrator_down_start(
    const SqlMigratorHandle* migrator,
    size_t count,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
int32_t effect_sql_migrator_inspect_dirty_blocking(
    const SqlMigratorHandle* migrator,
    SqlDirtyMigrationInfo* out_info
);
SqlAsyncOp* effect_sql_migrator_recover_start(
    const SqlMigratorHandle* migrator,
    uint8_t decision_code,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
void effect_sql_migrator_destroy(SqlMigratorHandle* migrator);

/* Turso sync */
SqlAsyncOp* effect_sql_sync_push_start(
    const SqlBridgeClient* client,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_sync_pull_start(
    const SqlBridgeClient* client,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
SqlAsyncOp* effect_sql_sync_checkpoint_start(
    const SqlBridgeClient* client,
    void* mojo_wake_ctx,
    MojoWakeFn mojo_wake_fn,
    int32_t* out_status
);
int32_t effect_sql_sync_stats_blocking(
    const SqlBridgeClient* client,
    SqlSyncStats* out_stats
);

/* Synchronous blocking convenience helpers */
int32_t effect_sql_execute_blocking(
    const SqlBridgeClient* client,
    const SqlSessionHandle* session_opt,
    const MojoSlice* sql,
    const SqlParam* params,
    size_t param_count,
    uint64_t* out_affected
);
int32_t effect_sql_scalar_i64_blocking(
    const SqlBridgeClient* client,
    const SqlSessionHandle* session_opt,
    const MojoSlice* sql,
    const SqlParam* params,
    size_t param_count,
    int64_t* out_val
);
SqlRowSet* effect_sql_query_rows_blocking(
    const SqlBridgeClient* client,
    const SqlSessionHandle* session_opt,
    const MojoSlice* sql,
    const SqlParam* params,
    size_t param_count,
    int32_t* out_status
);

#ifdef __cplusplus
}
#endif

#endif /* EFFECT_SQL_BRIDGE_H */
