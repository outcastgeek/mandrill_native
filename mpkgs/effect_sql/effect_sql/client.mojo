"""SQL client, linear session/transaction/savepoint/down-plan/recovery handles, streaming cursor,
redacted observer, runtime verifier, scoped Effect combinators, and full `SqlMigrator`.

Every asynchronous operation returns a lazy `Effect[A, SqlError, R]` driven on the
injected `SharedTokioRuntime` via `PendingOperation` + `ReturnWaker` + `MojoWakeSlot`
(0% idle CPU, zero duplicate Tokio thread pools, zero `Mutex`).
"""

from std.collections import Array
from std.ffi import c_size_t
from effect import (
    Defect,
    Effect,
    EffectConstruction,
    FailureReason,
    HasMemory,
    LibraryDefect,
    MemoryError,
    Outcome,
    PendingOperation,
    PreparedMemory,
    PreparedValues,
    PrimaryOutcome,
    Refusal,
    RegionAllocation,
    RegionAllocator,
    RegionalText,
    RunContext,
    SharedSlot,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.ffi_bridge import MojoWakeBox, wake_mojo_from_rust
from effect.scope.finalization import ensuring_with_storage
from .config import (
    RecoveryDecision,
    SqlCapacities,
    SqlConnectOptions,
    SqlOperationKind,
    SqlSegmentBudget,
    SqlTransactionMode,
)
from .errors import SqlError
from .ffi import (
    CMojoAllocatorVTable,
    CMojoDropCtxFn,
    CMojoSlice,
    CSqlBatchStatement,
    CSqlCapacities,
    CSqlCompletionRecord,
    CSqlConnectOptions,
    CSqlDirtyMigrationInfo,
    CSqlMemoryReport,
    CSqlMigrationEntry,
    CSqlObserverCallbacks,
    CSqlObserverCompletedFn,
    CSqlOpOutcome,
    CSqlParam,
    CSqlSegmentBudget,
    CSqlSyncStats,
    CSqlVerificationQueryEntry,
    CSqlVerificationSummary,
    DIRTY_MIGRATION_CHECKSUM_BUF_LEN,
    DIRTY_MIGRATION_NAME_BUF_LEN,
    SQL_ERR_DEFECT,
    SQL_ERR_MEMORY_TOO_LARGE,
    SQL_OK,
    SQL_PENDING,
    ffi_sql_batch_results_start,
    ffi_sql_batch_start,
    ffi_sql_client_close,
    ffi_sql_client_destroy,
    ffi_sql_client_is_sync_replica,
    ffi_sql_client_kernel_ptr,
    ffi_sql_client_open,
    ffi_sql_client_ptr,
    ffi_sql_cursor_close_start,
    ffi_sql_cursor_destroy,
    ffi_sql_cursor_next_start,
    ffi_sql_cursor_open_start,
    ffi_sql_dirty_handle_destroy,
    ffi_sql_dirty_handle_read,
    ffi_sql_down_plan_destroy,
    ffi_sql_down_plan_len,
    ffi_sql_down_plan_version_at,
    ffi_sql_execute_blocking,
    ffi_sql_execute_start,
    ffi_sql_first_row_start,
    ffi_sql_memory_report,
    ffi_sql_migrator_create_with_options,
    ffi_sql_migrator_destroy,
    ffi_sql_migrator_down_plan_start,
    ffi_sql_migrator_down_start,
    ffi_sql_migrator_initialize_start,
    ffi_sql_migrator_inspect_dirty_blocking,
    ffi_sql_migrator_inspect_dirty_start,
    ffi_sql_migrator_plan_down_start,
    ffi_sql_migrator_plan_up_start,
    ffi_sql_migrator_recover_begin_start,
    ffi_sql_migrator_recover_start,
    ffi_sql_migrator_up_start,
    ffi_sql_op_cancel,
    ffi_sql_op_destroy,
    ffi_sql_op_poll,
    ffi_sql_query_rows_blocking,
    ffi_sql_query_rows_start,
    ffi_sql_recovery_destroy,
    ffi_sql_recovery_dirty_info,
    ffi_sql_recovery_execute_start,
    ffi_sql_recovery_query_rows_start,
    ffi_sql_recovery_scalar_i64_start,
    ffi_sql_recovery_settle_start,
    ffi_sql_savepoint_begin_start,
    ffi_sql_savepoint_release_start,
    ffi_sql_savepoint_rollback_to_start,
    ffi_sql_scalar_f64_start,
    ffi_sql_scalar_i64_blocking,
    ffi_sql_scalar_i64_start,
    ffi_sql_session_close_start,
    ffi_sql_session_destroy,
    ffi_sql_session_open_start,
    ffi_sql_set_observer,
    ffi_sql_sync_checkpoint_start,
    ffi_sql_sync_pull_start,
    ffi_sql_sync_push_start,
    ffi_sql_sync_stats_blocking,
    ffi_sql_tx_begin_with_mode_start,
    ffi_sql_tx_commit_start,
    ffi_sql_tx_rollback_start,
    ffi_sql_verify_catalog_start,
    ffi_sql_verify_summary_destroy,
    ffi_sql_verify_summary_read,
    ffi_sql_version_list_destroy,
    ffi_sql_version_list_get,
    ffi_sql_version_list_len,
)
from .memory import (
    SqlMemorySnapshot,
    export_sql_region_allocator,
    pin_in_memory,
    pinned_ptr,
    unpin_and_drop,
)
from .row import (
    BorrowedCursorRow,
    RowDecoder,
    SqlBatchResultSet,
    SqlRowSet,
)
from .runtime import SharedTokioRuntime
from .statement import MigrationStep, OneShotStatement, SqlBatch


# ---------------------------------------------------------------------------
# Internal async op discriminants & unified PendingOperation
# ---------------------------------------------------------------------------

comptime _OP_EXECUTE = UInt8(1)
comptime _OP_SCALAR_I64 = UInt8(2)
comptime _OP_SCALAR_F64 = UInt8(3)
comptime _OP_FIRST_ROW = UInt8(4)
comptime _OP_QUERY_ROWS = UInt8(5)
comptime _OP_BATCH = UInt8(6)
comptime _OP_BATCH_RESULTS = UInt8(7)
comptime _OP_CURSOR_OPEN = UInt8(8)
comptime _OP_CURSOR_NEXT = UInt8(9)
comptime _OP_CURSOR_CLOSE = UInt8(10)
comptime _OP_SESSION_OPEN = UInt8(11)
comptime _OP_SESSION_CLOSE = UInt8(12)
comptime _OP_TX_BEGIN_MODE = UInt8(13)
comptime _OP_TX_COMMIT = UInt8(14)
comptime _OP_TX_ROLLBACK = UInt8(15)
comptime _OP_SP_BEGIN = UInt8(16)
comptime _OP_SP_RELEASE = UInt8(17)
comptime _OP_SP_ROLLBACK_TO = UInt8(18)
comptime _OP_MIGRATE_INIT = UInt8(19)
comptime _OP_MIGRATE_PLAN_UP = UInt8(20)
comptime _OP_MIGRATE_UP = UInt8(21)
comptime _OP_MIGRATE_PLAN_DOWN = UInt8(22)
comptime _OP_MIGRATE_DOWN_PLAN = UInt8(23)
comptime _OP_MIGRATE_DOWN = UInt8(24)
comptime _OP_MIGRATE_INSPECT_DIRTY = UInt8(25)
comptime _OP_MIGRATE_RECOVER = UInt8(26)
comptime _OP_MIGRATE_RECOVER_BEGIN = UInt8(27)
comptime _OP_RECOVERY_QUERY_ROWS = UInt8(28)
comptime _OP_RECOVERY_SCALAR_I64 = UInt8(29)
comptime _OP_RECOVERY_EXECUTE = UInt8(30)
comptime _OP_RECOVERY_SETTLE = UInt8(31)
comptime _OP_SYNC_PUSH = UInt8(32)
comptime _OP_SYNC_PULL = UInt8(33)
comptime _OP_SYNC_CHECKPOINT = UInt8(34)
comptime _OP_VERIFY_CATALOG = UInt8(35)


def _outcome_error(outcome: CSqlOpOutcome) -> SqlError:
    return SqlError.from_outcome_fields(
        outcome.status,
        outcome.migration_phase,
        outcome.outcome_uncertain != UInt8(0),
        outcome.has_migration_version != UInt8(0),
        outcome.i64_val,
    )


def _noop_drop_ctx(_ctx: c_size_t) abi(.c):
    pass


def _start_batch_ffi(
    control_mem: PreparedMemory,
    client_handle: c_size_t,
    session_opt: c_size_t,
    batch: SqlBatch,
    with_results: Bool,
    wake_ctx: c_size_t,
    mut out_status: Int32,
) -> c_size_t:
    var n = len(batch._statements)
    var total_params = 0
    for i in range(n):
        total_params += batch._statements[i].param_count()
    var flat_params: PreparedValues[CSqlParam]
    var c_stmts: PreparedValues[CSqlBatchStatement]
    try:
        flat_params = PreparedValues[CSqlParam](control_mem, total_params)
        c_stmts = PreparedValues[CSqlBatchStatement](control_mem, n)
        for i in range(n):
            var p_cnt = batch._statements[i].param_count()
            for j in range(p_cnt):
                flat_params.append(batch._statements[i].param_c_at(j))
        var param_offset = 0
        for i in range(n):
            var p_len = batch._statements[i].param_count()
            var p_ptr = c_size_t(0)
            if p_len > 0:
                p_ptr = c_size_t(
                    Int(
                        flat_params.as_span()
                        .unsafe_ptr()
                        .unsafe_offset(param_offset)
                    )
                )
                param_offset += p_len
            c_stmts.append(
                CSqlBatchStatement(
                    batch._statements[i].sql_slice(), p_ptr, c_size_t(p_len)
                )
            )
    except err:
        out_status = SqlError.from_memory(err).code
        return c_size_t(0)
    var stmts_ptr = c_size_t(0)
    if n > 0:
        stmts_ptr = c_size_t(Int(c_stmts.as_span().unsafe_ptr()))
    var op_h: c_size_t
    if with_results:
        op_h = ffi_sql_batch_results_start(
            client_handle,
            session_opt,
            stmts_ptr,
            c_size_t(n),
            wake_ctx,
            wake_mojo_from_rust,
            out_status,
        )
    else:
        op_h = ffi_sql_batch_start(
            client_handle,
            session_opt,
            stmts_ptr,
            c_size_t(n),
            wake_ctx,
            wake_mojo_from_rust,
            out_status,
        )
    _ = c_stmts^
    _ = flat_params^
    return op_h


# ---------------------------------------------------------------------------
# Redacted Telemetry Observer & Verification Types
# ---------------------------------------------------------------------------


@fieldwise_init
struct SqlCompletion(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Redacted SQL completion metadata delivered to `SqlObserver` (ZERO SQL text or params)."""

    var operation: SqlOperationKind
    var succeeded: Bool
    var defected: Bool
    var interrupted: Bool
    var cleanup_failed: Bool
    var duration_nanos: UInt64
    var result_count: Optional[UInt64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CSqlCompletionRecord) -> Self:
        var cnt: Optional[UInt64] = None
        if raw.has_result_count != UInt8(0):
            cnt = raw.result_count
        return Self(
            SqlOperationKind.from_wire(raw.operation),
            raw.succeeded != UInt8(0),
            raw.defected != UInt8(0),
            raw.interrupted != UInt8(0),
            raw.cleanup_failed != UInt8(0),
            raw.duration_nanos,
            cnt,
        )


struct SqlVerificationQuery(Copyable, Movable, UnsafeAuditedCapture):
    """Named SQL query entry verified by runtime `SqlClient.verify_catalog_and_queries`."""

    var name: String
    var sql: String
    var expected_params: Int64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var name: String,
        var sql: String,
        expected_params: Int64 = Int64(-1),
    ):
        self.name = name^
        self.sql = sql^
        self.expected_params = expected_params

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.sql = copy.sql.copy()
        self.expected_params = copy.expected_params

    @staticmethod
    def static_query(
        name: StaticString,
        sql: StaticString,
        expected_params: Int64 = Int64(-1),
    ) -> Self:
        return Self(String(name), String(sql), expected_params)


@fieldwise_init
struct SqlVerificationReport(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Summary returned by runtime `SqlClient.verify_catalog_and_queries`."""

    var migrations_applied: Int
    var queries_verified: Int
    var reversibility_verified: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CSqlVerificationSummary) -> Self:
        return Self(
            Int(raw.migrations_applied),
            Int(raw.queries_verified),
            raw.reversibility_verified != UInt8(0),
        )


struct _VerifyPayload(Movable, UnsafeAuditedCapture):
    var journal_name: String
    var steps: List[MigrationStep]
    var queries: List[SqlVerificationQuery]
    var verify_reversibility: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var journal_name: String,
        var steps: List[MigrationStep],
        var queries: List[SqlVerificationQuery],
        verify_reversibility: Bool,
    ):
        self.journal_name = journal_name^
        self.steps = steps^
        self.queries = queries^
        self.verify_reversibility = verify_reversibility


def _start_verify_catalog_ffi(
    control_mem: PreparedMemory,
    client_handle: c_size_t,
    payload: _VerifyPayload,
    wake_ctx: c_size_t,
    mut out_status: Int32,
) -> c_size_t:
    var n_steps = len(payload.steps)
    var n_queries = len(payload.queries)
    var c_entries: PreparedValues[CSqlMigrationEntry]
    var c_queries: PreparedValues[CSqlVerificationQueryEntry]
    try:
        c_entries = PreparedValues[CSqlMigrationEntry](control_mem, n_steps)
        c_queries = PreparedValues[CSqlVerificationQueryEntry](
            control_mem, n_queries
        )
        for i in range(n_steps):
            c_entries.append(
                CSqlMigrationEntry(
                    payload.steps[i].version,
                    UInt8(1) if payload.steps[i].no_tx else UInt8(0),
                    0,
                    0,
                    0,
                    0,
                    0,
                    0,
                    0,
                    CMojoSlice.from_span(payload.steps[i].name.as_bytes()),
                    CMojoSlice.from_span(payload.steps[i].up_sql.as_bytes()),
                    CMojoSlice.from_span(payload.steps[i].down_sql.as_bytes()),
                )
            )
        for i in range(n_queries):
            c_queries.append(
                CSqlVerificationQueryEntry(
                    CMojoSlice.from_span(payload.queries[i].name.as_bytes()),
                    CMojoSlice.from_span(payload.queries[i].sql.as_bytes()),
                    payload.queries[i].expected_params,
                )
            )
    except err:
        out_status = SqlError.from_memory(err).code
        return c_size_t(0)
    var entries_ptr = c_size_t(0)
    if n_steps > 0:
        entries_ptr = c_size_t(Int(c_entries.as_span().unsafe_ptr()))
    var queries_ptr = c_size_t(0)
    if n_queries > 0:
        queries_ptr = c_size_t(Int(c_queries.as_span().unsafe_ptr()))
    var op_h = ffi_sql_verify_catalog_start(
        client_handle,
        CMojoSlice.from_span(payload.journal_name.as_bytes()),
        entries_ptr,
        c_size_t(n_steps),
        queries_ptr,
        c_size_t(n_queries),
        UInt8(1) if payload.verify_reversibility else UInt8(0),
        wake_ctx,
        wake_mojo_from_rust,
        out_status,
    )
    _ = c_queries^
    _ = c_entries^
    return op_h


# ---------------------------------------------------------------------------
# Unified PendingOperation Capture & State Machine
# ---------------------------------------------------------------------------


struct _SqlOpCapture(Movable, UnsafeAuditedCapture):
    """Unified capture state for lazy `Effect[A, SqlError, R]` SQL operations."""

    var kind: UInt8
    var client_handle: c_size_t
    var aux_handle: c_size_t
    var arg_u64: UInt64
    var arg_u8: UInt8
    var one_shot: Bool
    var owns_session_handle: Bool
    var owns_cursor_handle: Bool
    var owns_down_plan_handle: Bool
    var owns_recovery_handle: Bool
    var client_keepalive: Optional[SqlClient]
    var stmt: Optional[OneShotStatement]
    var batch: Optional[SqlBatch]
    var verify_payload: Optional[_VerifyPayload]
    var init_error: Optional[SqlError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        kind: UInt8,
        client_handle: c_size_t,
        aux_handle: c_size_t = c_size_t(0),
        arg_u64: UInt64 = UInt64(0),
        arg_u8: UInt8 = UInt8(0),
        one_shot: Bool = False,
        owns_session_handle: Bool = False,
        owns_cursor_handle: Bool = False,
        owns_down_plan_handle: Bool = False,
        owns_recovery_handle: Bool = False,
        var client_keepalive: Optional[SqlClient] = None,
        var stmt: Optional[OneShotStatement] = None,
        var batch: Optional[SqlBatch] = None,
        var verify_payload: Optional[_VerifyPayload] = None,
        var init_error: Optional[SqlError] = None,
    ):
        self.kind = kind
        self.client_handle = client_handle
        self.aux_handle = aux_handle
        self.arg_u64 = arg_u64
        self.arg_u8 = arg_u8
        self.one_shot = one_shot
        self.owns_session_handle = owns_session_handle
        self.owns_cursor_handle = owns_cursor_handle
        self.owns_down_plan_handle = owns_down_plan_handle
        self.owns_recovery_handle = owns_recovery_handle
        self.client_keepalive = client_keepalive^
        self.stmt = stmt^
        self.batch = batch^
        self.verify_payload = verify_payload^
        self.init_error = init_error^

    def __deinit__(deinit self):
        if self.owns_session_handle and self.aux_handle != c_size_t(0):
            ffi_sql_session_destroy(self.aux_handle)
        if self.owns_cursor_handle and self.aux_handle != c_size_t(0):
            ffi_sql_cursor_destroy(self.aux_handle)
        if self.owns_down_plan_handle and self.arg_u64 != UInt64(0):
            ffi_sql_down_plan_destroy(c_size_t(Int(self.arg_u64)))
        if self.owns_recovery_handle and self.aux_handle != c_size_t(0):
            ffi_sql_recovery_destroy(self.aux_handle)


struct _SqlPendingOp[
    OutT: Movable & Deinitable,
    extract_fn: def(CSqlOpOutcome, c_size_t, PreparedMemory) thin -> Outcome[
        OutT, SqlError
    ],
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.OutT
    comptime E = FailureReason[SqlError]

    var kind: UInt8
    var control_mem: PreparedMemory
    var client_handle: c_size_t
    var aux_handle: c_size_t
    var arg_u64: UInt64
    var arg_u8: UInt8
    var owns_session_handle: Bool
    var owns_cursor_handle: Bool
    var owns_down_plan_handle: Bool
    var owns_recovery_handle: Bool
    var client_keepalive: Optional[SqlClient]
    var stmt: Optional[OneShotStatement]
    var batch: Optional[SqlBatch]
    var verify_payload: Optional[_VerifyPayload]
    var init_error: Optional[SqlError]
    var op_handle: c_size_t
    var wake_ctx: c_size_t
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        kind: UInt8,
        var control_mem: PreparedMemory,
        client_handle: c_size_t,
        aux_handle: c_size_t,
        arg_u64: UInt64,
        arg_u8: UInt8,
        owns_session_handle: Bool,
        owns_cursor_handle: Bool,
        owns_down_plan_handle: Bool,
        owns_recovery_handle: Bool,
        var client_keepalive: Optional[SqlClient],
        var stmt: Optional[OneShotStatement],
        var batch: Optional[SqlBatch],
        var verify_payload: Optional[_VerifyPayload],
        var init_error: Optional[SqlError],
    ):
        self.kind = kind
        self.control_mem = control_mem^
        self.client_handle = client_handle
        self.aux_handle = aux_handle
        self.arg_u64 = arg_u64
        self.arg_u8 = arg_u8
        self.owns_session_handle = owns_session_handle
        self.owns_cursor_handle = owns_cursor_handle
        self.owns_down_plan_handle = owns_down_plan_handle
        self.owns_recovery_handle = owns_recovery_handle
        self.client_keepalive = client_keepalive^
        self.stmt = stmt^
        self.batch = batch^
        self.verify_payload = verify_payload^
        self.init_error = init_error^
        self.op_handle = c_size_t(0)
        self.wake_ctx = c_size_t(0)
        self.done = False

    def _release_resources(mut self, cancel_op: Bool):
        if self.op_handle != c_size_t(0):
            if cancel_op:
                ffi_sql_op_cancel(self.op_handle)
            ffi_sql_op_destroy(self.op_handle)
            self.op_handle = c_size_t(0)
        if self.wake_ctx != c_size_t(0):
            unpin_and_drop[MojoWakeBox](self.wake_ctx)
            self.wake_ctx = c_size_t(0)
        if self.owns_session_handle and self.aux_handle != c_size_t(0):
            ffi_sql_session_destroy(self.aux_handle)
            self.aux_handle = c_size_t(0)
        if self.owns_cursor_handle and self.aux_handle != c_size_t(0):
            ffi_sql_cursor_destroy(self.aux_handle)
            self.aux_handle = c_size_t(0)
        if self.owns_down_plan_handle and self.arg_u64 != UInt64(0):
            ffi_sql_down_plan_destroy(c_size_t(Int(self.arg_u64)))
            self.arg_u64 = UInt64(0)
        if self.owns_recovery_handle and self.aux_handle != c_size_t(0):
            ffi_sql_recovery_destroy(self.aux_handle)
            self.aux_handle = c_size_t(0)
        self.stmt = None
        self.batch = None
        self.verify_payload = None
        self.client_keepalive = None

    def __deinit__(deinit self):
        self._release_resources(cancel_op=True)

    def _start_stmt_op(
        mut self,
        start_kind: UInt8,
        mut out_status: Int32,
    ) -> c_size_t:
        if not self.stmt:
            out_status = SqlError.Consumed
            return c_size_t(0)
        var st = self.stmt.take()
        var c_params: PreparedValues[CSqlParam]
        try:
            c_params = st.build_c_params_in(self.control_mem)
        except err:
            _ = st^
            out_status = SqlError.from_memory(err).code
            return c_size_t(0)
        var p_ptr = c_size_t(0)
        if len(c_params) > 0:
            p_ptr = c_size_t(Int(c_params.as_span().unsafe_ptr()))
        var h: c_size_t
        match start_kind:
            case == _OP_EXECUTE:
                h = ffi_sql_execute_start(
                    self.client_handle,
                    self.aux_handle,
                    st.sql_slice(),
                    p_ptr,
                    c_size_t(len(c_params)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_SCALAR_I64:
                h = ffi_sql_scalar_i64_start(
                    self.client_handle,
                    self.aux_handle,
                    st.sql_slice(),
                    p_ptr,
                    c_size_t(len(c_params)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_SCALAR_F64:
                h = ffi_sql_scalar_f64_start(
                    self.client_handle,
                    self.aux_handle,
                    st.sql_slice(),
                    p_ptr,
                    c_size_t(len(c_params)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_FIRST_ROW:
                h = ffi_sql_first_row_start(
                    self.client_handle,
                    self.aux_handle,
                    st.sql_slice(),
                    p_ptr,
                    c_size_t(len(c_params)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_QUERY_ROWS:
                h = ffi_sql_query_rows_start(
                    self.client_handle,
                    self.aux_handle,
                    st.sql_slice(),
                    p_ptr,
                    c_size_t(len(c_params)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_CURSOR_OPEN:
                h = ffi_sql_cursor_open_start(
                    self.client_handle,
                    self.aux_handle,
                    st.sql_slice(),
                    p_ptr,
                    c_size_t(len(c_params)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_RECOVERY_QUERY_ROWS:
                h = ffi_sql_recovery_query_rows_start(
                    self.aux_handle,
                    st.sql_slice(),
                    p_ptr,
                    c_size_t(len(c_params)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_RECOVERY_SCALAR_I64:
                h = ffi_sql_recovery_scalar_i64_start(
                    self.aux_handle,
                    st.sql_slice(),
                    p_ptr,
                    c_size_t(len(c_params)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_RECOVERY_EXECUTE:
                h = ffi_sql_recovery_execute_start(
                    self.aux_handle,
                    st.sql_slice(),
                    p_ptr,
                    c_size_t(len(c_params)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case _:
                out_status = SqlError.Invalid
                h = c_size_t(0)
        _ = c_params^
        _ = st^
        return h

    def _start_native(mut self, mut out_status: Int32) -> c_size_t:
        match self.kind:
            case == _OP_EXECUTE:
                return self._start_stmt_op(_OP_EXECUTE, out_status)
            case == _OP_SCALAR_I64:
                return self._start_stmt_op(_OP_SCALAR_I64, out_status)
            case == _OP_SCALAR_F64:
                return self._start_stmt_op(_OP_SCALAR_F64, out_status)
            case == _OP_FIRST_ROW:
                return self._start_stmt_op(_OP_FIRST_ROW, out_status)
            case == _OP_QUERY_ROWS:
                return self._start_stmt_op(_OP_QUERY_ROWS, out_status)
            case == _OP_CURSOR_OPEN:
                return self._start_stmt_op(_OP_CURSOR_OPEN, out_status)
            case == _OP_RECOVERY_QUERY_ROWS:
                return self._start_stmt_op(_OP_RECOVERY_QUERY_ROWS, out_status)
            case == _OP_RECOVERY_SCALAR_I64:
                return self._start_stmt_op(_OP_RECOVERY_SCALAR_I64, out_status)
            case == _OP_RECOVERY_EXECUTE:
                return self._start_stmt_op(_OP_RECOVERY_EXECUTE, out_status)
            case == _OP_BATCH:
                if not self.batch:
                    out_status = SqlError.Consumed
                    return c_size_t(0)
                var b = self.batch.take()
                var h = _start_batch_ffi(
                    self.control_mem,
                    self.client_handle,
                    self.aux_handle,
                    b,
                    False,
                    self.wake_ctx,
                    out_status,
                )
                _ = b^
                return h
            case == _OP_BATCH_RESULTS:
                if not self.batch:
                    out_status = SqlError.Consumed
                    return c_size_t(0)
                var b = self.batch.take()
                var h = _start_batch_ffi(
                    self.control_mem,
                    self.client_handle,
                    self.aux_handle,
                    b,
                    True,
                    self.wake_ctx,
                    out_status,
                )
                _ = b^
                return h
            case == _OP_CURSOR_NEXT:
                return ffi_sql_cursor_next_start(
                    self.aux_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_CURSOR_CLOSE:
                return ffi_sql_cursor_close_start(
                    self.aux_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_SESSION_OPEN:
                return ffi_sql_session_open_start(
                    self.client_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_SESSION_CLOSE:
                return ffi_sql_session_close_start(
                    self.aux_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_TX_BEGIN_MODE:
                return ffi_sql_tx_begin_with_mode_start(
                    self.aux_handle,
                    self.arg_u8,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_TX_COMMIT:
                return ffi_sql_tx_commit_start(
                    self.aux_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_TX_ROLLBACK:
                return ffi_sql_tx_rollback_start(
                    self.aux_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_SP_BEGIN:
                return ffi_sql_savepoint_begin_start(
                    self.aux_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_SP_RELEASE:
                return ffi_sql_savepoint_release_start(
                    self.aux_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_SP_ROLLBACK_TO:
                return ffi_sql_savepoint_rollback_to_start(
                    self.aux_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_MIGRATE_INIT:
                return ffi_sql_migrator_initialize_start(
                    self.aux_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_MIGRATE_PLAN_UP:
                return ffi_sql_migrator_plan_up_start(
                    self.aux_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_MIGRATE_UP:
                return ffi_sql_migrator_up_start(
                    self.aux_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_MIGRATE_PLAN_DOWN:
                return ffi_sql_migrator_plan_down_start(
                    self.aux_handle,
                    c_size_t(Int(self.arg_u64)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_MIGRATE_DOWN_PLAN:
                var plan_h = c_size_t(Int(self.arg_u64))
                # Rust `effect_sql_migrator_down_plan_start` linearly consumes `plan_h` unconditionally.
                self.arg_u64 = UInt64(0)
                self.owns_down_plan_handle = False
                return ffi_sql_migrator_down_plan_start(
                    self.aux_handle,
                    plan_h,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_MIGRATE_DOWN:
                return ffi_sql_migrator_down_start(
                    self.aux_handle,
                    c_size_t(Int(self.arg_u64)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_MIGRATE_INSPECT_DIRTY:
                return ffi_sql_migrator_inspect_dirty_start(
                    self.aux_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_MIGRATE_RECOVER:
                return ffi_sql_migrator_recover_start(
                    self.aux_handle,
                    self.arg_u8,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_MIGRATE_RECOVER_BEGIN:
                return ffi_sql_migrator_recover_begin_start(
                    self.aux_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_RECOVERY_SETTLE:
                var rec_h = self.aux_handle
                # Rust `effect_sql_recovery_settle_start` linearly consumes `rec_h` unconditionally.
                self.aux_handle = c_size_t(0)
                self.owns_recovery_handle = False
                return ffi_sql_recovery_settle_start(
                    rec_h,
                    self.arg_u8,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_SYNC_PUSH:
                return ffi_sql_sync_push_start(
                    self.client_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_SYNC_PULL:
                return ffi_sql_sync_pull_start(
                    self.client_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_SYNC_CHECKPOINT:
                return ffi_sql_sync_checkpoint_start(
                    self.client_handle,
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
            case == _OP_VERIFY_CATALOG:
                if not self.verify_payload:
                    out_status = SqlError.Consumed
                    return c_size_t(0)
                var vp = self.verify_payload.take()
                var h = _start_verify_catalog_ffi(
                    self.control_mem,
                    self.client_handle,
                    vp,
                    self.wake_ctx,
                    out_status,
                )
                _ = vp^
                return h
            case _:
                out_status = SqlError.Invalid
                return c_size_t(0)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.init_error:
            self.done = True
            var err = self.init_error.take()
            self._release_resources(cancel_op=False)
            return Outcome[Self.A, Self.E].failure(Self.E.expected(err))
        if context.interrupted():
            self.done = True
            self._release_resources(cancel_op=True)
            return Outcome[Self.A, Self.E].failure(Self.E.interrupted())
        if self.op_handle == c_size_t(0):
            try:
                var maybe_waker = context.arm_return_waker()
                self.wake_ctx = pin_in_memory[MojoWakeBox](
                    self.control_mem, MojoWakeBox(maybe_waker^)
                )
            except err:
                self.done = True
                self._release_resources(cancel_op=False)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(err))
                )
            var start_st = SQL_ERR_DEFECT
            self.op_handle = self._start_native(start_st)
            if self.op_handle == c_size_t(0) or start_st != SQL_OK:
                self.done = True
                self._release_resources(cancel_op=False)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.expected(SqlError.from_status(start_st))
                )
        var outcome = CSqlOpOutcome.zeroed()
        var poll_res = ffi_sql_op_poll(self.op_handle, outcome)
        if poll_res == SQL_PENDING:
            try:
                var maybe_waker = context.arm_return_waker()
                if case .some(var w) = maybe_waker^:
                    pinned_ptr[MojoWakeBox](self.wake_ctx)[].install(w^)
            except mem_err:
                self.done = True
                self._release_resources(cancel_op=True)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(mem_err))
                )
            return None
        self.done = True
        var ch = self.client_handle
        self._release_resources(cancel_op=False)
        if outcome.status != SQL_OK:
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(_outcome_error(outcome))
            )
        var extracted = Self.extract_fn(outcome, ch, self.control_mem)
        try:
            return Outcome[Self.A, Self.E].success(extracted^.take())
        except err:
            return Outcome[Self.A, Self.E].failure(Self.E.expected(err))

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _make_sql_pending_op[
    OutT: Movable & Deinitable,
    extract_fn: def(CSqlOpOutcome, c_size_t, PreparedMemory) thin -> Outcome[
        OutT, SqlError
    ],
    R: HasMemory & Deinitable,
](
    cap: _SqlOpCapture, mut env: R, ctx: RunContext
) raises MemoryError -> _SqlPendingOp[OutT, extract_fn]:
    var control_mem = env.memory().try_clone()
    if cap.init_error:
        return _SqlPendingOp[OutT, extract_fn](
            cap.kind,
            control_mem^,
            cap.client_handle,
            c_size_t(0),
            cap.arg_u64,
            cap.arg_u8,
            False,
            False,
            False,
            False,
            None,
            None,
            None,
            None,
            cap.init_error.value(),
        )
    var keepalive: Optional[SqlClient] = None
    if case .some(ref c) = cap.client_keepalive:
        keepalive = c.try_clone()
    return _SqlPendingOp[OutT, extract_fn](
        cap.kind,
        control_mem^,
        cap.client_handle,
        cap.aux_handle,
        cap.arg_u64,
        cap.arg_u8,
        cap.owns_session_handle,
        cap.owns_cursor_handle,
        cap.owns_down_plan_handle,
        cap.owns_recovery_handle,
        keepalive^,
        None,
        None,
        None,
        None,
    )


def _make_sql_pending_op_once[
    OutT: Movable & Deinitable,
    extract_fn: def(CSqlOpOutcome, c_size_t, PreparedMemory) thin -> Outcome[
        OutT, SqlError
    ],
    R: HasMemory & Deinitable,
](
    var cap: _SqlOpCapture, mut env: R, ctx: RunContext
) raises MemoryError -> _SqlPendingOp[OutT, extract_fn]:
    var control_mem = env.memory().try_clone()
    if cap.init_error:
        var err = cap.init_error.take()
        return _SqlPendingOp[OutT, extract_fn](
            cap.kind,
            control_mem^,
            cap.client_handle,
            c_size_t(0),
            cap.arg_u64,
            cap.arg_u8,
            False,
            False,
            False,
            False,
            None,
            None,
            None,
            None,
            err,
        )
    var keepalive: Optional[SqlClient] = None
    if case .some(ref c) = cap.client_keepalive:
        keepalive = c.try_clone()
    var stmt: Optional[OneShotStatement] = None
    if cap.stmt:
        stmt = cap.stmt.take()
    var batch: Optional[SqlBatch] = None
    if cap.batch:
        batch = cap.batch.take()
    var vp: Optional[_VerifyPayload] = None
    if cap.verify_payload:
        vp = cap.verify_payload.take()
    var aux = cap.aux_handle
    var arg64 = cap.arg_u64
    var owns_sess = cap.owns_session_handle
    var owns_cur = cap.owns_cursor_handle
    var owns_dp = cap.owns_down_plan_handle
    var owns_rec = cap.owns_recovery_handle
    cap.aux_handle = c_size_t(0)
    cap.arg_u64 = UInt64(0)
    cap.owns_session_handle = False
    cap.owns_cursor_handle = False
    cap.owns_down_plan_handle = False
    cap.owns_recovery_handle = False
    return _SqlPendingOp[OutT, extract_fn](
        cap.kind,
        control_mem^,
        cap.client_handle,
        aux,
        arg64,
        cap.arg_u8,
        owns_sess,
        owns_cur,
        owns_dp,
        owns_rec,
        keepalive^,
        stmt^,
        batch^,
        vp^,
        None,
    )


def _extract_u64(
    outcome: CSqlOpOutcome, _ch: c_size_t, _mem: PreparedMemory
) -> Outcome[UInt64, SqlError]:
    return Outcome[UInt64, SqlError].success(outcome.u64_val)


def _extract_i64(
    outcome: CSqlOpOutcome, _ch: c_size_t, _mem: PreparedMemory
) -> Outcome[Int64, SqlError]:
    return Outcome[Int64, SqlError].success(outcome.i64_val)


def _extract_f64(
    outcome: CSqlOpOutcome, _ch: c_size_t, _mem: PreparedMemory
) -> Outcome[Float64, SqlError]:
    return Outcome[Float64, SqlError].success(outcome.f64_val)


def _extract_bool(
    outcome: CSqlOpOutcome, _ch: c_size_t, _mem: PreparedMemory
) -> Outcome[Bool, SqlError]:
    return Outcome[Bool, SqlError].success(outcome.bool_val != UInt8(0))


def _extract_unit(
    outcome: CSqlOpOutcome, _ch: c_size_t, _mem: PreparedMemory
) -> Outcome[NoneType, SqlError]:
    return Outcome[NoneType, SqlError].success(None)


def _extract_rows(
    outcome: CSqlOpOutcome, _ch: c_size_t, _mem: PreparedMemory
) -> Outcome[SqlRowSet, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[SqlRowSet, SqlError].failure(SqlError.defect())
    return Outcome[SqlRowSet, SqlError].success(SqlRowSet(outcome.handle))


def _extract_first_row(
    outcome: CSqlOpOutcome, _ch: c_size_t, _mem: PreparedMemory
) -> Outcome[Optional[SqlRowSet], SqlError]:
    if outcome.bool_val == UInt8(0) or outcome.handle == c_size_t(0):
        return Outcome[Optional[SqlRowSet], SqlError].success(None)
    return Outcome[Optional[SqlRowSet], SqlError].success(
        SqlRowSet(outcome.handle)
    )


def _extract_batch_results(
    outcome: CSqlOpOutcome, _ch: c_size_t, _mem: PreparedMemory
) -> Outcome[SqlBatchResultSet, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[SqlBatchResultSet, SqlError].failure(SqlError.defect())
    return Outcome[SqlBatchResultSet, SqlError].success(
        SqlBatchResultSet(outcome.handle)
    )


def _extract_scalar_text(
    outcome: CSqlOpOutcome, _ch: c_size_t, control_mem: PreparedMemory
) -> Outcome[RegionalText, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[RegionalText, SqlError].failure(SqlError.defect())
    var rows = SqlRowSet(outcome.handle)
    if rows.len() == 0:
        return Outcome[RegionalText, SqlError].failure(SqlError.row_absent())
    try:
        var r = rows.row(0)
        var borrowed = r.get_text(0)
        var text: RegionalText
        try:
            text = RegionalText.from_text(borrowed, control_mem)
        except mem_err:
            _ = rows^
            return Outcome[RegionalText, SqlError].failure(
                SqlError.from_memory(mem_err)
            )
        _ = rows^
        return Outcome[RegionalText, SqlError].success(text^)
    except err:
        return Outcome[RegionalText, SqlError].failure(err)


def _identity_sql_err(err: SqlError) -> SqlError:
    return err.copy()


def _fail_sql[
    A: Movable & Deinitable, R: HasMemory & Deinitable
](construction: EffectConstruction[SqlError, R], var err: SqlError) -> Effect[
    A, SqlError, R
]:
    return Effect[A, SqlError, R].fail_with_storage[SqlError, _identity_sql_err](
        construction, err^
    )


def _extract_scalar_blob(
    outcome: CSqlOpOutcome, _ch: c_size_t, control_mem: PreparedMemory
) -> Outcome[RegionAllocation, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[RegionAllocation, SqlError].failure(SqlError.defect())
    var rows = SqlRowSet(outcome.handle)
    if rows.len() == 0:
        return Outcome[RegionAllocation, SqlError].failure(SqlError.row_absent())
    try:
        var r = rows.row(0)
        var reg_alloc: RegionAllocator
        try:
            reg_alloc = RegionAllocator(control_mem)
        except mem_err:
            _ = rows^
            return Outcome[RegionAllocation, SqlError].failure(
                SqlError.from_memory(mem_err)
            )
        var alloc = r.copy_blob_into_region(0, reg_alloc)
        _ = rows^
        return Outcome[RegionAllocation, SqlError].success(alloc^)
    except err:
        return Outcome[RegionAllocation, SqlError].failure(err)


def _extract_first_decoded[
    Dec: RowDecoder
](
    outcome: CSqlOpOutcome, _ch: c_size_t, _mem: PreparedMemory
) -> Outcome[Optional[Dec.Output], SqlError]:
    if outcome.bool_val == UInt8(0) or outcome.handle == c_size_t(0):
        return Outcome[Optional[Dec.Output], SqlError].success(None)
    var rows = SqlRowSet(outcome.handle)
    if rows.len() == 0:
        _ = rows^
        return Outcome[Optional[Dec.Output], SqlError].success(None)
    try:
        var r = rows.row(0)
        var decoded = Dec.decode(r)
        _ = rows^
        return Outcome[Optional[Dec.Output], SqlError].success(decoded^)
    except err:
        _ = rows^
        return Outcome[Optional[Dec.Output], SqlError].failure(err)


def _extract_query_decoded[
    Dec: RowDecoder
](
    outcome: CSqlOpOutcome, _ch: c_size_t, _mem: PreparedMemory
) -> Outcome[List[Dec.Output], SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[List[Dec.Output], SqlError].failure(SqlError.defect())
    var rows = SqlRowSet(outcome.handle)
    try:
        var decoded = rows.decode_all[Dec]()
        _ = rows^
        return Outcome[List[Dec.Output], SqlError].success(decoded^)
    except err:
        _ = rows^
        return Outcome[List[Dec.Output], SqlError].failure(err)


def _extract_cursor_lease(
    outcome: CSqlOpOutcome, client_handle: c_size_t, _mem: PreparedMemory
) -> Outcome[SqlCursorLease, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[SqlCursorLease, SqlError].failure(SqlError.defect())
    return Outcome[SqlCursorLease, SqlError].success(
        SqlCursorLease(client_handle, outcome.handle)
    )


def _extract_session_lease(
    outcome: CSqlOpOutcome, client_handle: c_size_t, _mem: PreparedMemory
) -> Outcome[SqlSessionLease, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[SqlSessionLease, SqlError].failure(SqlError.defect())
    return Outcome[SqlSessionLease, SqlError].success(
        SqlSessionLease(client_handle, outcome.handle)
    )


def _extract_tx_lease(
    outcome: CSqlOpOutcome, client_handle: c_size_t, _mem: PreparedMemory
) -> Outcome[SqlTransactionLease, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[SqlTransactionLease, SqlError].failure(SqlError.defect())
    return Outcome[SqlTransactionLease, SqlError].success(
        SqlTransactionLease(client_handle, outcome.handle)
    )


def _extract_savepoint_lease(
    outcome: CSqlOpOutcome, client_handle: c_size_t, _mem: PreparedMemory
) -> Outcome[SqlSavepointLease, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[SqlSavepointLease, SqlError].failure(SqlError.defect())
    return Outcome[SqlSavepointLease, SqlError].success(
        SqlSavepointLease(client_handle, outcome.handle)
    )


def _extract_version_list(
    outcome: CSqlOpOutcome, _ch: c_size_t, _mem: PreparedMemory
) -> Outcome[List[Int64], SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[List[Int64], SqlError].failure(SqlError.defect())
    var n = Int(ffi_sql_version_list_len(outcome.handle))
    var out = List[Int64](capacity=n)
    for i in range(n):
        var v = Int64(0)
        var st = ffi_sql_version_list_get(outcome.handle, c_size_t(i), v)
        if st != SQL_OK:
            ffi_sql_version_list_destroy(outcome.handle)
            return Outcome[List[Int64], SqlError].failure(
                SqlError.from_status(st)
            )
        out.append(v)
    ffi_sql_version_list_destroy(outcome.handle)
    return Outcome[List[Int64], SqlError].success(out^)


def _extract_down_plan_lease(
    outcome: CSqlOpOutcome, _ch: c_size_t, _mem: PreparedMemory
) -> Outcome[DownPlanLease, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[DownPlanLease, SqlError].failure(SqlError.defect())
    return Outcome[DownPlanLease, SqlError].success(
        DownPlanLease(outcome.handle)
    )


def _extract_dirty_info(
    outcome: CSqlOpOutcome, _ch: c_size_t, _mem: PreparedMemory
) -> Outcome[DirtyMigrationInfo, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[DirtyMigrationInfo, SqlError].failure(SqlError.defect())
    var raw = CSqlDirtyMigrationInfo.zeroed()
    var st = ffi_sql_dirty_handle_read(outcome.handle, raw)
    ffi_sql_dirty_handle_destroy(outcome.handle)
    if st != SQL_OK:
        return Outcome[DirtyMigrationInfo, SqlError].failure(
            SqlError.from_status(st)
        )
    try:
        return Outcome[DirtyMigrationInfo, SqlError].success(
            DirtyMigrationInfo.from_c(raw)
        )
    except err:
        return Outcome[DirtyMigrationInfo, SqlError].failure(err)


def _extract_recovery_lease(
    outcome: CSqlOpOutcome, client_handle: c_size_t, _mem: PreparedMemory
) -> Outcome[SqlRecoveryLease, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[SqlRecoveryLease, SqlError].failure(SqlError.defect())
    return Outcome[SqlRecoveryLease, SqlError].success(
        SqlRecoveryLease(client_handle, outcome.handle)
    )


def _extract_verify_report(
    outcome: CSqlOpOutcome, _ch: c_size_t, _mem: PreparedMemory
) -> Outcome[SqlVerificationReport, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[SqlVerificationReport, SqlError].failure(
            SqlError.defect()
        )
    var raw = CSqlVerificationSummary.zeroed()
    var st = ffi_sql_verify_summary_read(outcome.handle, raw)
    ffi_sql_verify_summary_destroy(outcome.handle)
    if st != SQL_OK:
        return Outcome[SqlVerificationReport, SqlError].failure(
            SqlError.from_status(st)
        )
    return Outcome[SqlVerificationReport, SqlError].success(
        SqlVerificationReport.from_c(raw)
    )


def _make_effect[
    OutT: Movable & Deinitable,
    extract_fn: def(CSqlOpOutcome, c_size_t, PreparedMemory) thin -> Outcome[
        OutT, SqlError
    ],
    R: HasMemory & Deinitable,
](
    construction: EffectConstruction[SqlError, R], var cap: _SqlOpCapture
) -> Effect[OutT, SqlError, R]:
    if cap.one_shot:
        return Effect[OutT, SqlError, R].pending_once_reason_with_storage[
            _SqlOpCapture,
            _SqlPendingOp[OutT, extract_fn],
            _make_sql_pending_op_once[OutT, extract_fn, R],
        ](construction, cap^)
    return Effect[OutT, SqlError, R].pending_reason_with_storage[
        _SqlOpCapture,
        _SqlPendingOp[OutT, extract_fn],
        _make_sql_pending_op[OutT, extract_fn, R],
    ](construction, cap^)


# ---------------------------------------------------------------------------
# Sync Stats & Fixed Binary SHA-384 Dirty Migration Metadata
# ---------------------------------------------------------------------------


@fieldwise_init
struct SqlSyncStatsSnapshot(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Sanitized Turso sync stats (zero revision strings, URLs, or credentials)."""

    var cdc_operations: Int64
    var main_wal_bytes: UInt64
    var revert_wal_bytes: UInt64
    var last_pull_unix_seconds: Int64
    var last_push_unix_seconds: Int64
    var network_sent_bytes: Int
    var network_received_bytes: Int
    var has_last_pull: Bool
    var has_last_push: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CSqlSyncStats) -> Self:
        return Self(
            raw.cdc_operations,
            raw.main_wal_bytes,
            raw.revert_wal_bytes,
            raw.last_pull_unix_seconds,
            raw.last_push_unix_seconds,
            Int(raw.network_sent_bytes),
            Int(raw.network_received_bytes),
            raw.has_last_pull != UInt8(0),
            raw.has_last_push != UInt8(0),
        )


def _hex_nibble(n: UInt8) -> UInt8:
    if n < UInt8(10):
        return UInt8(48) + n
    return UInt8(97) + (n - UInt8(10))


struct DirtyMigrationInfo(Copyable, Movable, UnsafeAuditedCapture):
    """Observed incomplete/dirty migration record from `SqlMigrator.inspect_dirty_effect`.

    Stores raw 48-byte binary SHA-384 checksum bytes faithfully (NEVER attempts invalid UTF-8
    decoding on binary digests). Call `.checksum_bytes()` for zero-copy raw bytes or
    `.checksum_hex()` for lowercase hexadecimal formatting.
    """

    var present: Bool
    var version: Int64
    var direction: UInt8
    var _name_len: Int
    var _checksum_len: Int
    var _name_buf: Array[UInt8, DIRTY_MIGRATION_NAME_BUF_LEN]
    var _checksum_buf: Array[UInt8, DIRTY_MIGRATION_CHECKSUM_BUF_LEN]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        present: Bool,
        version: Int64,
        direction: UInt8,
        name_len: Int,
        checksum_len: Int,
        var name_buf: Array[UInt8, DIRTY_MIGRATION_NAME_BUF_LEN],
        var checksum_buf: Array[UInt8, DIRTY_MIGRATION_CHECKSUM_BUF_LEN],
    ):
        self.present = present
        self.version = version
        self.direction = direction
        self._name_len = name_len
        self._checksum_len = checksum_len
        self._name_buf = name_buf^
        self._checksum_buf = checksum_buf^

    def __init__(out self, *, copy: Self):
        self.present = copy.present
        self.version = copy.version
        self.direction = copy.direction
        self._name_len = copy._name_len
        self._checksum_len = copy._checksum_len
        self._name_buf = copy._name_buf.copy()
        self._checksum_buf = copy._checksum_buf.copy()

    @staticmethod
    def from_c(raw: CSqlDirtyMigrationInfo) raises SqlError -> Self:
        var name_len = Int(raw.name_len)
        if name_len < 0 or name_len > DIRTY_MIGRATION_NAME_BUF_LEN:
            raise SqlError.from_status(SQL_ERR_MEMORY_TOO_LARGE)
        var ck_len = Int(raw.checksum_len)
        if ck_len < 0 or ck_len > DIRTY_MIGRATION_CHECKSUM_BUF_LEN:
            raise SqlError.from_status(SQL_ERR_MEMORY_TOO_LARGE)
        if name_len > 0:
            var n_span = Span[UInt8, origin_of(raw.name_buf)](
                unsafe_ptr=raw.name_buf.unsafe_ptr(), length=name_len
            )
            try:
                _ = StringSpan(from_utf8=n_span)
            except:
                raise SqlError.decode()
        return Self(
            raw.present != UInt8(0),
            raw.version,
            raw.direction,
            name_len,
            ck_len,
            raw.name_buf.copy(),
            raw.checksum_buf.copy(),
        )

    def name(self) -> StringSpan[origin_of(self)]:
        if self._name_len <= 0:
            return StringSpan(
                unsafe_from_utf8=Span[mut=False, UInt8, origin_of(self)]()
            )
        var n_span = Span[mut=False, UInt8, origin_of(self)](
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(self._name_buf.unsafe_ptr())
            ),
            length=self._name_len,
        )
        return StringSpan(unsafe_from_utf8=n_span)

    def checksum_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        """Borrow raw binary SHA-384 checksum bytes without UTF-8 reinterpretation."""
        if self._checksum_len <= 0:
            return Span[mut=False, UInt8, origin_of(self)]()
        return Span[mut=False, UInt8, origin_of(self)](
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(self._checksum_buf.unsafe_ptr())
            ),
            length=self._checksum_len,
        )

    def checksum_hex(self) -> String:
        """Render raw binary SHA-384 checksum bytes as lowercase hexadecimal text."""
        var raw = self.checksum_bytes()
        var n = len(raw)
        if n == 0:
            return String("")
        var hex_bytes = List[UInt8](capacity=n * 2)
        for i in range(n):
            var b = raw[i]
            hex_bytes.append(_hex_nibble((b >> UInt8(4)) & UInt8(0x0F)))
            hex_bytes.append(_hex_nibble(b & UInt8(0x0F)))
        return String(StringSpan(unsafe_from_utf8=Span(hex_bytes)))


# ---------------------------------------------------------------------------
# SqlClient (ref-counted owner backed strictly by consumer's Region[SqlSegment])
# ---------------------------------------------------------------------------


struct _SqlClientOwner(Movable, UnsafeAuditedCapture):
    var handle: c_size_t
    var tokio_keepalive: SharedTokioRuntime
    var control_memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        handle: c_size_t,
        var tokio_keepalive: SharedTokioRuntime,
        var control_memory: PreparedMemory,
    ):
        self.handle = handle
        self.tokio_keepalive = tokio_keepalive^
        self.control_memory = control_memory^

    def __deinit__(deinit self):
        if self.handle != c_size_t(0):
            ffi_sql_client_destroy(self.handle)


struct SqlClient(Movable, UnsafeAuditedCapture):
    """Prepared regional SQL client backed strictly by consumer's `Region[SqlSegment]`.

    Exposes `kernel_raw_handle()` so sibling packages (`effect_server_identity`,
    `effect_server_web`) share the exact same `effect_sql::kernel::SqlKernel` with zero
    extra FFI round-trips.
    """

    var _owner: SharedSlot[_SqlClientOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_SqlClientOwner]):
        self._owner = owner^

    @staticmethod
    def open(
        sql_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        tokio_runtime: SharedTokioRuntime,
        capacities: SqlCapacities,
        budget: SqlSegmentBudget,
        options: SqlConnectOptions,
    ) raises SqlError -> Self:
        """Prepare all 7 disjoint SQL partitions inside `sql_segment_allocator` and open Turso.

        Enforces `SqlClient::validate_native_memory`: passing `options.acknowledge_native_turso_memory == False`
        refuses cleanly with `SqlError.NativeMemoryUnacknowledged` and leaves 0 active bytes.
        """
        capacities.validate()
        if (
            budget.alignment <= 0
            or (budget.alignment & (budget.alignment - 1)) != 0
        ):
            raise SqlError.config()
        if (
            budget.total_segment_bytes < 0
            or budget.meta_bytes < 0
            or budget.sessions_bytes < 0
            or budget.row_lanes_bytes < 0
            or budget.statements_bytes < 0
            or budget.batches_bytes < 0
            or budget.rows_bytes < 0
            or budget.cleanup_bytes < 0
        ):
            raise SqlError.from_status(SqlError.MemoryBudget)

        var tokio_clone: SharedTokioRuntime
        var ctrl_clone: PreparedMemory
        var vtable: CMojoAllocatorVTable
        try:
            tokio_clone = tokio_runtime.try_clone()
            ctrl_clone = control_memory.try_clone()
            vtable = export_sql_region_allocator(
                sql_segment_allocator, control_memory
            )
        except err:
            raise SqlError.from_memory(err)

        var c_opts = CSqlConnectOptions(
            CMojoSlice.from_span(options.url_or_path.as_bytes()),
            CMojoSlice.from_span(options.sync_remote_url.as_bytes()),
            CMojoSlice.from_span(options.sync_auth_token.as_bytes()),
            CMojoSlice.from_span(options.encryption_cipher.as_bytes()),
            CMojoSlice.from_span(options.encryption_hexkey.as_bytes()),
            CMojoSlice.from_span(options.sync_client_name.as_bytes()),
            options.sync_long_poll_timeout_ms,
            options.statement_cache_capacity,
            options.busy_timeout_ms,
            options.experimental_features_mask,
            UInt8(1) if options.foreign_keys else UInt8(0),
            UInt8(1) if options.create_if_missing else UInt8(0),
            UInt8(1) if options.read_only else UInt8(0),
            UInt8(1) if options.experimental_fts else UInt8(0),
            UInt8(1) if options.acknowledge_native_turso_memory else UInt8(0),
            UInt8(1) if options.in_memory else UInt8(0),
            UInt8(1) if options.mvcc else UInt8(0),
            UInt8(1) if options.sync_bootstrap_if_empty else UInt8(0),
            options.sync_logical_mvcc_pull,
            UInt8(0),
            UInt8(0),
            UInt8(0),
        )
        var status = SQL_ERR_DEFECT
        var raw_client = ffi_sql_client_open(
            vtable,
            tokio_clone.raw_handle(),
            CSqlCapacities.from_config(capacities),
            CSqlSegmentBudget.from_config(budget),
            c_opts,
            status,
        )
        if raw_client == c_size_t(0) or status != SQL_OK:
            raise SqlError.from_status(status)

        try:
            var slot = (
                control_memory.reserve[_SqlClientOwner]()
                .initialize(
                    _SqlClientOwner(raw_client, tokio_clone^, ctrl_clone^)
                )
                .share()
            )
            return Self(slot^)
        except err:
            ffi_sql_client_destroy(raw_client)
            raise SqlError.from_memory(err)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def raw_handle(self) -> c_size_t:
        return self._owner.value().handle

    def kernel_raw_handle(self) -> c_size_t:
        """Borrowed `*const effect_sql::kernel::SqlKernel` for sibling Rust bridges."""
        return ffi_sql_client_kernel_ptr(self.raw_handle())

    def client_raw_handle(self) -> c_size_t:
        """Borrowed `*const effect_sql::SqlClient` for sibling Rust bridges."""
        return ffi_sql_client_ptr(self.raw_handle())

    def is_sync_replica(self) -> Bool:
        return ffi_sql_client_is_sync_replica(self.raw_handle()) != UInt8(0)

    def set_observer(
        self,
        ctx: c_size_t,
        on_completed: CSqlObserverCompletedFn,
        drop_ctx: CMojoDropCtxFn = _noop_drop_ctx,
    ) raises SqlError:
        """Register a redacted SQL telemetry observer once on this client.

        The observer receives ONLY `SqlOperationKind`, `duration_nanos`, status flags,
        and optional row/affected counts — NEVER raw SQL text or parameter values.
        """
        var cb = CSqlObserverCallbacks(ctx, on_completed, drop_ctx)
        var st = ffi_sql_set_observer(self.raw_handle(), cb)
        if st != SQL_OK:
            raise SqlError.from_status(st)

    def close(self):
        """Close the SQL pool explicitly (idempotent; also closes on final drop)."""
        ffi_sql_client_close(self.raw_handle())

    def memory_report(self) raises SqlError -> SqlMemorySnapshot:
        """Snapshot exact active, peak, capacity, and refusal metrics across all 7 SQL partitions."""
        var raw = CSqlMemoryReport.zeroed()
        var status = ffi_sql_memory_report(self.raw_handle(), raw)
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return SqlMemorySnapshot.from_c(raw)

    def _clone_for_cap(
        self, mut out_err: Optional[SqlError]
    ) -> Optional[SqlClient]:
        try:
            return self.try_clone()
        except err:
            out_err = SqlError.from_memory(err)
            return None

    # ---- Lazy non-blocking Effect operations (PendingOperation + ReturnWaker) ----

    def execute[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[UInt64, SqlError, R]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_EXECUTE,
                self.raw_handle(),
                one_shot=True,
                client_keepalive=ka^,
                stmt=stmt^,
                init_error=err^,
            ),
        )

    def scalar_i64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Int64, SqlError, R]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[Int64, _extract_i64, R](
            construction,
            _SqlOpCapture(
                _OP_SCALAR_I64,
                self.raw_handle(),
                one_shot=True,
                client_keepalive=ka^,
                stmt=stmt^,
                init_error=err^,
            ),
        )

    def scalar_f64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Float64, SqlError, R]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[Float64, _extract_f64, R](
            construction,
            _SqlOpCapture(
                _OP_SCALAR_F64,
                self.raw_handle(),
                one_shot=True,
                client_keepalive=ka^,
                stmt=stmt^,
                init_error=err^,
            ),
        )

    def scalar_text[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[RegionalText, SqlError, R]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[RegionalText, _extract_scalar_text, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self.raw_handle(),
                one_shot=True,
                client_keepalive=ka^,
                stmt=stmt^,
                init_error=err^,
            ),
        )

    def scalar_blob[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[RegionAllocation, SqlError, R]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[RegionAllocation, _extract_scalar_blob, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self.raw_handle(),
                one_shot=True,
                client_keepalive=ka^,
                stmt=stmt^,
                init_error=err^,
            ),
        )

    def first[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Optional[SqlRowSet], SqlError, R]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[Optional[SqlRowSet], _extract_first_row, R](
            construction,
            _SqlOpCapture(
                _OP_FIRST_ROW,
                self.raw_handle(),
                one_shot=True,
                client_keepalive=ka^,
                stmt=stmt^,
                init_error=err^,
            ),
        )

    def first_decoded[
        Dec: RowDecoder, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Optional[Dec.Output], SqlError, R]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[
            Optional[Dec.Output], _extract_first_decoded[Dec], R
        ](
            construction,
            _SqlOpCapture(
                _OP_FIRST_ROW,
                self.raw_handle(),
                one_shot=True,
                client_keepalive=ka^,
                stmt=stmt^,
                init_error=err^,
            ),
        )

    def query_rows[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlRowSet, SqlError, R]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[SqlRowSet, _extract_rows, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self.raw_handle(),
                one_shot=True,
                client_keepalive=ka^,
                stmt=stmt^,
                init_error=err^,
            ),
        )

    def query_decoded[
        Dec: RowDecoder, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[List[Dec.Output], SqlError, R]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[List[Dec.Output], _extract_query_decoded[Dec], R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self.raw_handle(),
                one_shot=True,
                client_keepalive=ka^,
                stmt=stmt^,
                init_error=err^,
            ),
        )

    def batch[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var batch: SqlBatch,
    ) -> Effect[UInt64, SqlError, R]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_BATCH,
                self.raw_handle(),
                one_shot=True,
                client_keepalive=ka^,
                batch=batch^,
                init_error=err^,
            ),
        )

    def batch_with_results[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var batch: SqlBatch,
    ) -> Effect[SqlBatchResultSet, SqlError, R]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[SqlBatchResultSet, _extract_batch_results, R](
            construction,
            _SqlOpCapture(
                _OP_BATCH_RESULTS,
                self.raw_handle(),
                one_shot=True,
                client_keepalive=ka^,
                batch=batch^,
                init_error=err^,
            ),
        )

    def open_session[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        SqlSessionLease, SqlError, R
    ]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[SqlSessionLease, _extract_session_lease, R](
            construction,
            _SqlOpCapture(
                _OP_SESSION_OPEN,
                self.raw_handle(),
                client_keepalive=ka^,
                init_error=err^,
            ),
        )

    def open_cursor[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlCursorLease, SqlError, R]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[SqlCursorLease, _extract_cursor_lease, R](
            construction,
            _SqlOpCapture(
                _OP_CURSOR_OPEN,
                self.raw_handle(),
                one_shot=True,
                client_keepalive=ka^,
                stmt=stmt^,
                init_error=err^,
            ),
        )

    def fold_rows[
        Step: SqlRowFoldStep, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
        var initial: Step.Acc,
        var ctx: Step.Ctx,
    ) -> Effect[Step.Acc, SqlError, R]:
        """Stream rows 1-at-a-time over `SqlCursor` via origin-safe `Step: SqlRowFoldStep`."""
        return fold_rows_effect[Step, R](
            self, construction, stmt^, initial^, ctx^
        )

    def verify_catalog_and_queries[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var journal_name: String,
        var steps: List[MigrationStep],
        var queries: List[SqlVerificationQuery],
        verify_reversibility: Bool = True,
    ) -> Effect[SqlVerificationReport, SqlError, R]:
        """Run runtime `effect_sql::SqlVerifier` against an ephemeral `:memory:` Turso DB."""
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[SqlVerificationReport, _extract_verify_report, R](
            construction,
            _SqlOpCapture(
                _OP_VERIFY_CATALOG,
                self.raw_handle(),
                one_shot=True,
                client_keepalive=ka^,
                verify_payload=_VerifyPayload(
                    journal_name^, steps^, queries^, verify_reversibility
                ),
                init_error=err^,
            ),
        )

    def sync_push[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        NoneType, SqlError, R
    ]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[NoneType, _extract_unit, R](
            construction,
            _SqlOpCapture(
                _OP_SYNC_PUSH,
                self.raw_handle(),
                client_keepalive=ka^,
                init_error=err^,
            ),
        )

    def sync_pull[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        Bool, SqlError, R
    ]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[Bool, _extract_bool, R](
            construction,
            _SqlOpCapture(
                _OP_SYNC_PULL,
                self.raw_handle(),
                client_keepalive=ka^,
                init_error=err^,
            ),
        )

    def sync_checkpoint[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        NoneType, SqlError, R
    ]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[NoneType, _extract_unit, R](
            construction,
            _SqlOpCapture(
                _OP_SYNC_CHECKPOINT,
                self.raw_handle(),
                client_keepalive=ka^,
                init_error=err^,
            ),
        )

    def sync_stats(self) raises SqlError -> SqlSyncStatsSnapshot:
        var raw = CSqlSyncStats.zeroed()
        var status = ffi_sql_sync_stats_blocking(self.raw_handle(), raw)
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return SqlSyncStatsSnapshot.from_c(raw)

    # ---- Synchronous blocking convenience helpers (outside Tokio workers) ----

    def execute_blocking(
        self, var stmt: OneShotStatement
    ) raises SqlError -> UInt64:
        var c_params: PreparedValues[CSqlParam]
        try:
            c_params = stmt.build_c_params_in(
                self._owner.value().control_memory
            )
        except err:
            _ = stmt^
            raise SqlError.from_memory(err)
        var p_ptr = c_size_t(0)
        if len(c_params) > 0:
            p_ptr = c_size_t(Int(c_params.as_span().unsafe_ptr()))
        var affected = UInt64(0)
        var status = ffi_sql_execute_blocking(
            self.raw_handle(),
            c_size_t(0),
            stmt.sql_slice(),
            p_ptr,
            c_size_t(len(c_params)),
            affected,
        )
        _ = c_params^
        _ = stmt^
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return affected

    def scalar_i64_blocking(
        self, var stmt: OneShotStatement
    ) raises SqlError -> Int64:
        var c_params: PreparedValues[CSqlParam]
        try:
            c_params = stmt.build_c_params_in(
                self._owner.value().control_memory
            )
        except err:
            _ = stmt^
            raise SqlError.from_memory(err)
        var p_ptr = c_size_t(0)
        if len(c_params) > 0:
            p_ptr = c_size_t(Int(c_params.as_span().unsafe_ptr()))
        var out_val = Int64(0)
        var status = ffi_sql_scalar_i64_blocking(
            self.raw_handle(),
            c_size_t(0),
            stmt.sql_slice(),
            p_ptr,
            c_size_t(len(c_params)),
            out_val,
        )
        _ = c_params^
        _ = stmt^
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return out_val

    def scalar_text_blocking(
        self, var stmt: OneShotStatement
    ) raises SqlError -> RegionalText:
        var rows = self.query_rows_blocking(stmt^)
        if rows.len() == 0:
            raise SqlError.row_absent()
        var r = rows.row(0)
        var borrowed = r.get_text(0)
        var text: RegionalText
        try:
            text = RegionalText.from_text(
                borrowed, self._owner.value().control_memory
            )
        except err:
            _ = rows^
            raise SqlError.from_memory(err)
        _ = rows^
        return text^

    def query_rows_blocking(
        self, var stmt: OneShotStatement
    ) raises SqlError -> SqlRowSet:
        var c_params: PreparedValues[CSqlParam]
        try:
            c_params = stmt.build_c_params_in(
                self._owner.value().control_memory
            )
        except err:
            _ = stmt^
            raise SqlError.from_memory(err)
        var p_ptr = c_size_t(0)
        if len(c_params) > 0:
            p_ptr = c_size_t(Int(c_params.as_span().unsafe_ptr()))
        var status = SQL_ERR_DEFECT
        var handle = ffi_sql_query_rows_blocking(
            self.raw_handle(),
            c_size_t(0),
            stmt.sql_slice(),
            p_ptr,
            c_size_t(len(c_params)),
            status,
        )
        _ = c_params^
        _ = stmt^
        if status != SQL_OK or handle == c_size_t(0):
            raise SqlError.from_status(status)
        return SqlRowSet(handle)


# ---------------------------------------------------------------------------
# Linear `SqlSession` (`not Deinitable else "..."`) + `SqlSessionLease`
# ---------------------------------------------------------------------------


struct SqlSession(
    Movable,
    UnsafeAuditedCapture,
    not Deinitable else (
        "SqlSession is linear and must be closed asynchronously via close(c)"
        " (or scoped via with_session_effect)"
    ),
):
    """Linear pooled regional SQL session acquired from `PreparedSqlSessionPool`.

    Cannot be silently dropped: caller MUST settle asynchronously via `session^.close(c)`
    or use `with_session_effect`.
    """

    var _client_handle: c_size_t
    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, client_handle: c_size_t, handle: c_size_t):
        self._client_handle = client_handle
        self._handle = handle

    def raw_handle(self) -> c_size_t:
        return self._handle

    def raw_client_handle(self) -> c_size_t:
        return self._client_handle

    def _take_for_scoped_finalizer(deinit self) -> c_size_t:
        return self._handle

    def execute[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[UInt64, SqlError, R]:
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_EXECUTE,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_i64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Int64, SqlError, R]:
        return _make_effect[Int64, _extract_i64, R](
            construction,
            _SqlOpCapture(
                _OP_SCALAR_I64,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_f64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Float64, SqlError, R]:
        return _make_effect[Float64, _extract_f64, R](
            construction,
            _SqlOpCapture(
                _OP_SCALAR_F64,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_text[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[RegionalText, SqlError, R]:
        return _make_effect[RegionalText, _extract_scalar_text, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_blob[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[RegionAllocation, SqlError, R]:
        return _make_effect[RegionAllocation, _extract_scalar_blob, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def first[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Optional[SqlRowSet], SqlError, R]:
        return _make_effect[Optional[SqlRowSet], _extract_first_row, R](
            construction,
            _SqlOpCapture(
                _OP_FIRST_ROW,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def first_decoded[
        Dec: RowDecoder, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Optional[Dec.Output], SqlError, R]:
        return _make_effect[
            Optional[Dec.Output], _extract_first_decoded[Dec], R
        ](
            construction,
            _SqlOpCapture(
                _OP_FIRST_ROW,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def query_rows[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlRowSet, SqlError, R]:
        return _make_effect[SqlRowSet, _extract_rows, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def query_decoded[
        Dec: RowDecoder, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[List[Dec.Output], SqlError, R]:
        return _make_effect[List[Dec.Output], _extract_query_decoded[Dec], R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def batch[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var batch: SqlBatch,
    ) -> Effect[UInt64, SqlError, R]:
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_BATCH,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                batch=batch^,
            ),
        )

    def batch_with_results[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var batch: SqlBatch,
    ) -> Effect[SqlBatchResultSet, SqlError, R]:
        return _make_effect[SqlBatchResultSet, _extract_batch_results, R](
            construction,
            _SqlOpCapture(
                _OP_BATCH_RESULTS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                batch=batch^,
            ),
        )

    def open_cursor[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlCursorLease, SqlError, R]:
        return _make_effect[SqlCursorLease, _extract_cursor_lease, R](
            construction,
            _SqlOpCapture(
                _OP_CURSOR_OPEN,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def fold_rows[
        Step: SqlRowFoldStep, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
        var initial: Step.Acc,
        var ctx: Step.Ctx,
    ) -> Effect[Step.Acc, SqlError, R]:
        return Effect[Step.Acc, SqlError, R].pending_once_reason_with_storage[
            _FoldRowsCap[Step],
            _FoldRowsPendingOp[Step],
            _make_fold_rows_op[Step, R],
        ](
            construction,
            _FoldRowsCap[Step](
                self._client_handle,
                self._handle,
                stmt^,
                initial^,
                ctx^,
            ),
        )

    def begin_transaction[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        mode: SqlTransactionMode = SqlTransactionMode.immediate,
    ) -> Effect[SqlTransactionLease, SqlError, R]:
        """Begin a typed Turso transaction (`.deferred`, `.immediate`, `.exclusive`, or MVCC `.concurrent`)."""
        return _make_effect[SqlTransactionLease, _extract_tx_lease, R](
            construction,
            _SqlOpCapture(
                _OP_TX_BEGIN_MODE,
                self._client_handle,
                aux_handle=self._handle,
                arg_u8=mode.wire_code(),
            ),
        )

    def close[
        R: HasMemory & Deinitable
    ](deinit self, construction: EffectConstruction[SqlError, R]) -> Effect[
        NoneType, SqlError, R
    ]:
        """Linearly consume and close this session asynchronously, settling cleanup in `sql.cleanup`."""
        var ch = self._client_handle
        var h = self._handle
        return _make_effect[NoneType, _extract_unit, R](
            construction,
            _SqlOpCapture(
                _OP_SESSION_CLOSE,
                ch,
                aux_handle=h,
                one_shot=True,
                owns_session_handle=True,
            ),
        )


struct SqlSessionLease(Movable, UnsafeAuditedCapture):
    """Single-take `Deinitable` carrier delivering linear `SqlSession` across `Effect` boundaries."""

    var _client_handle: c_size_t
    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, client_handle: c_size_t, handle: c_size_t):
        self._client_handle = client_handle
        self._handle = handle

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            ffi_sql_session_destroy(self._handle)

    def take(deinit self) raises SqlError -> SqlSession:
        var ch = self._client_handle
        var h = self._handle
        if h == c_size_t(0):
            raise SqlError.consumed()
        return SqlSession(ch, h)


# ---------------------------------------------------------------------------
# Linear `SqlTransaction` (`not Deinitable else "..."`) + `SqlTransactionLease`
# ---------------------------------------------------------------------------


struct SqlTransaction(
    Movable,
    UnsafeAuditedCapture,
    not Deinitable else (
        "SqlTransaction is linear and must be settled via commit(c) or"
        " rollback(c) (or scoped via with_transaction_effect)"
    ),
):
    """Linear Turso transaction handle (`Deferred`, `Immediate`, `Exclusive`, or MVCC `Concurrent`).

    Cannot be copied or silently dropped: caller MUST settle via `tx^.commit(c)` or
    `tx^.rollback(c)`. `CommitOutcomeUnknown` is preserved distinctly and NEVER collapsed
    into ordinary rollback.
    """

    var _client_handle: c_size_t
    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, client_handle: c_size_t, handle: c_size_t):
        self._client_handle = client_handle
        self._handle = handle

    def raw_handle(self) -> c_size_t:
        return self._handle

    def raw_client_handle(self) -> c_size_t:
        return self._client_handle

    def _take_for_scoped_finalizer(deinit self) -> c_size_t:
        return self._handle

    def borrow_ref(self) -> SqlTransactionRef:
        """Create a non-owning query/savepoint view strictly valid while this transaction is active.

        Does NOT expose `commit`, `rollback`, or destructive drop: lifecycle ownership stays
        exclusively with the enclosing linear `SqlTransaction` / `with_transaction_effect`.
        """
        return SqlTransactionRef(self._client_handle, self._handle)

    def execute[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[UInt64, SqlError, R]:
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_EXECUTE,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_i64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Int64, SqlError, R]:
        return _make_effect[Int64, _extract_i64, R](
            construction,
            _SqlOpCapture(
                _OP_SCALAR_I64,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_f64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Float64, SqlError, R]:
        return _make_effect[Float64, _extract_f64, R](
            construction,
            _SqlOpCapture(
                _OP_SCALAR_F64,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_text[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[RegionalText, SqlError, R]:
        return _make_effect[RegionalText, _extract_scalar_text, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_blob[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[RegionAllocation, SqlError, R]:
        return _make_effect[RegionAllocation, _extract_scalar_blob, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def first[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Optional[SqlRowSet], SqlError, R]:
        return _make_effect[Optional[SqlRowSet], _extract_first_row, R](
            construction,
            _SqlOpCapture(
                _OP_FIRST_ROW,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def first_decoded[
        Dec: RowDecoder, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Optional[Dec.Output], SqlError, R]:
        return _make_effect[
            Optional[Dec.Output], _extract_first_decoded[Dec], R
        ](
            construction,
            _SqlOpCapture(
                _OP_FIRST_ROW,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def query_rows[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlRowSet, SqlError, R]:
        return _make_effect[SqlRowSet, _extract_rows, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def query_decoded[
        Dec: RowDecoder, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[List[Dec.Output], SqlError, R]:
        return _make_effect[List[Dec.Output], _extract_query_decoded[Dec], R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def batch[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var batch: SqlBatch,
    ) -> Effect[UInt64, SqlError, R]:
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_BATCH,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                batch=batch^,
            ),
        )

    def batch_with_results[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var batch: SqlBatch,
    ) -> Effect[SqlBatchResultSet, SqlError, R]:
        return _make_effect[SqlBatchResultSet, _extract_batch_results, R](
            construction,
            _SqlOpCapture(
                _OP_BATCH_RESULTS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                batch=batch^,
            ),
        )

    def open_cursor[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlCursorLease, SqlError, R]:
        return _make_effect[SqlCursorLease, _extract_cursor_lease, R](
            construction,
            _SqlOpCapture(
                _OP_CURSOR_OPEN,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def fold_rows[
        Step: SqlRowFoldStep, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
        var initial: Step.Acc,
        var ctx: Step.Ctx,
    ) -> Effect[Step.Acc, SqlError, R]:
        return Effect[Step.Acc, SqlError, R].pending_once_reason_with_storage[
            _FoldRowsCap[Step],
            _FoldRowsPendingOp[Step],
            _make_fold_rows_op[Step, R],
        ](
            construction,
            _FoldRowsCap[Step](
                self._client_handle,
                self._handle,
                stmt^,
                initial^,
                ctx^,
            ),
        )

    def savepoint[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        SqlSavepointLease, SqlError, R
    ]:
        return _make_effect[SqlSavepointLease, _extract_savepoint_lease, R](
            construction,
            _SqlOpCapture(
                _OP_SP_BEGIN,
                self._client_handle,
                aux_handle=self._handle,
            ),
        )

    def commit[
        R: HasMemory & Deinitable
    ](deinit self, construction: EffectConstruction[SqlError, R]) -> Effect[
        NoneType, SqlError, R
    ]:
        """Linearly consume and commit this transaction (preserves `CommitOutcomeUnknown`)."""
        var ch = self._client_handle
        var h = self._handle
        return _make_effect[NoneType, _extract_unit, R](
            construction,
            _SqlOpCapture(
                _OP_TX_COMMIT,
                ch,
                aux_handle=h,
                one_shot=True,
                owns_session_handle=True,
            ),
        )

    def rollback[
        R: HasMemory & Deinitable
    ](deinit self, construction: EffectConstruction[SqlError, R]) -> Effect[
        NoneType, SqlError, R
    ]:
        """Linearly consume and roll back this transaction."""
        var ch = self._client_handle
        var h = self._handle
        return _make_effect[NoneType, _extract_unit, R](
            construction,
            _SqlOpCapture(
                _OP_TX_ROLLBACK,
                ch,
                aux_handle=h,
                one_shot=True,
                owns_session_handle=True,
            ),
        )


struct SqlTransactionRef(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Non-owning scoped view over an active linear `SqlTransaction` (queries & savepoints only).

    Cannot commit, roll back, or drop the underlying transaction handle: lifecycle authority
    remains strictly with the owning `with_transaction_effect` / `mer_tm` `ensuring_with_storage`
    finalizer.
    """

    var _client_handle: c_size_t
    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, client_handle: c_size_t, handle: c_size_t):
        self._client_handle = client_handle
        self._handle = handle

    def execute[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[UInt64, SqlError, R]:
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_EXECUTE,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_i64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Int64, SqlError, R]:
        return _make_effect[Int64, _extract_i64, R](
            construction,
            _SqlOpCapture(
                _OP_SCALAR_I64,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_f64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Float64, SqlError, R]:
        return _make_effect[Float64, _extract_f64, R](
            construction,
            _SqlOpCapture(
                _OP_SCALAR_F64,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_text[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[RegionalText, SqlError, R]:
        return _make_effect[RegionalText, _extract_scalar_text, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_blob[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[RegionAllocation, SqlError, R]:
        return _make_effect[RegionAllocation, _extract_scalar_blob, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def first[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Optional[SqlRowSet], SqlError, R]:
        return _make_effect[Optional[SqlRowSet], _extract_first_row, R](
            construction,
            _SqlOpCapture(
                _OP_FIRST_ROW,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def first_decoded[
        Dec: RowDecoder, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Optional[Dec.Output], SqlError, R]:
        return _make_effect[
            Optional[Dec.Output], _extract_first_decoded[Dec], R
        ](
            construction,
            _SqlOpCapture(
                _OP_FIRST_ROW,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def query_rows[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlRowSet, SqlError, R]:
        return _make_effect[SqlRowSet, _extract_rows, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def query_decoded[
        Dec: RowDecoder, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[List[Dec.Output], SqlError, R]:
        return _make_effect[List[Dec.Output], _extract_query_decoded[Dec], R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def batch[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var batch: SqlBatch,
    ) -> Effect[UInt64, SqlError, R]:
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_BATCH,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                batch=batch^,
            ),
        )

    def batch_with_results[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var batch: SqlBatch,
    ) -> Effect[SqlBatchResultSet, SqlError, R]:
        return _make_effect[SqlBatchResultSet, _extract_batch_results, R](
            construction,
            _SqlOpCapture(
                _OP_BATCH_RESULTS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                batch=batch^,
            ),
        )

    def open_cursor[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlCursorLease, SqlError, R]:
        return _make_effect[SqlCursorLease, _extract_cursor_lease, R](
            construction,
            _SqlOpCapture(
                _OP_CURSOR_OPEN,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def fold_rows[
        Step: SqlRowFoldStep, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
        var initial: Step.Acc,
        var ctx: Step.Ctx,
    ) -> Effect[Step.Acc, SqlError, R]:
        return Effect[Step.Acc, SqlError, R].pending_once_reason_with_storage[
            _FoldRowsCap[Step],
            _FoldRowsPendingOp[Step],
            _make_fold_rows_op[Step, R],
        ](
            construction,
            _FoldRowsCap[Step](
                self._client_handle,
                self._handle,
                stmt^,
                initial^,
                ctx^,
            ),
        )

    def savepoint[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        SqlSavepointLease, SqlError, R
    ]:
        return _make_effect[SqlSavepointLease, _extract_savepoint_lease, R](
            construction,
            _SqlOpCapture(
                _OP_SP_BEGIN,
                self._client_handle,
                aux_handle=self._handle,
            ),
        )


struct SqlTransactionLease(Movable, UnsafeAuditedCapture):
    """Single-take `Deinitable` carrier delivering linear `SqlTransaction` across `Effect` boundaries."""

    var _client_handle: c_size_t
    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, client_handle: c_size_t, handle: c_size_t):
        self._client_handle = client_handle
        self._handle = handle

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            ffi_sql_session_destroy(self._handle)

    def take(deinit self) raises SqlError -> SqlTransaction:
        var ch = self._client_handle
        var h = self._handle
        if h == c_size_t(0):
            raise SqlError.consumed()
        return SqlTransaction(ch, h)


struct SqlTransactionBorrow(Copyable, Movable, UnsafeAuditedCapture):
    """Non-owning scoped query/savepoint handle borrowed from a live linear `SqlTransaction`.

    Exposes ONLY query, batch, cursor, fold, and nested savepoint operations — NEVER
    `commit()` or `rollback()` — so scoped transaction managers (such as `@mpkgs/mer`'s
    `mer_tm`) retain sole linear ownership of transaction settlement inside `ensuring_with_storage`.
    """

    var _client_handle: c_size_t
    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, client_handle: c_size_t, handle: c_size_t):
        self._client_handle = client_handle
        self._handle = handle

    def __init__(out self, *, copy: Self):
        self._client_handle = copy._client_handle
        self._handle = copy._handle

    @staticmethod
    def from_transaction(tx: SqlTransaction) -> Self:
        return Self(tx._client_handle, tx._handle)

    def is_valid(self) -> Bool:
        return self._handle != c_size_t(0) and self._client_handle != c_size_t(0)

    def invalidate(mut self):
        self._handle = c_size_t(0)

    def execute[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[UInt64, SqlError, R]:
        if not self.is_valid():
            _ = stmt^
            return _fail_sql[UInt64, R](construction, SqlError.consumed())
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_EXECUTE,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_i64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Int64, SqlError, R]:
        if not self.is_valid():
            _ = stmt^
            return _fail_sql[Int64, R](construction, SqlError.consumed())
        return _make_effect[Int64, _extract_i64, R](
            construction,
            _SqlOpCapture(
                _OP_SCALAR_I64,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_f64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Float64, SqlError, R]:
        if not self.is_valid():
            _ = stmt^
            return _fail_sql[Float64, R](construction, SqlError.consumed())
        return _make_effect[Float64, _extract_f64, R](
            construction,
            _SqlOpCapture(
                _OP_SCALAR_F64,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_text[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[RegionalText, SqlError, R]:
        if not self.is_valid():
            _ = stmt^
            return _fail_sql[RegionalText, R](construction, SqlError.consumed())
        return _make_effect[RegionalText, _extract_scalar_text, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_blob[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[RegionAllocation, SqlError, R]:
        if not self.is_valid():
            _ = stmt^
            return _fail_sql[RegionAllocation, R](
                construction, SqlError.consumed()
            )
        return _make_effect[RegionAllocation, _extract_scalar_blob, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def first[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Optional[SqlRowSet], SqlError, R]:
        if not self.is_valid():
            _ = stmt^
            return _fail_sql[Optional[SqlRowSet], R](
                construction, SqlError.consumed()
            )
        return _make_effect[Optional[SqlRowSet], _extract_first_row, R](
            construction,
            _SqlOpCapture(
                _OP_FIRST_ROW,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def first_decoded[
        Dec: RowDecoder, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Optional[Dec.Output], SqlError, R]:
        if not self.is_valid():
            _ = stmt^
            return _fail_sql[Optional[Dec.Output], R](
                construction, SqlError.consumed()
            )
        return _make_effect[
            Optional[Dec.Output], _extract_first_decoded[Dec], R
        ](
            construction,
            _SqlOpCapture(
                _OP_FIRST_ROW,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def query_rows[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlRowSet, SqlError, R]:
        if not self.is_valid():
            _ = stmt^
            return _fail_sql[SqlRowSet, R](construction, SqlError.consumed())
        return _make_effect[SqlRowSet, _extract_rows, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def query_decoded[
        Dec: RowDecoder, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[List[Dec.Output], SqlError, R]:
        if not self.is_valid():
            _ = stmt^
            return _fail_sql[List[Dec.Output], R](
                construction, SqlError.consumed()
            )
        return _make_effect[List[Dec.Output], _extract_query_decoded[Dec], R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def batch[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var batch: SqlBatch,
    ) -> Effect[UInt64, SqlError, R]:
        if not self.is_valid():
            _ = batch^
            return _fail_sql[UInt64, R](construction, SqlError.consumed())
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_BATCH,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                batch=batch^,
            ),
        )

    def batch_with_results[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var batch: SqlBatch,
    ) -> Effect[SqlBatchResultSet, SqlError, R]:
        if not self.is_valid():
            _ = batch^
            return _fail_sql[SqlBatchResultSet, R](
                construction, SqlError.consumed()
            )
        return _make_effect[SqlBatchResultSet, _extract_batch_results, R](
            construction,
            _SqlOpCapture(
                _OP_BATCH_RESULTS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                batch=batch^,
            ),
        )

    def open_cursor[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlCursorLease, SqlError, R]:
        if not self.is_valid():
            _ = stmt^
            return _fail_sql[SqlCursorLease, R](
                construction, SqlError.consumed()
            )
        return _make_effect[SqlCursorLease, _extract_cursor_lease, R](
            construction,
            _SqlOpCapture(
                _OP_CURSOR_OPEN,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def fold_rows[
        Step: SqlRowFoldStep, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
        var initial: Step.Acc,
        var ctx: Step.Ctx,
    ) -> Effect[Step.Acc, SqlError, R]:
        if not self.is_valid():
            _ = stmt^
            _ = initial^
            _ = ctx^
            return _fail_sql[Step.Acc, R](construction, SqlError.consumed())
        return Effect[Step.Acc, SqlError, R].pending_once_reason_with_storage[
            _FoldRowsCap[Step],
            _FoldRowsPendingOp[Step],
            _make_fold_rows_op[Step, R],
        ](
            construction,
            _FoldRowsCap[Step](
                self._client_handle,
                self._handle,
                stmt^,
                initial^,
                ctx^,
            ),
        )

    def savepoint[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        SqlSavepointLease, SqlError, R
    ]:
        if not self.is_valid():
            return _fail_sql[SqlSavepointLease, R](
                construction, SqlError.consumed()
            )
        return _make_effect[SqlSavepointLease, _extract_savepoint_lease, R](
            construction,
            _SqlOpCapture(
                _OP_SP_BEGIN,
                self._client_handle,
                aux_handle=self._handle,
            ),
        )


# ---------------------------------------------------------------------------
# Linear `SqlSavepoint` (`not Deinitable else "..."`) + `SqlSavepointLease`
# ---------------------------------------------------------------------------


struct SqlSavepoint(
    Movable,
    UnsafeAuditedCapture,
    not Deinitable else (
        "SqlSavepoint is linear and must be settled via release(c) or"
        " rollback_to(c) (or scoped via with_savepoint_effect)"
    ),
):
    """Linear nested savepoint handle with consuming `release` and `rollback_to`."""

    var _client_handle: c_size_t
    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, client_handle: c_size_t, handle: c_size_t):
        self._client_handle = client_handle
        self._handle = handle

    def raw_handle(self) -> c_size_t:
        return self._handle

    def raw_client_handle(self) -> c_size_t:
        return self._client_handle

    def _take_for_scoped_finalizer(deinit self) -> c_size_t:
        return self._handle

    def execute[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[UInt64, SqlError, R]:
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_EXECUTE,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_i64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Int64, SqlError, R]:
        return _make_effect[Int64, _extract_i64, R](
            construction,
            _SqlOpCapture(
                _OP_SCALAR_I64,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_f64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Float64, SqlError, R]:
        return _make_effect[Float64, _extract_f64, R](
            construction,
            _SqlOpCapture(
                _OP_SCALAR_F64,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_text[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[RegionalText, SqlError, R]:
        return _make_effect[RegionalText, _extract_scalar_text, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_blob[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[RegionAllocation, SqlError, R]:
        return _make_effect[RegionAllocation, _extract_scalar_blob, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def first[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Optional[SqlRowSet], SqlError, R]:
        return _make_effect[Optional[SqlRowSet], _extract_first_row, R](
            construction,
            _SqlOpCapture(
                _OP_FIRST_ROW,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def first_decoded[
        Dec: RowDecoder, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Optional[Dec.Output], SqlError, R]:
        return _make_effect[
            Optional[Dec.Output], _extract_first_decoded[Dec], R
        ](
            construction,
            _SqlOpCapture(
                _OP_FIRST_ROW,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def query_rows[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlRowSet, SqlError, R]:
        return _make_effect[SqlRowSet, _extract_rows, R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def query_decoded[
        Dec: RowDecoder, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[List[Dec.Output], SqlError, R]:
        return _make_effect[List[Dec.Output], _extract_query_decoded[Dec], R](
            construction,
            _SqlOpCapture(
                _OP_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def batch[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var batch: SqlBatch,
    ) -> Effect[UInt64, SqlError, R]:
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_BATCH,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                batch=batch^,
            ),
        )

    def batch_with_results[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var batch: SqlBatch,
    ) -> Effect[SqlBatchResultSet, SqlError, R]:
        return _make_effect[SqlBatchResultSet, _extract_batch_results, R](
            construction,
            _SqlOpCapture(
                _OP_BATCH_RESULTS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                batch=batch^,
            ),
        )

    def open_cursor[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlCursorLease, SqlError, R]:
        return _make_effect[SqlCursorLease, _extract_cursor_lease, R](
            construction,
            _SqlOpCapture(
                _OP_CURSOR_OPEN,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def fold_rows[
        Step: SqlRowFoldStep, R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
        var initial: Step.Acc,
        var ctx: Step.Ctx,
    ) -> Effect[Step.Acc, SqlError, R]:
        return Effect[Step.Acc, SqlError, R].pending_once_reason_with_storage[
            _FoldRowsCap[Step],
            _FoldRowsPendingOp[Step],
            _make_fold_rows_op[Step, R],
        ](
            construction,
            _FoldRowsCap[Step](
                self._client_handle,
                self._handle,
                stmt^,
                initial^,
                ctx^,
            ),
        )

    def savepoint[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        SqlSavepointLease, SqlError, R
    ]:
        return _make_effect[SqlSavepointLease, _extract_savepoint_lease, R](
            construction,
            _SqlOpCapture(
                _OP_SP_BEGIN,
                self._client_handle,
                aux_handle=self._handle,
            ),
        )

    def release[
        R: HasMemory & Deinitable
    ](deinit self, construction: EffectConstruction[SqlError, R]) -> Effect[
        NoneType, SqlError, R
    ]:
        """Linearly consume and release this savepoint."""
        var ch = self._client_handle
        var h = self._handle
        return _make_effect[NoneType, _extract_unit, R](
            construction,
            _SqlOpCapture(
                _OP_SP_RELEASE,
                ch,
                aux_handle=h,
                one_shot=True,
                owns_session_handle=True,
            ),
        )

    def rollback_to[
        R: HasMemory & Deinitable
    ](deinit self, construction: EffectConstruction[SqlError, R]) -> Effect[
        NoneType, SqlError, R
    ]:
        """Linearly consume and roll back to this savepoint."""
        var ch = self._client_handle
        var h = self._handle
        return _make_effect[NoneType, _extract_unit, R](
            construction,
            _SqlOpCapture(
                _OP_SP_ROLLBACK_TO,
                ch,
                aux_handle=h,
                one_shot=True,
                owns_session_handle=True,
            ),
        )


struct SqlSavepointLease(Movable, UnsafeAuditedCapture):
    """Single-take `Deinitable` carrier delivering linear `SqlSavepoint` across `Effect` boundaries."""

    var _client_handle: c_size_t
    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, client_handle: c_size_t, handle: c_size_t):
        self._client_handle = client_handle
        self._handle = handle

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            ffi_sql_session_destroy(self._handle)

    def take(deinit self) raises SqlError -> SqlSavepoint:
        var ch = self._client_handle
        var h = self._handle
        if h == c_size_t(0):
            raise SqlError.consumed()
        return SqlSavepoint(ch, h)


# ---------------------------------------------------------------------------
# Streaming Incremental `SqlCursor` + `fold_rows_effect`
# ---------------------------------------------------------------------------


struct SqlCursor(
    Movable,
    UnsafeAuditedCapture,
    not Deinitable else (
        "SqlCursor is linear and must be closed asynchronously via close(c)"
    ),
):
    """Linear streaming incremental cursor holding at most 1 live row in `sql.row_lanes`."""

    var _client_handle: c_size_t
    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, client_handle: c_size_t, handle: c_size_t):
        self._client_handle = client_handle
        self._handle = handle

    def raw_handle(self) -> c_size_t:
        return self._handle

    def next[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        Bool, SqlError, R
    ]:
        """Advance to the next row (`True` if a row is ready, `False` on EOF)."""
        return _make_effect[Bool, _extract_bool, R](
            construction,
            _SqlOpCapture(
                _OP_CURSOR_NEXT,
                self._client_handle,
                aux_handle=self._handle,
            ),
        )

    def current_row(
        ref self,
    ) raises SqlError -> BorrowedCursorRow[origin_of(self)]:
        if self._handle == c_size_t(0):
            raise SqlError.row_absent()
        return BorrowedCursorRow[origin_of(self)](self._handle)

    def close[
        R: HasMemory & Deinitable
    ](deinit self, construction: EffectConstruction[SqlError, R]) -> Effect[
        NoneType, SqlError, R
    ]:
        var ch = self._client_handle
        var h = self._handle
        return _make_effect[NoneType, _extract_unit, R](
            construction,
            _SqlOpCapture(
                _OP_CURSOR_CLOSE,
                ch,
                aux_handle=h,
                one_shot=True,
                owns_cursor_handle=True,
            ),
        )


struct SqlCursorLease(Movable, UnsafeAuditedCapture):
    """Single-take `Deinitable` carrier delivering linear `SqlCursor` across `Effect` boundaries."""

    var _client_handle: c_size_t
    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, client_handle: c_size_t, handle: c_size_t):
        self._client_handle = client_handle
        self._handle = handle

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            ffi_sql_cursor_destroy(self._handle)

    def take(deinit self) raises SqlError -> SqlCursor:
        var ch = self._client_handle
        var h = self._handle
        if h == c_size_t(0):
            raise SqlError.consumed()
        return SqlCursor(ch, h)


# ---------------------------------------------------------------------------
# Linear `DownPlan` & `SqlRecoverySession` (`not Deinitable else "..."`)
# ---------------------------------------------------------------------------


struct DownPlan(
    Movable,
    UnsafeAuditedCapture,
    not Deinitable else (
        "DownPlan is linear and must be consumed via migrator.down(c, plan^)"
        " or explicitly discarded via discard()"
    ),
):
    """Linear preflighted downgrade plan from `SqlMigrator.plan_down`."""

    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, handle: c_size_t):
        self._handle = handle

    def len(self) -> Int:
        if self._handle == c_size_t(0):
            return 0
        return Int(ffi_sql_down_plan_len(self._handle))

    def is_empty(self) -> Bool:
        return self.len() == 0

    def version_at(self, idx: Int) raises SqlError -> Int64:
        """Return the migration version at `idx` in rollback order."""
        if idx < 0 or idx >= self.len():
            raise SqlError.row_absent()
        var v = Int64(0)
        var st = ffi_sql_down_plan_version_at(self._handle, c_size_t(idx), v)
        if st != SQL_OK:
            raise SqlError.from_status(st)
        return v

    def versions(self) raises SqlError -> List[Int64]:
        """Return migration versions scheduled for rollback in rollback order."""
        var n = self.len()
        var out = List[Int64](capacity=n)
        for i in range(n):
            var v = Int64(0)
            var st = ffi_sql_down_plan_version_at(
                self._handle, c_size_t(i), v
            )
            if st != SQL_OK:
                raise SqlError.from_status(st)
            out.append(v)
        return out^

    def discard(deinit self):
        """Explicitly discard an unexecuted `DownPlan`, releasing its regional slot."""
        if self._handle != c_size_t(0):
            ffi_sql_down_plan_destroy(self._handle)

    def _consume_handle(deinit self) -> c_size_t:
        return self._handle


struct DownPlanLease(Movable, UnsafeAuditedCapture):
    """Single-take `Deinitable` carrier delivering linear `DownPlan` across `Effect` boundaries."""

    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, handle: c_size_t):
        self._handle = handle

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            ffi_sql_down_plan_destroy(self._handle)

    def take(deinit self) raises SqlError -> DownPlan:
        var h = self._handle
        if h == c_size_t(0):
            raise SqlError.consumed()
        return DownPlan(h)


struct SqlRecoverySession(
    Movable,
    UnsafeAuditedCapture,
    not Deinitable else (
        "SqlRecoverySession is linear and must be settled via settle(c,"
        " decision) or explicitly aborted via discard()"
    ),
):
    """Linear locked-transaction recovery session inside `SqlMigrator::recover_effect`.

    Allows Mojo code to inspect `dirty_info()` and execute async SQL queries against the
    live exclusive migration recovery `SqlTransaction` before linearly settling with
    `RecoveryDecision.step_applied`, `.step_not_applied`, or `.abort`.
    """

    var _client_handle: c_size_t
    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, client_handle: c_size_t, handle: c_size_t):
        self._client_handle = client_handle
        self._handle = handle

    def dirty_info(self) raises SqlError -> DirtyMigrationInfo:
        var raw = CSqlDirtyMigrationInfo.zeroed()
        var st = ffi_sql_recovery_dirty_info(self._handle, raw)
        if st != SQL_OK:
            raise SqlError.from_status(st)
        return DirtyMigrationInfo.from_c(raw)

    def query_rows[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlRowSet, SqlError, R]:
        return _make_effect[SqlRowSet, _extract_rows, R](
            construction,
            _SqlOpCapture(
                _OP_RECOVERY_QUERY_ROWS,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def scalar_i64[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[Int64, SqlError, R]:
        return _make_effect[Int64, _extract_i64, R](
            construction,
            _SqlOpCapture(
                _OP_RECOVERY_SCALAR_I64,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def execute[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[UInt64, SqlError, R]:
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_RECOVERY_EXECUTE,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    def settle[
        R: HasMemory & Deinitable
    ](
        deinit self,
        construction: EffectConstruction[SqlError, R],
        decision: RecoveryDecision,
    ) -> Effect[NoneType, SqlError, R]:
        """Linearly consume and settle this locked recovery transaction with `decision`."""
        var ch = self._client_handle
        var h = self._handle
        return _make_effect[NoneType, _extract_unit, R](
            construction,
            _SqlOpCapture(
                _OP_RECOVERY_SETTLE,
                ch,
                aux_handle=h,
                arg_u8=decision.wire_code(),
                one_shot=True,
                owns_recovery_handle=True,
            ),
        )

    def discard(deinit self):
        """Explicitly abort and release this recovery session without committing."""
        if self._handle != c_size_t(0):
            ffi_sql_recovery_destroy(self._handle)

    def _take_for_scoped_finalizer(deinit self) -> c_size_t:
        return self._handle


struct SqlRecoveryLease(Movable, UnsafeAuditedCapture):
    """Single-take `Deinitable` carrier delivering linear `SqlRecoverySession`."""

    var _client_handle: c_size_t
    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, client_handle: c_size_t, handle: c_size_t):
        self._client_handle = client_handle
        self._handle = handle

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            ffi_sql_recovery_destroy(self._handle)

    def take(deinit self) raises SqlError -> SqlRecoverySession:
        var ch = self._client_handle
        var h = self._handle
        if h == c_size_t(0):
            raise SqlError.consumed()
        return SqlRecoverySession(ch, h)


# ---------------------------------------------------------------------------
# Full `SqlMigrator` (`initialize`, `plan_up`, `up`, `plan_down`, `down`,
# `inspect_dirty_effect`, `recover`, `begin_recovery`, `allow_local_maintenance`)
# ---------------------------------------------------------------------------


struct SqlMigrator(Movable, UnsafeAuditedCapture):
    """Validated checksummed schema migrator backed by untouched `effect_sql::SqlMigrator`."""

    var _client_handle: c_size_t
    var _handle: c_size_t
    var _client_keepalive: SqlClient

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        client_handle: c_size_t,
        handle: c_size_t,
        var client_keepalive: SqlClient,
    ):
        self._client_handle = client_handle
        self._handle = handle
        self._client_keepalive = client_keepalive^

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            ffi_sql_migrator_destroy(self._handle)

    @staticmethod
    def create(
        client: SqlClient,
        journal_name: StaticString,
        steps: List[MigrationStep],
        allow_local_maintenance: Bool = False,
    ) raises SqlError -> Self:
        var keepalive: SqlClient
        try:
            keepalive = client.try_clone()
        except err:
            raise SqlError.from_memory(err)
        var n = len(steps)
        var c_entries: PreparedValues[CSqlMigrationEntry]
        try:
            c_entries = PreparedValues[CSqlMigrationEntry](
                keepalive._owner.value().control_memory, n
            )
            for i in range(n):
                c_entries.append(
                    CSqlMigrationEntry(
                        steps[i].version,
                        UInt8(1) if steps[i].no_tx else UInt8(0),
                        0,
                        0,
                        0,
                        0,
                        0,
                        0,
                        0,
                        CMojoSlice.from_span(steps[i].name.as_bytes()),
                        CMojoSlice.from_span(steps[i].up_sql.as_bytes()),
                        CMojoSlice.from_span(steps[i].down_sql.as_bytes()),
                    )
                )
        except err:
            raise SqlError.from_memory(err)
        var entries_ptr = c_size_t(0)
        if n > 0:
            entries_ptr = c_size_t(Int(c_entries.as_span().unsafe_ptr()))
        var status = SQL_ERR_DEFECT
        var handle = ffi_sql_migrator_create_with_options(
            keepalive.raw_handle(),
            CMojoSlice.from_static(journal_name),
            entries_ptr,
            c_size_t(n),
            UInt8(1) if allow_local_maintenance else UInt8(0),
            status,
        )
        _ = c_entries^
        if handle == c_size_t(0) or status != SQL_OK:
            raise SqlError.from_status(status)
        return Self(keepalive.raw_handle(), handle, keepalive^)

    def initialize[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        NoneType, SqlError, R
    ]:
        return _make_effect[NoneType, _extract_unit, R](
            construction,
            _SqlOpCapture(
                _OP_MIGRATE_INIT,
                self._client_handle,
                aux_handle=self._handle,
            ),
        )

    def plan_up[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        List[Int64], SqlError, R
    ]:
        return _make_effect[List[Int64], _extract_version_list, R](
            construction,
            _SqlOpCapture(
                _OP_MIGRATE_PLAN_UP,
                self._client_handle,
                aux_handle=self._handle,
            ),
        )

    def migrate_up[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        UInt64, SqlError, R
    ]:
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_MIGRATE_UP,
                self._client_handle,
                aux_handle=self._handle,
            ),
        )

    def plan_down[
        R: HasMemory & Deinitable
    ](
        self, construction: EffectConstruction[SqlError, R], count: Int
    ) -> Effect[DownPlanLease, SqlError, R]:
        if count < 0:
            return _make_effect[DownPlanLease, _extract_down_plan_lease, R](
                construction,
                _SqlOpCapture(
                    _OP_MIGRATE_PLAN_DOWN,
                    self._client_handle,
                    aux_handle=self._handle,
                    init_error=SqlError.invalid(),
                ),
            )
        return _make_effect[DownPlanLease, _extract_down_plan_lease, R](
            construction,
            _SqlOpCapture(
                _OP_MIGRATE_PLAN_DOWN,
                self._client_handle,
                aux_handle=self._handle,
                arg_u64=UInt64(count),
            ),
        )

    def down[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var plan: DownPlan,
    ) -> Effect[UInt64, SqlError, R]:
        """Linearly consume a preflighted `DownPlan` and execute its rollback steps."""
        var plan_h = plan^._consume_handle()
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_MIGRATE_DOWN_PLAN,
                self._client_handle,
                aux_handle=self._handle,
                arg_u64=UInt64(Int(plan_h)),
                one_shot=True,
                owns_down_plan_handle=True,
            ),
        )

    def migrate_down[
        R: HasMemory & Deinitable
    ](
        self, construction: EffectConstruction[SqlError, R], count: Int
    ) -> Effect[UInt64, SqlError, R]:
        if count < 0:
            return _make_effect[UInt64, _extract_u64, R](
                construction,
                _SqlOpCapture(
                    _OP_MIGRATE_DOWN,
                    self._client_handle,
                    aux_handle=self._handle,
                    init_error=SqlError.invalid(),
                ),
            )
        return _make_effect[UInt64, _extract_u64, R](
            construction,
            _SqlOpCapture(
                _OP_MIGRATE_DOWN,
                self._client_handle,
                aux_handle=self._handle,
                arg_u64=UInt64(count),
            ),
        )

    def inspect_dirty_effect[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        DirtyMigrationInfo, SqlError, R
    ]:
        """Non-blocking async inspection of dirty migration state."""
        return _make_effect[DirtyMigrationInfo, _extract_dirty_info, R](
            construction,
            _SqlOpCapture(
                _OP_MIGRATE_INSPECT_DIRTY,
                self._client_handle,
                aux_handle=self._handle,
            ),
        )

    def inspect_dirty(self) raises SqlError -> DirtyMigrationInfo:
        var raw = CSqlDirtyMigrationInfo.zeroed()
        var status = ffi_sql_migrator_inspect_dirty_blocking(self._handle, raw)
        if status != SQL_OK:
            raise SqlError.from_status(status)
        return DirtyMigrationInfo.from_c(raw)

    def recover[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        decision: RecoveryDecision,
    ) -> Effect[NoneType, SqlError, R]:
        return _make_effect[NoneType, _extract_unit, R](
            construction,
            _SqlOpCapture(
                _OP_MIGRATE_RECOVER,
                self._client_handle,
                aux_handle=self._handle,
                arg_u8=decision.wire_code(),
            ),
        )

    def begin_recovery[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        SqlRecoveryLease, SqlError, R
    ]:
        """Acquire a locked exclusive-transaction recovery session for async inspection."""
        return _make_effect[SqlRecoveryLease, _extract_recovery_lease, R](
            construction,
            _SqlOpCapture(
                _OP_MIGRATE_RECOVER_BEGIN,
                self._client_handle,
                aux_handle=self._handle,
            ),
        )


# ---------------------------------------------------------------------------
# Top-level Runtime Verification Helper
# ---------------------------------------------------------------------------


def verify_catalog_and_queries_effect[
    R: HasMemory & Deinitable
](
    client: SqlClient,
    construction: EffectConstruction[SqlError, R],
    var journal_name: String,
    var steps: List[MigrationStep],
    var queries: List[SqlVerificationQuery],
    verify_reversibility: Bool = True,
) -> Effect[SqlVerificationReport, SqlError, R]:
    """Run runtime `effect_sql::SqlVerifier` against an ephemeral `:memory:` Turso DB."""
    return client.verify_catalog_and_queries(
        construction, journal_name^, steps^, queries^, verify_reversibility
    )


# ---------------------------------------------------------------------------
# Scoped Async Resource Combinators on `ensuring_with_storage` (ZERO `Mutex`)
# ---------------------------------------------------------------------------


def _identity_sql_error(err: SqlError) -> SqlError:
    return err


struct _SqlSessionGuard(Movable, UnsafeAuditedCapture):
    """Ref-counted regional owner of a native `SqlSessionHandle*` (session, tx, or savepoint).

    Guarantees `ffi_sql_session_destroy` runs EXACTLY ONCE even when `ensuring_with_storage`
    refuses admission before its finalizer starts (zero leaks and zero double-free).
    """

    var handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, handle: c_size_t):
        self.handle = handle

    def __deinit__(deinit self):
        if self.handle != c_size_t(0):
            ffi_sql_session_destroy(self.handle)


def _guard_session_handle(
    storage: PreparedMemory, handle: c_size_t
) raises MemoryError -> SharedSlot[_SqlSessionGuard]:
    try:
        return (
            storage.reserve[_SqlSessionGuard]()
            .initialize(_SqlSessionGuard(handle))
            .share()
        )
    except err:
        if handle != c_size_t(0):
            ffi_sql_session_destroy(handle)
        raise err^


comptime _CLEANUP_SESSION_CLOSE = UInt8(0)
comptime _CLEANUP_TX_SETTLE = UInt8(1)
comptime _CLEANUP_SP_SETTLE = UInt8(2)


struct _ScopedCleanupCap(Movable, UnsafeAuditedCapture):
    var kind: UInt8
    var session_guard: SharedSlot[_SqlSessionGuard]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, kind: UInt8, var session_guard: SharedSlot[_SqlSessionGuard]
    ):
        self.kind = kind
        self.session_guard = session_guard^


struct _ScopedCleanupOp(PendingOperation, UnsafeAuditedCapture):
    """Non-blocking scoped async finalizer (`session.close`, `tx.commit`/`rollback`, or
    `savepoint.release`/`rollback_to`) preserving `CommitOutcomeUnknown` distinctly."""

    comptime A = NoneType
    comptime E = FailureReason[SqlError]

    var control_mem: PreparedMemory
    var kind: UInt8
    var should_commit: Bool
    var session_guard: SharedSlot[_SqlSessionGuard]
    var op_handle: c_size_t
    var wake_ctx: c_size_t
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var control_mem: PreparedMemory,
        kind: UInt8,
        should_commit: Bool,
        var session_guard: SharedSlot[_SqlSessionGuard],
    ):
        self.control_mem = control_mem^
        self.kind = kind
        self.should_commit = should_commit
        self.session_guard = session_guard^
        self.op_handle = c_size_t(0)
        self.wake_ctx = c_size_t(0)
        self.done = False

    def _release_op(mut self, cancel_op: Bool):
        if self.op_handle != c_size_t(0):
            if cancel_op:
                ffi_sql_op_cancel(self.op_handle)
            ffi_sql_op_destroy(self.op_handle)
            self.op_handle = c_size_t(0)
        if self.wake_ctx != c_size_t(0):
            unpin_and_drop[MojoWakeBox](self.wake_ctx)
            self.wake_ctx = c_size_t(0)

    def __deinit__(deinit self):
        self._release_op(cancel_op=True)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        var raw_h = self.session_guard.value().handle
        if raw_h == c_size_t(0):
            self.done = True
            return Outcome[Self.A, Self.E].success(None)
        if self.op_handle == c_size_t(0):
            try:
                var maybe_waker = context.arm_return_waker()
                self.wake_ctx = pin_in_memory[MojoWakeBox](
                    self.control_mem, MojoWakeBox(maybe_waker^)
                )
            except mem_err:
                self.done = True
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(mem_err))
                )
            var st = SQL_ERR_DEFECT
            if self.kind == _CLEANUP_SESSION_CLOSE:
                self.op_handle = ffi_sql_session_close_start(
                    raw_h, self.wake_ctx, wake_mojo_from_rust, st
                )
            elif self.kind == _CLEANUP_TX_SETTLE:
                if self.should_commit:
                    self.op_handle = ffi_sql_tx_commit_start(
                        raw_h, self.wake_ctx, wake_mojo_from_rust, st
                    )
                else:
                    self.op_handle = ffi_sql_tx_rollback_start(
                        raw_h, self.wake_ctx, wake_mojo_from_rust, st
                    )
            else:
                if self.should_commit:
                    self.op_handle = ffi_sql_savepoint_release_start(
                        raw_h, self.wake_ctx, wake_mojo_from_rust, st
                    )
                else:
                    self.op_handle = ffi_sql_savepoint_rollback_to_start(
                        raw_h, self.wake_ctx, wake_mojo_from_rust, st
                    )
            if self.op_handle == c_size_t(0) or st != SQL_OK:
                self.done = True
                self._release_op(cancel_op=False)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.expected(SqlError.from_status(st))
                )
        var outcome = CSqlOpOutcome.zeroed()
        var poll_res = ffi_sql_op_poll(self.op_handle, outcome)
        if poll_res == SQL_PENDING:
            try:
                var maybe_waker = context.arm_return_waker()
                if case .some(var w) = maybe_waker^:
                    pinned_ptr[MojoWakeBox](self.wake_ctx)[].install(w^)
            except mem_err:
                self.done = True
                self._release_op(cancel_op=True)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(mem_err))
                )
            return None
        self.done = True
        self._release_op(cancel_op=False)
        if outcome.status != SQL_OK:
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(_outcome_error(outcome))
            )
        return Outcome[Self.A, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _make_scoped_cleanup_op[
    R: HasMemory & Deinitable
](
    cap: _ScopedCleanupCap,
    primary: PrimaryOutcome[SqlError],
    mut env: R,
) raises FailureReason[SqlError] -> _ScopedCleanupOp:
    var mem: PreparedMemory
    var guard_clone: SharedSlot[_SqlSessionGuard]
    try:
        mem = env.memory().try_clone()
        guard_clone = cap.session_guard.try_clone()
    except err:
        raise FailureReason[SqlError].refused(Refusal.from_memory(err))
    var should_commit = (
        cap.kind != _CLEANUP_SESSION_CLOSE and primary.is_success()
    )
    return _ScopedCleanupOp(mem^, cap.kind, should_commit, guard_clone^)


struct _WithSessionCap[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    body_fn: def(
        var C, ref SqlSession, EffectConstruction[SqlError, R]
    ) thin -> Effect[A, SqlError, R],
](Movable, UnsafeAuditedCapture):
    var construction: EffectConstruction[SqlError, Self.R]
    var user_cap: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var construction: EffectConstruction[SqlError, Self.R],
        var user_cap: Self.C,
    ):
        self.construction = construction^
        self.user_cap = user_cap^

    def into_parts(
        deinit self,
    ) -> Tuple[EffectConstruction[SqlError, Self.R], Self.C]:
        return (self.construction^, self.user_cap^)


def _run_scoped_session_body[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    body_fn: def(
        var C, ref SqlSession, EffectConstruction[SqlError, R]
    ) thin -> Effect[A, SqlError, R],
](
    var cap: _WithSessionCap[C, A, R, body_fn],
    var lease: SqlSessionLease,
    mut env: R,
) -> Effect[A, SqlError, R]:
    _ = env
    var ch = lease._client_handle
    var sh = lease._handle
    lease._handle = c_size_t(0)
    var construction, user_cap = cap^.into_parts()
    var session_guard: SharedSlot[_SqlSessionGuard]
    try:
        session_guard = _guard_session_handle(construction.memory(), sh)
    except err:
        var on_mem = construction._on_memory
        _ = user_cap^
        return Effect[A, SqlError, R].refused(err^, on_mem)
    var sess = SqlSession(ch, sh)
    var body = body_fn(user_cap^, sess, construction)
    _ = sess^._take_for_scoped_finalizer()
    return ensuring_with_storage[
        _ScopedCleanupCap,
        A,
        SqlError,
        R,
        _ScopedCleanupOp,
        _make_scoped_cleanup_op[R],
    ](
        construction,
        body^,
        _ScopedCleanupCap(_CLEANUP_SESSION_CLOSE, session_guard^),
    )


def with_session_effect[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    body_fn: def(
        var C, ref SqlSession, EffectConstruction[SqlError, R]
    ) thin -> Effect[A, SqlError, R],
](
    construction: EffectConstruction[SqlError, R],
    client: SqlClient,
    var capture: C,
) -> Effect[A, SqlError, R]:
    """Acquire a pooled `SqlSession`, run `body_fn`, and guarantee async `session.close()`."""
    var c_clone: EffectConstruction[SqlError, R]
    try:
        c_clone = construction.try_clone()
    except err:
        _ = capture^
        return Effect[A, SqlError, R].refused(err^, construction._on_memory)
    return client.open_session(construction).flat_map_once_with_storage[
        _WithSessionCap[C, A, R, body_fn],
        A,
        _run_scoped_session_body[C, A, R, body_fn],
    ](construction, _WithSessionCap[C, A, R, body_fn](c_clone^, capture^))


struct _WithTxCap[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    body_fn: def(
        var C, ref SqlTransaction, EffectConstruction[SqlError, R]
    ) thin -> Effect[A, SqlError, R],
](Movable, UnsafeAuditedCapture):
    var construction: EffectConstruction[SqlError, Self.R]
    var user_cap: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var construction: EffectConstruction[SqlError, Self.R],
        var user_cap: Self.C,
    ):
        self.construction = construction^
        self.user_cap = user_cap^

    def into_parts(
        deinit self,
    ) -> Tuple[EffectConstruction[SqlError, Self.R], Self.C]:
        return (self.construction^, self.user_cap^)


def _run_scoped_tx_body[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    body_fn: def(
        var C, ref SqlTransaction, EffectConstruction[SqlError, R]
    ) thin -> Effect[A, SqlError, R],
](
    var cap: _WithTxCap[C, A, R, body_fn],
    var tx_lease: SqlTransactionLease,
    mut env: R,
) -> Effect[A, SqlError, R]:
    _ = env
    var ch = tx_lease._client_handle
    var th = tx_lease._handle
    tx_lease._handle = c_size_t(0)
    var construction, user_cap = cap^.into_parts()
    var session_guard: SharedSlot[_SqlSessionGuard]
    try:
        session_guard = _guard_session_handle(construction.memory(), th)
    except err:
        var on_mem = construction._on_memory
        _ = user_cap^
        return Effect[A, SqlError, R].refused(err^, on_mem)
    var tx = SqlTransaction(ch, th)
    var body = body_fn(user_cap^, tx, construction)
    _ = tx^._take_for_scoped_finalizer()
    return ensuring_with_storage[
        _ScopedCleanupCap,
        A,
        SqlError,
        R,
        _ScopedCleanupOp,
        _make_scoped_cleanup_op[R],
    ](
        construction,
        body^,
        _ScopedCleanupCap(_CLEANUP_TX_SETTLE, session_guard^),
    )


def with_session_transaction_effect[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    body_fn: def(
        var C, ref SqlTransaction, EffectConstruction[SqlError, R]
    ) thin -> Effect[A, SqlError, R],
](
    construction: EffectConstruction[SqlError, R],
    session: SqlSession,
    mode: SqlTransactionMode,
    var capture: C,
) -> Effect[A, SqlError, R]:
    """Begin transaction (`mode`) on an existing `SqlSession` and commit/rollback via `ensuring_with_storage`."""
    var c_clone: EffectConstruction[SqlError, R]
    try:
        c_clone = construction.try_clone()
    except err:
        _ = capture^
        return Effect[A, SqlError, R].refused(err^, construction._on_memory)
    return session.begin_transaction(
        construction, mode=mode
    ).flat_map_once_with_storage[
        _WithTxCap[C, A, R, body_fn],
        A,
        _run_scoped_tx_body[C, A, R, body_fn],
    ](construction, _WithTxCap[C, A, R, body_fn](c_clone^, capture^))


struct _WithFullTxOuterCap[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    body_fn: def(
        var C, ref SqlTransaction, EffectConstruction[SqlError, R]
    ) thin -> Effect[A, SqlError, R],
](Movable, UnsafeAuditedCapture):
    var mode: SqlTransactionMode
    var user_cap: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, mode: SqlTransactionMode, var user_cap: Self.C):
        self.mode = mode
        self.user_cap = user_cap^

    def into_parts(deinit self) -> Tuple[SqlTransactionMode, Self.C]:
        return (self.mode, self.user_cap^)


def _run_scoped_full_tx_in_session[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    body_fn: def(
        var C, ref SqlTransaction, EffectConstruction[SqlError, R]
    ) thin -> Effect[A, SqlError, R],
](
    var cap: _WithFullTxOuterCap[C, A, R, body_fn],
    ref session: SqlSession,
    construction: EffectConstruction[SqlError, R],
) -> Effect[A, SqlError, R]:
    var mode, user_cap = cap^.into_parts()
    return with_session_transaction_effect[C, A, R, body_fn](
        construction, session, mode, user_cap^
    )


def with_transaction_effect[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    body_fn: def(
        var C, ref SqlTransaction, EffectConstruction[SqlError, R]
    ) thin -> Effect[A, SqlError, R],
](
    construction: EffectConstruction[SqlError, R],
    client: SqlClient,
    mode: SqlTransactionMode,
    var capture: C,
) -> Effect[A, SqlError, R]:
    """Open session -> begin transaction (`mode`, e.g. Turso MVCC `.concurrent`) ->
    run `body_fn` -> commit on success (preserving `CommitOutcomeUnknown`) or rollback
    on any failure/interruption -> close session asynchronously via nested `ensuring_with_storage`.

    Even if `begin_transaction` itself fails, the outer `with_session_effect` guarantees
    asynchronous `session.close()` with zero leaked sessions.
    """
    return with_session_effect[
        _WithFullTxOuterCap[C, A, R, body_fn],
        A,
        R,
        _run_scoped_full_tx_in_session[C, A, R, body_fn],
    ](
        construction,
        client,
        _WithFullTxOuterCap[C, A, R, body_fn](mode, capture^),
    )


struct _WithSavepointCap[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    body_fn: def(
        var C, ref SqlSavepoint, EffectConstruction[SqlError, R]
    ) thin -> Effect[A, SqlError, R],
](Movable, UnsafeAuditedCapture):
    var construction: EffectConstruction[SqlError, Self.R]
    var user_cap: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var construction: EffectConstruction[SqlError, Self.R],
        var user_cap: Self.C,
    ):
        self.construction = construction^
        self.user_cap = user_cap^

    def into_parts(
        deinit self,
    ) -> Tuple[EffectConstruction[SqlError, Self.R], Self.C]:
        return (self.construction^, self.user_cap^)


def _run_scoped_sp_body[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    body_fn: def(
        var C, ref SqlSavepoint, EffectConstruction[SqlError, R]
    ) thin -> Effect[A, SqlError, R],
](
    var cap: _WithSavepointCap[C, A, R, body_fn],
    var sp_lease: SqlSavepointLease,
    mut env: R,
) -> Effect[A, SqlError, R]:
    _ = env
    var ch = sp_lease._client_handle
    var sph = sp_lease._handle
    sp_lease._handle = c_size_t(0)
    var construction, user_cap = cap^.into_parts()
    var session_guard: SharedSlot[_SqlSessionGuard]
    try:
        session_guard = _guard_session_handle(construction.memory(), sph)
    except err:
        var on_mem = construction._on_memory
        _ = user_cap^
        return Effect[A, SqlError, R].refused(err^, on_mem)
    var sp = SqlSavepoint(ch, sph)
    var body = body_fn(user_cap^, sp, construction)
    _ = sp^._take_for_scoped_finalizer()
    return ensuring_with_storage[
        _ScopedCleanupCap,
        A,
        SqlError,
        R,
        _ScopedCleanupOp,
        _make_scoped_cleanup_op[R],
    ](
        construction,
        body^,
        _ScopedCleanupCap(_CLEANUP_SP_SETTLE, session_guard^),
    )


def with_savepoint_effect[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    body_fn: def(
        var C, ref SqlSavepoint, EffectConstruction[SqlError, R]
    ) thin -> Effect[A, SqlError, R],
](
    construction: EffectConstruction[SqlError, R],
    tx: SqlTransaction,
    var capture: C,
) -> Effect[A, SqlError, R]:
    """Open nested savepoint -> run `body_fn` -> release on success or rollback_to on failure."""
    var c_clone: EffectConstruction[SqlError, R]
    try:
        c_clone = construction.try_clone()
    except err:
        _ = capture^
        return Effect[A, SqlError, R].refused(err^, construction._on_memory)
    return tx.savepoint(construction).flat_map_once_with_storage[
        _WithSavepointCap[C, A, R, body_fn],
        A,
        _run_scoped_sp_body[C, A, R, body_fn],
    ](construction, _WithSavepointCap[C, A, R, body_fn](c_clone^, capture^))


# ---------------------------------------------------------------------------
# Scoped Locked-Transaction Migration Recovery (`with_recovery_effect`)
# ---------------------------------------------------------------------------


trait SqlRecoveryAssessor:
    """Async inspector inside `with_recovery_effect` returning a `RecoveryDecision`."""

    comptime Ctx: Movable & Deinitable

    @staticmethod
    def assess[
        R: HasMemory & Deinitable
    ](
        var ctx: Self.Ctx,
        ref session: SqlRecoverySession,
        construction: EffectConstruction[SqlError, R],
    ) -> Effect[RecoveryDecision, SqlError, R]: ...


struct _PinnedRecoverySlotGuard(Movable, UnsafeAuditedCapture):
    """Owns a pinned `c_size_t` holding an unsettled `SqlRecoverySession*` in `control_memory`."""

    var box_handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, box_handle: c_size_t):
        self.box_handle = box_handle

    def __deinit__(deinit self):
        if self.box_handle != c_size_t(0):
            var raw = pinned_ptr[c_size_t](self.box_handle)[]
            if raw != c_size_t(0):
                ffi_sql_recovery_destroy(raw)
            unpin_and_drop[c_size_t](self.box_handle)


struct _RecoverySettleStepCap[R: HasMemory & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var construction: EffectConstruction[SqlError, Self.R]
    var client_handle: c_size_t
    var slot: SharedSlot[_PinnedRecoverySlotGuard]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var construction: EffectConstruction[SqlError, Self.R],
        client_handle: c_size_t,
        var slot: SharedSlot[_PinnedRecoverySlotGuard],
    ):
        self.construction = construction^
        self.client_handle = client_handle
        self.slot = slot^


def _settle_recovery_after_assess[
    R: HasMemory & Deinitable
](
    var cap: _RecoverySettleStepCap[R],
    decision: RecoveryDecision,
    mut env: R,
) -> Effect[NoneType, SqlError, R]:
    _ = env
    var box_h = cap.slot.value().box_handle
    var rec_h = pinned_ptr[c_size_t](box_h)[]
    pinned_ptr[c_size_t](box_h)[] = c_size_t(0)
    if rec_h == c_size_t(0):
        return Effect[NoneType, SqlError, R].fail_with_storage[
            SqlError, _identity_sql_error
        ](cap.construction, SqlError.consumed())
    return _make_effect[NoneType, _extract_unit, R](
        cap.construction,
        _SqlOpCapture(
            _OP_RECOVERY_SETTLE,
            cap.client_handle,
            aux_handle=rec_h,
            arg_u8=decision.wire_code(),
            one_shot=True,
            owns_recovery_handle=True,
        ),
    )


struct _RecoveryAbortCleanupCap(Movable, UnsafeAuditedCapture):
    var slot: SharedSlot[_PinnedRecoverySlotGuard]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var slot: SharedSlot[_PinnedRecoverySlotGuard]):
        self.slot = slot^


struct _RecoveryAbortOp(PendingOperation, UnsafeAuditedCapture):
    """Aborts an unsettled recovery session asynchronously if assessment failed or interrupted."""

    comptime A = NoneType
    comptime E = FailureReason[SqlError]

    var control_mem: PreparedMemory
    var slot: SharedSlot[_PinnedRecoverySlotGuard]
    var op_handle: c_size_t
    var wake_ctx: c_size_t
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var control_mem: PreparedMemory,
        var slot: SharedSlot[_PinnedRecoverySlotGuard],
    ):
        self.control_mem = control_mem^
        self.slot = slot^
        self.op_handle = c_size_t(0)
        self.wake_ctx = c_size_t(0)
        self.done = False

    def _release(mut self, cancel_op: Bool):
        if self.op_handle != c_size_t(0):
            if cancel_op:
                ffi_sql_op_cancel(self.op_handle)
            ffi_sql_op_destroy(self.op_handle)
            self.op_handle = c_size_t(0)
        if self.wake_ctx != c_size_t(0):
            unpin_and_drop[MojoWakeBox](self.wake_ctx)
            self.wake_ctx = c_size_t(0)

    def __deinit__(deinit self):
        self._release(cancel_op=True)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.op_handle == c_size_t(0):
            var box_h = self.slot.value().box_handle
            var rec_h = pinned_ptr[c_size_t](box_h)[]
            if rec_h == c_size_t(0):
                self.done = True
                return Outcome[Self.A, Self.E].success(None)
            pinned_ptr[c_size_t](box_h)[] = c_size_t(0)
            try:
                var maybe_waker = context.arm_return_waker()
                self.wake_ctx = pin_in_memory[MojoWakeBox](
                    self.control_mem, MojoWakeBox(maybe_waker^)
                )
            except mem_err:
                ffi_sql_recovery_destroy(rec_h)
                self.done = True
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(mem_err))
                )
            var st = SQL_ERR_DEFECT
            self.op_handle = ffi_sql_recovery_settle_start(
                rec_h,
                RecoveryDecision.abort.wire_code(),
                self.wake_ctx,
                wake_mojo_from_rust,
                st,
            )
            if self.op_handle == c_size_t(0) or st != SQL_OK:
                self.done = True
                self._release(cancel_op=False)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.expected(SqlError.from_status(st))
                )
        var outcome = CSqlOpOutcome.zeroed()
        var poll_res = ffi_sql_op_poll(self.op_handle, outcome)
        if poll_res == SQL_PENDING:
            try:
                var maybe_waker = context.arm_return_waker()
                if case .some(var w) = maybe_waker^:
                    pinned_ptr[MojoWakeBox](self.wake_ctx)[].install(w^)
            except mem_err:
                self.done = True
                self._release(cancel_op=True)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(mem_err))
                )
            return None
        self.done = True
        self._release(cancel_op=False)
        if outcome.status != SQL_OK:
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(_outcome_error(outcome))
            )
        return Outcome[Self.A, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _make_recovery_abort_op[
    R: HasMemory & Deinitable
](
    cap: _RecoveryAbortCleanupCap,
    _primary: PrimaryOutcome[SqlError],
    mut env: R,
) raises FailureReason[SqlError] -> _RecoveryAbortOp:
    var mem: PreparedMemory
    var slot_clone: SharedSlot[_PinnedRecoverySlotGuard]
    try:
        mem = env.memory().try_clone()
        slot_clone = cap.slot.try_clone()
    except err:
        raise FailureReason[SqlError].refused(Refusal.from_memory(err))
    return _RecoveryAbortOp(mem^, slot_clone^)


struct _WithRecoveryCap[
    Assessor: SqlRecoveryAssessor, R: HasMemory & Deinitable
](Movable, UnsafeAuditedCapture):
    var construction: EffectConstruction[SqlError, Self.R]
    var ctx: Self.Assessor.Ctx

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var construction: EffectConstruction[SqlError, Self.R],
        var ctx: Self.Assessor.Ctx,
    ):
        self.construction = construction^
        self.ctx = ctx^

    def into_parts(
        deinit self,
    ) -> Tuple[EffectConstruction[SqlError, Self.R], Self.Assessor.Ctx]:
        return (self.construction^, self.ctx^)


def _run_scoped_recovery_body[
    Assessor: SqlRecoveryAssessor, R: HasMemory & Deinitable
](
    var cap: _WithRecoveryCap[Assessor, R],
    var lease: SqlRecoveryLease,
    mut env: R,
) -> Effect[NoneType, SqlError, R]:
    _ = env
    var ch = lease._client_handle
    var rh = lease._handle
    lease._handle = c_size_t(0)
    var construction, ctx = cap^.into_parts()
    var slot: SharedSlot[_PinnedRecoverySlotGuard]
    var slot_for_cleanup: SharedSlot[_PinnedRecoverySlotGuard]
    var c_for_settle: EffectConstruction[SqlError, R]
    try:
        c_for_settle = construction.try_clone()
        var box_h = pin_in_memory[c_size_t](construction.memory(), rh)
        try:
            slot = (
                construction.memory()
                .reserve[_PinnedRecoverySlotGuard]()
                .initialize(_PinnedRecoverySlotGuard(box_h))
                .share()
            )
            slot_for_cleanup = slot.try_clone()
        except err2:
            unpin_and_drop[c_size_t](box_h)
            ffi_sql_recovery_destroy(rh)
            raise err2^
    except err:
        var on_mem = construction._on_memory
        _ = ctx^
        return Effect[NoneType, SqlError, R].refused(err^, on_mem)
    var sess = SqlRecoverySession(ch, rh)
    var assessed = Assessor.assess[R](ctx^, sess, construction)
    # Ownership of `rh` is held linearly by `slot` and settled by `_settle_recovery_after_assess` or `_RecoveryAbortOp`.
    _ = sess^._take_for_scoped_finalizer()
    var settled = assessed^.flat_map_once_with_storage[
        _RecoverySettleStepCap[R],
        NoneType,
        _settle_recovery_after_assess[R],
    ](
        construction,
        _RecoverySettleStepCap[R](c_for_settle^, ch, slot^),
    )
    return ensuring_with_storage[
        _RecoveryAbortCleanupCap,
        NoneType,
        SqlError,
        R,
        _RecoveryAbortOp,
        _make_recovery_abort_op[R],
    ](
        construction,
        settled^,
        _RecoveryAbortCleanupCap(slot_for_cleanup^),
    )


def with_recovery_effect[
    Assessor: SqlRecoveryAssessor, R: HasMemory & Deinitable
](
    construction: EffectConstruction[SqlError, R],
    migrator: SqlMigrator,
    var ctx: Assessor.Ctx,
) -> Effect[NoneType, SqlError, R]:
    """Acquire a locked migration recovery transaction, run `Assessor.assess`, and settle linearly."""
    var c_clone: EffectConstruction[SqlError, R]
    try:
        c_clone = construction.try_clone()
    except err:
        _ = ctx^
        return Effect[NoneType, SqlError, R].refused(
            err^, construction._on_memory
        )
    return migrator.begin_recovery(construction).flat_map_once_with_storage[
        _WithRecoveryCap[Assessor, R],
        NoneType,
        _run_scoped_recovery_body[Assessor, R],
    ](construction, _WithRecoveryCap[Assessor, R](c_clone^, ctx^))


# ---------------------------------------------------------------------------
# Streaming `SqlRowFoldStep` & `fold_rows_effect` (1-row-at-a-time, O(1) memory)
# ---------------------------------------------------------------------------


trait SqlRowFoldStep:
    """Origin-safe streaming row fold step over `BorrowedCursorRow[o]`."""

    comptime Acc: Movable & Deinitable
    comptime Ctx: Movable & Deinitable

    @staticmethod
    def step[
        o: ImmOrigin
    ](
        mut acc: Self.Acc,
        row: BorrowedCursorRow[o],
        ctx: Self.Ctx,
    ) raises SqlError -> Bool: ...


struct _FoldRowsCap[Step: SqlRowFoldStep](Movable, UnsafeAuditedCapture):
    var client_handle: c_size_t
    var session_handle: c_size_t
    var stmt: Optional[OneShotStatement]
    var init_acc: Optional[Self.Step.Acc]
    var ctx: Optional[Self.Step.Ctx]
    var client_keepalive: Optional[SqlClient]
    var init_error: Optional[SqlError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        client_handle: c_size_t,
        session_handle: c_size_t,
        var stmt: OneShotStatement,
        var init_acc: Self.Step.Acc,
        var ctx: Self.Step.Ctx,
        var client_keepalive: Optional[SqlClient] = None,
        var init_error: Optional[SqlError] = None,
    ):
        self.client_handle = client_handle
        self.session_handle = session_handle
        self.stmt = stmt^
        self.init_acc = init_acc^
        self.ctx = ctx^
        self.client_keepalive = client_keepalive^
        self.init_error = init_error^


struct _FoldRowsPendingOp[Step: SqlRowFoldStep](
    PendingOperation, UnsafeAuditedCapture
):
    """0%-CPU streaming row fold over `SqlCursor` (open -> next* -> close)."""

    comptime A = Self.Step.Acc
    comptime E = FailureReason[SqlError]

    var control_mem: PreparedMemory
    var client_handle: c_size_t
    var session_handle: c_size_t
    var stmt: Optional[OneShotStatement]
    var acc: Optional[Self.Step.Acc]
    var ctx: Optional[Self.Step.Ctx]
    var client_keepalive: Optional[SqlClient]
    var init_error: Optional[SqlError]
    var cursor_handle: c_size_t
    var op_handle: c_size_t
    var wake_ctx: c_size_t
    var phase: UInt8  # 0 = open, 1 = next, 2 = close
    var recorded_err: Optional[SqlError]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var control_mem: PreparedMemory,
        client_handle: c_size_t,
        session_handle: c_size_t,
        var stmt: Optional[OneShotStatement],
        var acc: Optional[Self.Step.Acc],
        var ctx: Optional[Self.Step.Ctx],
        var client_keepalive: Optional[SqlClient],
        var init_error: Optional[SqlError],
    ):
        self.control_mem = control_mem^
        self.client_handle = client_handle
        self.session_handle = session_handle
        self.stmt = stmt^
        self.acc = acc^
        self.ctx = ctx^
        self.client_keepalive = client_keepalive^
        self.init_error = init_error^
        self.cursor_handle = c_size_t(0)
        self.op_handle = c_size_t(0)
        self.wake_ctx = c_size_t(0)
        self.phase = UInt8(0)
        self.recorded_err = None
        self.done = False

    def _release(mut self, cancel_op: Bool):
        if self.op_handle != c_size_t(0):
            if cancel_op:
                ffi_sql_op_cancel(self.op_handle)
            ffi_sql_op_destroy(self.op_handle)
            self.op_handle = c_size_t(0)
        if self.wake_ctx != c_size_t(0):
            unpin_and_drop[MojoWakeBox](self.wake_ctx)
            self.wake_ctx = c_size_t(0)
        if self.cursor_handle != c_size_t(0):
            ffi_sql_cursor_destroy(self.cursor_handle)
            self.cursor_handle = c_size_t(0)
        self.stmt = None
        self.ctx = None
        self.client_keepalive = None

    def __deinit__(deinit self):
        self._release(cancel_op=True)

    def _start_step(mut self, mut context: RunContext) -> Optional[Self.E]:
        try:
            var maybe_waker = context.arm_return_waker()
            self.wake_ctx = pin_in_memory[MojoWakeBox](
                self.control_mem, MojoWakeBox(maybe_waker^)
            )
        except mem_err:
            return Self.E.refused(Refusal.from_memory(mem_err))
        var st = SQL_ERR_DEFECT
        if self.phase == UInt8(0):
            if not self.stmt:
                st = SqlError.Consumed
                self.op_handle = c_size_t(0)
            else:
                var s = self.stmt.take()
                var c_params: PreparedValues[CSqlParam]
                try:
                    c_params = s.build_c_params_in(self.control_mem)
                except mem_err:
                    _ = s^
                    unpin_and_drop[MojoWakeBox](self.wake_ctx)
                    self.wake_ctx = c_size_t(0)
                    return Self.E.expected(SqlError.from_memory(mem_err))
                var p_ptr = c_size_t(0)
                if len(c_params) > 0:
                    p_ptr = c_size_t(Int(c_params.as_span().unsafe_ptr()))
                self.op_handle = ffi_sql_cursor_open_start(
                    self.client_handle,
                    self.session_handle,
                    s.sql_slice(),
                    p_ptr,
                    c_size_t(len(c_params)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    st,
                )
                _ = c_params^
                _ = s^
        elif self.phase == UInt8(1):
            self.op_handle = ffi_sql_cursor_next_start(
                self.cursor_handle, self.wake_ctx, wake_mojo_from_rust, st
            )
        else:
            self.op_handle = ffi_sql_cursor_close_start(
                self.cursor_handle, self.wake_ctx, wake_mojo_from_rust, st
            )
        if self.op_handle == c_size_t(0) or st != SQL_OK:
            unpin_and_drop[MojoWakeBox](self.wake_ctx)
            self.wake_ctx = c_size_t(0)
            return Self.E.expected(SqlError.from_status(st))
        return None

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.init_error:
            self.done = True
            var e = self.init_error.take()
            self._release(cancel_op=False)
            return Outcome[Self.A, Self.E].failure(Self.E.expected(e))
        if context.interrupted() and self.phase != UInt8(2):
            self.done = True
            self._release(cancel_op=True)
            return Outcome[Self.A, Self.E].failure(Self.E.interrupted())
        while True:
            if self.op_handle == c_size_t(0):
                var start_err = self._start_step(context)
                if start_err:
                    self.done = True
                    self._release(cancel_op=False)
                    return Outcome[Self.A, Self.E].failure(start_err.take())
            var outcome = CSqlOpOutcome.zeroed()
            var poll_res = ffi_sql_op_poll(self.op_handle, outcome)
            if poll_res == SQL_PENDING:
                try:
                    var maybe_waker = context.arm_return_waker()
                    if case .some(var w) = maybe_waker^:
                        pinned_ptr[MojoWakeBox](self.wake_ctx)[].install(w^)
                except mem_err:
                    self.done = True
                    self._release(cancel_op=True)
                    return Outcome[Self.A, Self.E].failure(
                        Self.E.refused(Refusal.from_memory(mem_err))
                    )
                return None
            ffi_sql_op_destroy(self.op_handle)
            self.op_handle = c_size_t(0)
            if self.wake_ctx != c_size_t(0):
                unpin_and_drop[MojoWakeBox](self.wake_ctx)
                self.wake_ctx = c_size_t(0)
            if self.phase == UInt8(0):
                if outcome.status != SQL_OK or outcome.handle == c_size_t(0):
                    self.done = True
                    self._release(cancel_op=False)
                    return Outcome[Self.A, Self.E].failure(
                        Self.E.expected(_outcome_error(outcome))
                    )
                self.cursor_handle = outcome.handle
                self.phase = UInt8(1)
                continue
            elif self.phase == UInt8(1):
                if outcome.status != SQL_OK:
                    self.recorded_err = _outcome_error(outcome)
                    self.phase = UInt8(2)
                    continue
                if outcome.bool_val == UInt8(0):
                    self.phase = UInt8(2)
                    continue
                try:
                    var row = BorrowedCursorRow[origin_of(self.cursor_handle)](
                        self.cursor_handle
                    )
                    var keep_going = Self.Step.step(
                        self.acc.value(), row, self.ctx.value()
                    )
                    if not keep_going:
                        self.phase = UInt8(2)
                    continue
                except step_err:
                    self.recorded_err = step_err
                    self.phase = UInt8(2)
                    continue
            else:
                self.done = True
                self._release(cancel_op=False)
                if self.recorded_err:
                    return Outcome[Self.A, Self.E].failure(
                        Self.E.expected(self.recorded_err.take())
                    )
                if outcome.status != SQL_OK:
                    return Outcome[Self.A, Self.E].failure(
                        Self.E.expected(_outcome_error(outcome))
                    )
                return Outcome[Self.A, Self.E].success(self.acc.take())

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _make_fold_rows_op[
    Step: SqlRowFoldStep, R: HasMemory & Deinitable
](
    var cap: _FoldRowsCap[Step], mut env: R, _ctx: RunContext
) raises MemoryError -> _FoldRowsPendingOp[Step]:
    var mem = env.memory().try_clone()
    var client_h = cap.client_handle
    var sess_h = cap.session_handle
    var stmt = Optional[OneShotStatement](None)
    if cap.stmt:
        stmt = cap.stmt.take()
    var init_acc = Optional[Step.Acc](None)
    if cap.init_acc:
        init_acc = cap.init_acc.take()
    var ctx = Optional[Step.Ctx](None)
    if cap.ctx:
        ctx = cap.ctx.take()
    var keepalive = Optional[SqlClient](None)
    if cap.client_keepalive:
        keepalive = cap.client_keepalive.take()
    var init_err = Optional[SqlError](None)
    if cap.init_error:
        init_err = cap.init_error.take()
    return _FoldRowsPendingOp[Step](
        mem^,
        client_h,
        sess_h,
        stmt^,
        init_acc^,
        ctx^,
        keepalive^,
        init_err^,
    )


def fold_rows_effect[
    Step: SqlRowFoldStep, R: HasMemory & Deinitable
](
    client: SqlClient,
    construction: EffectConstruction[SqlError, R],
    var stmt: OneShotStatement,
    var initial: Step.Acc,
    var ctx: Step.Ctx,
) -> Effect[Step.Acc, SqlError, R]:
    """Stream rows 1-at-a-time via `SqlCursor` into `initial` (return `False` to stop early)."""
    var err: Optional[SqlError] = None
    var ka = client._clone_for_cap(err)
    return Effect[Step.Acc, SqlError, R].pending_once_reason_with_storage[
        _FoldRowsCap[Step],
        _FoldRowsPendingOp[Step],
        _make_fold_rows_op[Step, R],
    ](
        construction,
        _FoldRowsCap[Step](
            client.raw_handle(),
            c_size_t(0),
            stmt^,
            initial^,
            ctx^,
            ka^,
            err^,
        ),
    )


def fold_rows_on_transaction_effect[
    Step: SqlRowFoldStep, R: HasMemory & Deinitable
](
    tx: SqlTransaction,
    construction: EffectConstruction[SqlError, R],
    var stmt: OneShotStatement,
    var initial: Step.Acc,
    var ctx: Step.Ctx,
) -> Effect[Step.Acc, SqlError, R]:
    """Stream rows 1-at-a-time on an active `SqlTransaction` into `initial`."""
    return Effect[Step.Acc, SqlError, R].pending_once_reason_with_storage[
        _FoldRowsCap[Step],
        _FoldRowsPendingOp[Step],
        _make_fold_rows_op[Step, R],
    ](
        construction,
        _FoldRowsCap[Step](
            tx._client_handle,
            tx._handle,
            stmt^,
            initial^,
            ctx^,
        ),
    )


# ---------------------------------------------------------------------------
# Generic Managed Transaction Combinator (`with_managed_transaction_effect`)
# ---------------------------------------------------------------------------


def _sql_on_memory_err(err: MemoryError) -> SqlError:
    return SqlError.from_memory(err)


def _map_sql_err_unit[
    E: Movable & Deinitable, map_sql_err: def(SqlError) thin -> E
](ignored: NoneType, var err: SqlError) -> E:
    _ = ignored
    return map_sql_err(err)


struct _PinnedTxSlotGuard(Movable, UnsafeAuditedCapture):
    """Owns a pinned `c_size_t` holding an unsettled `SqlSessionHandle*` transaction handle in `control_mem`."""

    var box_handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, box_handle: c_size_t):
        self.box_handle = box_handle

    def __deinit__(deinit self):
        if self.box_handle != c_size_t(0):
            var raw = pinned_ptr[c_size_t](self.box_handle)[]
            if raw != c_size_t(0):
                ffi_sql_session_destroy(raw)
            unpin_and_drop[c_size_t](self.box_handle)


struct _ManagedSessionCloseOp[
    UserE: Movable & Deinitable, map_sql_err: def(SqlError) thin -> UserE
](PendingOperation, UnsafeAuditedCapture):
    """Non-blocking scoped async `session.close()` finalizer lifting SQL errors into `UserE`."""

    comptime A = NoneType
    comptime E = FailureReason[Self.UserE]

    var control_mem: PreparedMemory
    var session_guard: SharedSlot[_SqlSessionGuard]
    var op_handle: c_size_t
    var wake_ctx: c_size_t
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var control_mem: PreparedMemory,
        var session_guard: SharedSlot[_SqlSessionGuard],
    ):
        self.control_mem = control_mem^
        self.session_guard = session_guard^
        self.op_handle = c_size_t(0)
        self.wake_ctx = c_size_t(0)
        self.done = False

    def _release_op(mut self, cancel_op: Bool):
        if self.op_handle != c_size_t(0):
            if cancel_op:
                ffi_sql_op_cancel(self.op_handle)
            ffi_sql_op_destroy(self.op_handle)
            self.op_handle = c_size_t(0)
        if self.wake_ctx != c_size_t(0):
            unpin_and_drop[MojoWakeBox](self.wake_ctx)
            self.wake_ctx = c_size_t(0)

    def __deinit__(deinit self):
        self._release_op(cancel_op=True)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        var raw_h = self.session_guard.value().handle
        if raw_h == c_size_t(0):
            self.done = True
            return Outcome[Self.A, Self.E].success(None)
        if self.op_handle == c_size_t(0):
            try:
                var maybe_waker = context.arm_return_waker()
                self.wake_ctx = pin_in_memory[MojoWakeBox](
                    self.control_mem, MojoWakeBox(maybe_waker^)
                )
            except mem_err:
                self.done = True
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(mem_err))
                )
            var st = SQL_ERR_DEFECT
            self.op_handle = ffi_sql_session_close_start(
                raw_h, self.wake_ctx, wake_mojo_from_rust, st
            )
            if self.op_handle == c_size_t(0) or st != SQL_OK:
                self.done = True
                self._release_op(cancel_op=False)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.expected(Self.map_sql_err(SqlError.from_status(st)))
                )
        var outcome = CSqlOpOutcome.zeroed()
        var poll_res = ffi_sql_op_poll(self.op_handle, outcome)
        if poll_res == SQL_PENDING:
            try:
                var maybe_waker = context.arm_return_waker()
                if case .some(var w) = maybe_waker^:
                    pinned_ptr[MojoWakeBox](self.wake_ctx)[].install(w^)
            except mem_err:
                self.done = True
                self._release_op(cancel_op=True)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(mem_err))
                )
            return None
        self.done = True
        self._release_op(cancel_op=False)
        if outcome.status != SQL_OK:
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(Self.map_sql_err(_outcome_error(outcome)))
            )
        return Outcome[Self.A, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


struct _ManagedSessionCloseCap(Movable, UnsafeAuditedCapture):
    var session_guard: SharedSlot[_SqlSessionGuard]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var session_guard: SharedSlot[_SqlSessionGuard]):
        self.session_guard = session_guard^


def _make_managed_session_close_op[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    map_sql_err: def(SqlError) thin -> E,
](
    cap: _ManagedSessionCloseCap,
    _primary: PrimaryOutcome[E],
    mut env: R,
) raises FailureReason[E] -> _ManagedSessionCloseOp[E, map_sql_err]:
    var mem: PreparedMemory
    var guard_clone: SharedSlot[_SqlSessionGuard]
    try:
        mem = env.memory().try_clone()
        guard_clone = cap.session_guard.try_clone()
    except err:
        raise FailureReason[E].refused(Refusal.from_memory(err))
    return _ManagedSessionCloseOp[E, map_sql_err](mem^, guard_clone^)


struct _ManagedTxRollbackCap(Movable, UnsafeAuditedCapture):
    var slot: SharedSlot[_PinnedTxSlotGuard]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var slot: SharedSlot[_PinnedTxSlotGuard]):
        self.slot = slot^


struct _ManagedTxRollbackOp[
    UserE: Movable & Deinitable, map_sql_err: def(SqlError) thin -> UserE
](PendingOperation, UnsafeAuditedCapture):
    """Non-blocking scoped async `tx.rollback()` finalizer when an active transaction exits unsettled."""

    comptime A = NoneType
    comptime E = FailureReason[Self.UserE]

    var control_mem: PreparedMemory
    var slot: SharedSlot[_PinnedTxSlotGuard]
    var tx_handle: c_size_t
    var op_handle: c_size_t
    var wake_ctx: c_size_t
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var control_mem: PreparedMemory,
        var slot: SharedSlot[_PinnedTxSlotGuard],
    ):
        self.control_mem = control_mem^
        self.slot = slot^
        self.tx_handle = c_size_t(0)
        self.op_handle = c_size_t(0)
        self.wake_ctx = c_size_t(0)
        self.done = False

    def _release_op(mut self, cancel_op: Bool):
        if self.op_handle != c_size_t(0):
            if cancel_op:
                ffi_sql_op_cancel(self.op_handle)
            ffi_sql_op_destroy(self.op_handle)
            self.op_handle = c_size_t(0)
        if self.wake_ctx != c_size_t(0):
            unpin_and_drop[MojoWakeBox](self.wake_ctx)
            self.wake_ctx = c_size_t(0)
        if self.tx_handle != c_size_t(0):
            ffi_sql_session_destroy(self.tx_handle)
            self.tx_handle = c_size_t(0)

    def __deinit__(deinit self):
        self._release_op(cancel_op=True)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.op_handle == c_size_t(0):
            var box_h = self.slot.value().box_handle
            var raw_h = pinned_ptr[c_size_t](box_h)[]
            if raw_h == c_size_t(0):
                self.done = True
                return Outcome[Self.A, Self.E].success(None)
            pinned_ptr[c_size_t](box_h)[] = c_size_t(0)
            self.tx_handle = raw_h
            try:
                var maybe_waker = context.arm_return_waker()
                self.wake_ctx = pin_in_memory[MojoWakeBox](
                    self.control_mem, MojoWakeBox(maybe_waker^)
                )
            except mem_err:
                self.done = True
                self._release_op(cancel_op=False)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(mem_err))
                )
            var st = SQL_ERR_DEFECT
            self.op_handle = ffi_sql_tx_rollback_start(
                self.tx_handle, self.wake_ctx, wake_mojo_from_rust, st
            )
            if self.op_handle == c_size_t(0) or st != SQL_OK:
                self.done = True
                self._release_op(cancel_op=False)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.expected(Self.map_sql_err(SqlError.from_status(st)))
                )
        var outcome = CSqlOpOutcome.zeroed()
        var poll_res = ffi_sql_op_poll(self.op_handle, outcome)
        if poll_res == SQL_PENDING:
            try:
                var maybe_waker = context.arm_return_waker()
                if case .some(var w) = maybe_waker^:
                    pinned_ptr[MojoWakeBox](self.wake_ctx)[].install(w^)
            except mem_err:
                self.done = True
                self._release_op(cancel_op=True)
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(mem_err))
                )
            return None
        self.done = True
        self._release_op(cancel_op=False)
        if outcome.status != SQL_OK:
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(Self.map_sql_err(_outcome_error(outcome)))
            )
        return Outcome[Self.A, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _make_managed_tx_rollback_op[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    map_sql_err: def(SqlError) thin -> E,
    cleanup_env_fn: def(mut R) thin -> None,
](
    cap: _ManagedTxRollbackCap,
    _primary: PrimaryOutcome[E],
    mut env: R,
) raises FailureReason[E] -> _ManagedTxRollbackOp[E, map_sql_err]:
    cleanup_env_fn(env)
    var mem: PreparedMemory
    var slot_clone: SharedSlot[_PinnedTxSlotGuard]
    try:
        mem = env.memory().try_clone()
        slot_clone = cap.slot.try_clone()
    except err:
        raise FailureReason[E].refused(Refusal.from_memory(err))
    return _ManagedTxRollbackOp[E, map_sql_err](mem^, slot_clone^)


struct _ManagedTxSettleCap[
    E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable, UnsafeAuditedCapture):
    var construction: EffectConstruction[Self.E, Self.R]
    var client_handle: c_size_t
    var slot: SharedSlot[_PinnedTxSlotGuard]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var construction: EffectConstruction[Self.E, Self.R],
        client_handle: c_size_t,
        var slot: SharedSlot[_PinnedTxSlotGuard],
    ):
        self.construction = construction^
        self.client_handle = client_handle
        self.slot = slot^


def _return_managed_tx_value[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](var val: A, var _unit: NoneType, mut env: R) -> Effect[A, E, R]:
    _ = _unit
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except err:
        _ = val^
        return Effect[A, E, R].refused(err^, on_memory)
    return Effect[A, E, R].succeed_once[on_memory](val^, mem)


def _settle_managed_tx[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    map_sql_err: def(SqlError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
    veto_fn: def(ref A, mut R) thin -> Bool,
    cleanup_env_fn: def(mut R) thin -> None,
](
    var cap: _ManagedTxSettleCap[E, R],
    var val: A,
    mut env: R,
) -> Effect[A, E, R]:
    var should_veto = veto_fn(val, env)
    cleanup_env_fn(env)
    var box_h = cap.slot.value().box_handle
    var raw_h = pinned_ptr[c_size_t](box_h)[]
    pinned_ptr[c_size_t](box_h)[] = c_size_t(0)
    if raw_h == c_size_t(0):
        var mem: PreparedMemory
        try:
            mem = env.memory().try_clone()
        except err:
            _ = val^
            return Effect[A, E, R].refused(err^, on_memory)
        return Effect[A, E, R].succeed_once[on_memory](val^, mem)
    var sql_mem: PreparedMemory
    try:
        sql_mem = env.memory().try_clone()
    except err:
        ffi_sql_session_destroy(raw_h)
        _ = val^
        return Effect[A, E, R].refused(err^, on_memory)
    var sql_c = EffectConstruction[SqlError, R](sql_mem^, _sql_on_memory_err)
    var tx = SqlTransaction(cap.client_handle, raw_h)
    var sql_settle: Effect[NoneType, SqlError, R]
    if should_veto:
        sql_settle = tx^.rollback[R](sql_c)
    else:
        sql_settle = tx^.commit[R](sql_c)
    var mapped = sql_settle^.map_error_with_storage[
        NoneType, E, _map_sql_err_unit[E, map_sql_err]
    ](cap.construction, None)
    return mapped^.flat_map_once_with_storage[
        A, A, _return_managed_tx_value[A, E, R, on_memory]
    ](cap.construction, val^)


struct _ManagedTxBodyCap[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    var construction: EffectConstruction[Self.E, Self.R]
    var user_cap: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var construction: EffectConstruction[Self.E, Self.R],
        var user_cap: Self.C,
    ):
        self.construction = construction^
        self.user_cap = user_cap^

    def into_parts(
        deinit self,
    ) -> Tuple[EffectConstruction[Self.E, Self.R], Self.C]:
        return (self.construction^, self.user_cap^)


def _run_managed_tx_body[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    map_sql_err: def(SqlError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
    body_fn: def(var C, ref SqlTransaction, mut R) thin -> Effect[A, E, R],
    veto_fn: def(ref A, mut R) thin -> Bool,
    cleanup_env_fn: def(mut R) thin -> None,
](
    var cap: _ManagedTxBodyCap[C, E, R],
    var tx_lease: SqlTransactionLease,
    mut env: R,
) -> Effect[A, E, R]:
    var ch = tx_lease._client_handle
    var th = tx_lease._handle
    tx_lease._handle = c_size_t(0)
    var construction, user_cap = cap^.into_parts()
    var slot: SharedSlot[_PinnedTxSlotGuard]
    var slot_for_cleanup: SharedSlot[_PinnedTxSlotGuard]
    var c_for_settle: EffectConstruction[E, R]
    try:
        c_for_settle = construction.try_clone()
        var box_h = pin_in_memory[c_size_t](construction.memory(), th)
        try:
            slot = (
                construction.memory()
                .reserve[_PinnedTxSlotGuard]()
                .initialize(_PinnedTxSlotGuard(box_h))
                .share()
            )
            slot_for_cleanup = slot.try_clone()
        except err2:
            unpin_and_drop[c_size_t](box_h)
            ffi_sql_session_destroy(th)
            raise err2^
    except err:
        var on_mem = construction._on_memory
        _ = user_cap^
        return Effect[A, E, R].refused(err^, on_mem)
    var tx = SqlTransaction(ch, th)
    var body = body_fn(user_cap^, tx, env)
    _ = tx^._take_for_scoped_finalizer()
    var settled = body^.flat_map_once_with_storage[
        _ManagedTxSettleCap[E, R],
        A,
        _settle_managed_tx[
            A, E, R, map_sql_err, on_memory, veto_fn, cleanup_env_fn
        ],
    ](
        construction,
        _ManagedTxSettleCap[E, R](c_for_settle^, ch, slot^),
    )
    return ensuring_with_storage[
        _ManagedTxRollbackCap,
        A,
        E,
        R,
        _ManagedTxRollbackOp[E, map_sql_err],
        _make_managed_tx_rollback_op[E, R, map_sql_err, cleanup_env_fn],
    ](
        construction,
        settled^,
        _ManagedTxRollbackCap(slot_for_cleanup^),
    )


struct _ManagedSessionCap[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    var construction: EffectConstruction[Self.E, Self.R]
    var mode: SqlTransactionMode
    var user_cap: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var construction: EffectConstruction[Self.E, Self.R],
        mode: SqlTransactionMode,
        var user_cap: Self.C,
    ):
        self.construction = construction^
        self.mode = mode
        self.user_cap = user_cap^

    def into_parts(
        deinit self,
    ) -> Tuple[EffectConstruction[Self.E, Self.R], SqlTransactionMode, Self.C]:
        return (self.construction^, self.mode, self.user_cap^)


def _run_managed_session_body[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    map_sql_err: def(SqlError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
    body_fn: def(var C, ref SqlTransaction, mut R) thin -> Effect[A, E, R],
    veto_fn: def(ref A, mut R) thin -> Bool,
    cleanup_env_fn: def(mut R) thin -> None,
](
    var cap: _ManagedSessionCap[C, E, R],
    var lease: SqlSessionLease,
    mut env: R,
) -> Effect[A, E, R]:
    _ = env
    var ch = lease._client_handle
    var sh = lease._handle
    lease._handle = c_size_t(0)
    var construction, mode, user_cap = cap^.into_parts()
    var session_guard: SharedSlot[_SqlSessionGuard]
    var c_for_tx: EffectConstruction[E, R]
    var sql_mem: PreparedMemory
    try:
        session_guard = _guard_session_handle(construction.memory(), sh)
        c_for_tx = construction.try_clone()
        sql_mem = construction.memory().try_clone()
    except err:
        var on_mem = construction._on_memory
        _ = user_cap^
        return Effect[A, E, R].refused(err^, on_mem)
    var sql_c = EffectConstruction[SqlError, R](sql_mem^, _sql_on_memory_err)
    var sess = SqlSession(ch, sh)
    var tx_open = sess.begin_transaction[R](
        sql_c, mode=mode
    ).map_error_with_storage[NoneType, E, _map_sql_err_unit[E, map_sql_err]](
        construction, None
    )
    _ = sess^._take_for_scoped_finalizer()
    var inner = tx_open^.flat_map_once_with_storage[
        _ManagedTxBodyCap[C, E, R],
        A,
        _run_managed_tx_body[
            C, A, E, R, map_sql_err, on_memory, body_fn, veto_fn, cleanup_env_fn
        ],
    ](
        construction,
        _ManagedTxBodyCap[C, E, R](c_for_tx^, user_cap^),
    )
    return ensuring_with_storage[
        _ManagedSessionCloseCap,
        A,
        E,
        R,
        _ManagedSessionCloseOp[E, map_sql_err],
        _make_managed_session_close_op[E, R, map_sql_err],
    ](
        construction,
        inner^,
        _ManagedSessionCloseCap(session_guard^),
    )


def with_managed_transaction_effect[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    map_sql_err: def(SqlError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
    body_fn: def(var C, ref SqlTransaction, mut R) thin -> Effect[A, E, R],
    veto_fn: def(ref A, mut R) thin -> Bool,
    cleanup_env_fn: def(mut R) thin -> None,
](
    construction: EffectConstruction[E, R],
    client: SqlClient,
    mode: SqlTransactionMode,
    var capture: C,
) -> Effect[A, E, R]:
    """Generic Pyramid `mer_tm`-grade transaction manager over arbitrary `(A, E, R)`:
    opens a pooled `SqlSession`, begins a typed `SqlTransaction` (`mode`, e.g. Turso MVCC
    `.concurrent`), runs `body_fn(cap^, tx, env)`, invokes `veto_fn(val, env)` + `cleanup_env_fn(env)`
    on success to asynchronously commit (preserving `CommitOutcomeUnknown`) or roll back while
    returning `val`, and guarantees `cleanup_env_fn(env)` + async `tx.rollback()` + async
    `session.close()` on EVERY failure, interruption, refusal, or defect via `ensuring_with_storage`.
    """
    var c_clone: EffectConstruction[E, R]
    var sql_mem: PreparedMemory
    try:
        c_clone = construction.try_clone()
        sql_mem = construction.memory().try_clone()
    except err:
        _ = capture^
        return Effect[A, E, R].refused(err^, on_memory)
    var sql_c = EffectConstruction[SqlError, R](sql_mem^, _sql_on_memory_err)
    var open_sess = client.open_session[R](sql_c).map_error_with_storage[
        NoneType, E, _map_sql_err_unit[E, map_sql_err]
    ](construction, None)
    return open_sess^.flat_map_once_with_storage[
        _ManagedSessionCap[C, E, R],
        A,
        _run_managed_session_body[
            C, A, E, R, map_sql_err, on_memory, body_fn, veto_fn, cleanup_env_fn
        ],
    ](
        construction,
        _ManagedSessionCap[C, E, R](c_clone^, mode, capture^),
    )
