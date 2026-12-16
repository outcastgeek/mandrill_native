"""SQL client, session, linear transaction/savepoint, streaming cursor, and migrator.

Every asynchronous operation returns a lazy `Effect[A, SqlError, R]` driven on the
injected `SharedTokioRuntime` via `PendingOperation` + `ReturnWaker` + `MojoWakeSlot`
(0% idle CPU, zero duplicate Tokio thread pools).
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
    Refusal,
    RegionAllocator,
    RegionalText,
    RunContext,
    SharedSlot,
)
from effect.core.capture import UnsafeAuditedCapture
from .config import SqlCapacities, SqlConnectOptions, SqlSegmentBudget
from .errors import SqlError
from .ffi import (
    CMojoAllocatorVTable,
    CMojoSlice,
    CSqlBatchStatement,
    CSqlCapacities,
    CSqlConnectOptions,
    CSqlDirtyMigrationInfo,
    CSqlMemoryReport,
    CSqlMigrationEntry,
    CSqlOpOutcome,
    CSqlParam,
    CSqlSegmentBudget,
    CSqlSyncStats,
    DIRTY_MIGRATION_CHECKSUM_BUF_LEN,
    DIRTY_MIGRATION_NAME_BUF_LEN,
    SQL_ERR_DEFECT,
    SQL_ERR_MEMORY_TOO_LARGE,
    SQL_OK,
    SQL_PENDING,
    SQL_RECOVERY_STEP_APPLIED,
    SQL_RECOVERY_STEP_NOT_APPLIED,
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
    ffi_sql_execute_blocking,
    ffi_sql_execute_start,
    ffi_sql_memory_report,
    ffi_sql_migrator_create,
    ffi_sql_migrator_destroy,
    ffi_sql_migrator_down_start,
    ffi_sql_migrator_inspect_dirty_blocking,
    ffi_sql_migrator_recover_start,
    ffi_sql_migrator_up_start,
    ffi_sql_op_cancel,
    ffi_sql_op_destroy,
    ffi_sql_op_poll,
    ffi_sql_query_rows_blocking,
    ffi_sql_query_rows_start,
    ffi_sql_savepoint_begin_start,
    ffi_sql_savepoint_release_start,
    ffi_sql_savepoint_rollback_to_start,
    ffi_sql_scalar_i64_blocking,
    ffi_sql_scalar_i64_start,
    ffi_sql_session_close_start,
    ffi_sql_session_destroy,
    ffi_sql_session_open_start,
    ffi_sql_sync_checkpoint_start,
    ffi_sql_sync_pull_start,
    ffi_sql_sync_push_start,
    ffi_sql_sync_stats_blocking,
    ffi_sql_tx_begin_start,
    ffi_sql_tx_commit_start,
    ffi_sql_tx_rollback_start,
)
from .memory import (
    SqlMemorySnapshot,
    export_sql_region_allocator,
    pin_in_memory,
    pinned_ptr,
    unpin_and_drop,
)
from .row import BorrowedCursorRow, SqlRowSet
from effect.memory.ffi_bridge import MojoWakeBox, wake_mojo_from_rust
from .runtime import SharedTokioRuntime
from .statement import OneShotStatement, SqlBatch


# ---------------------------------------------------------------------------
# Internal async op discriminants & unified PendingOperation
# ---------------------------------------------------------------------------

comptime _OP_EXECUTE = UInt8(1)
comptime _OP_SCALAR_I64 = UInt8(2)
comptime _OP_QUERY_ROWS = UInt8(3)
comptime _OP_BATCH = UInt8(4)
comptime _OP_CURSOR_OPEN = UInt8(5)
comptime _OP_CURSOR_NEXT = UInt8(6)
comptime _OP_CURSOR_CLOSE = UInt8(7)
comptime _OP_SESSION_OPEN = UInt8(8)
comptime _OP_SESSION_CLOSE = UInt8(9)
comptime _OP_TX_BEGIN = UInt8(10)
comptime _OP_TX_COMMIT = UInt8(11)
comptime _OP_TX_ROLLBACK = UInt8(12)
comptime _OP_SP_BEGIN = UInt8(13)
comptime _OP_SP_RELEASE = UInt8(14)
comptime _OP_SP_ROLLBACK_TO = UInt8(15)
comptime _OP_MIGRATE_UP = UInt8(16)
comptime _OP_MIGRATE_DOWN = UInt8(17)
comptime _OP_MIGRATE_RECOVER = UInt8(18)
comptime _OP_SYNC_PUSH = UInt8(19)
comptime _OP_SYNC_PULL = UInt8(20)
comptime _OP_SYNC_CHECKPOINT = UInt8(21)


def _outcome_error(outcome: CSqlOpOutcome) -> SqlError:
    return SqlError.from_outcome_fields(
        outcome.status,
        outcome.migration_phase,
        outcome.outcome_uncertain != UInt8(0),
        outcome.has_migration_version != UInt8(0),
        outcome.i64_val,
    )


def _start_batch_ffi(
    control_mem: PreparedMemory,
    client_handle: c_size_t,
    session_opt: c_size_t,
    batch: SqlBatch,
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
    var op_h = ffi_sql_batch_start(
        client_handle,
        session_opt,
        stmts_ptr,
        c_size_t(n),
        wake_ctx,
        wake_mojo_from_rust,
        out_status,
    )
    # Keep `c_stmts` and `flat_params` alive across synchronous staging inside Rust.
    _ = c_stmts^
    _ = flat_params^
    return op_h


struct _SqlOpCapture(Movable, UnsafeAuditedCapture):
    """Unified capture state for lazy `Effect[A, SqlError, R]` SQL operations.
    """

    var kind: UInt8
    var client_handle: c_size_t
    var aux_handle: c_size_t
    var arg_u64: UInt64
    var arg_u8: UInt8
    var one_shot: Bool
    var consumed: Bool
    var owns_session_handle: Bool
    var owns_cursor_handle: Bool
    var client_keepalive: Optional[SqlClient]
    var stmt: Optional[OneShotStatement]
    var batch: Optional[SqlBatch]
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
        var client_keepalive: Optional[SqlClient] = None,
        var stmt: Optional[OneShotStatement] = None,
        var batch: Optional[SqlBatch] = None,
        var init_error: Optional[SqlError] = None,
    ):
        self.kind = kind
        self.client_handle = client_handle
        self.aux_handle = aux_handle
        self.arg_u64 = arg_u64
        self.arg_u8 = arg_u8
        self.one_shot = one_shot
        self.consumed = False
        self.owns_session_handle = owns_session_handle
        self.owns_cursor_handle = owns_cursor_handle
        self.client_keepalive = client_keepalive^
        self.stmt = stmt^
        self.batch = batch^
        self.init_error = init_error^

    def __deinit__(deinit self):
        if self.owns_session_handle and self.aux_handle != c_size_t(0):
            ffi_sql_session_destroy(self.aux_handle)
        if self.owns_cursor_handle and self.aux_handle != c_size_t(0):
            ffi_sql_cursor_destroy(self.aux_handle)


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
    var client_keepalive: Optional[SqlClient]
    var stmt: Optional[OneShotStatement]
    var batch: Optional[SqlBatch]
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
        var client_keepalive: Optional[SqlClient],
        var stmt: Optional[OneShotStatement],
        var batch: Optional[SqlBatch],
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
        self.client_keepalive = client_keepalive^
        self.stmt = stmt^
        self.batch = batch^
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
        self.stmt = None
        self.batch = None
        self.client_keepalive = None

    def __deinit__(deinit self):
        self._release_resources(cancel_op=True)

    def _start_native(mut self, mut out_status: Int32) -> c_size_t:
        match self.kind:
            case == _OP_EXECUTE:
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
                var h = ffi_sql_execute_start(
                    self.client_handle,
                    self.aux_handle,
                    st.sql_slice(),
                    p_ptr,
                    c_size_t(len(c_params)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
                _ = c_params^
                _ = st^
                return h
            case == _OP_SCALAR_I64:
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
                var h = ffi_sql_scalar_i64_start(
                    self.client_handle,
                    self.aux_handle,
                    st.sql_slice(),
                    p_ptr,
                    c_size_t(len(c_params)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
                _ = c_params^
                _ = st^
                return h
            case == _OP_QUERY_ROWS:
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
                var h = ffi_sql_query_rows_start(
                    self.client_handle,
                    self.aux_handle,
                    st.sql_slice(),
                    p_ptr,
                    c_size_t(len(c_params)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
                _ = c_params^
                _ = st^
                return h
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
                    self.wake_ctx,
                    out_status,
                )
                _ = b^
                return h
            case == _OP_CURSOR_OPEN:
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
                var h = ffi_sql_cursor_open_start(
                    self.client_handle,
                    self.aux_handle,
                    st.sql_slice(),
                    p_ptr,
                    c_size_t(len(c_params)),
                    self.wake_ctx,
                    wake_mojo_from_rust,
                    out_status,
                )
                _ = c_params^
                _ = st^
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
            case == _OP_TX_BEGIN:
                return ffi_sql_tx_begin_start(
                    self.aux_handle,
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
            case == _OP_MIGRATE_UP:
                return ffi_sql_migrator_up_start(
                    self.aux_handle,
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
            case == _OP_MIGRATE_RECOVER:
                return ffi_sql_migrator_recover_start(
                    self.aux_handle,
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
        keepalive^,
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
    var aux = cap.aux_handle
    var owns_sess = cap.owns_session_handle
    var owns_cur = cap.owns_cursor_handle
    cap.aux_handle = c_size_t(0)
    cap.owns_session_handle = False
    cap.owns_cursor_handle = False
    return _SqlPendingOp[OutT, extract_fn](
        cap.kind,
        control_mem^,
        cap.client_handle,
        aux,
        cap.arg_u64,
        cap.arg_u8,
        owns_sess,
        owns_cur,
        keepalive^,
        stmt^,
        batch^,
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


def _extract_cursor(
    outcome: CSqlOpOutcome, client_handle: c_size_t, _mem: PreparedMemory
) -> Outcome[SqlCursor, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[SqlCursor, SqlError].failure(SqlError.defect())
    return Outcome[SqlCursor, SqlError].success(
        SqlCursor(client_handle, outcome.handle)
    )


def _extract_session(
    outcome: CSqlOpOutcome, client_handle: c_size_t, _mem: PreparedMemory
) -> Outcome[SqlSession, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[SqlSession, SqlError].failure(SqlError.defect())
    return Outcome[SqlSession, SqlError].success(
        SqlSession(client_handle, outcome.handle)
    )


def _extract_tx(
    outcome: CSqlOpOutcome, client_handle: c_size_t, _mem: PreparedMemory
) -> Outcome[SqlTransaction, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[SqlTransaction, SqlError].failure(SqlError.defect())
    return Outcome[SqlTransaction, SqlError].success(
        SqlTransaction(client_handle, outcome.handle)
    )


def _extract_savepoint(
    outcome: CSqlOpOutcome, client_handle: c_size_t, _mem: PreparedMemory
) -> Outcome[SqlSavepoint, SqlError]:
    if outcome.handle == c_size_t(0):
        return Outcome[SqlSavepoint, SqlError].failure(SqlError.defect())
    return Outcome[SqlSavepoint, SqlError].success(
        SqlSavepoint(client_handle, outcome.handle)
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
# Sync Stats & Migration Types
# ---------------------------------------------------------------------------


@fieldwise_init
struct SqlSyncStatsSnapshot(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Sanitized Turso sync stats (zero revision strings, URLs, or credentials).
    """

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


struct MigrationStep(Copyable, Movable, UnsafeAuditedCapture):
    """One versioned forward/rollback SQL migration step."""

    var version: Int64
    var name: String
    var up_sql: String
    var down_sql: String
    var no_tx: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        version: Int64,
        var name: String,
        var up_sql: String,
        var down_sql: String = String(""),
        no_tx: Bool = False,
    ):
        self.version = version
        self.name = name^
        self.up_sql = up_sql^
        self.down_sql = down_sql^
        self.no_tx = no_tx

    def __init__(out self, *, copy: Self):
        self.version = copy.version
        self.name = copy.name.copy()
        self.up_sql = copy.up_sql.copy()
        self.down_sql = copy.down_sql.copy()
        self.no_tx = copy.no_tx

    @staticmethod
    def static_step(
        version: Int64,
        name: StaticString,
        up_sql: StaticString,
        down_sql: StaticString = "",
        no_tx: Bool = False,
    ) -> Self:
        return Self(
            version, String(name), String(up_sql), String(down_sql), no_tx
        )


struct DirtyMigrationInfo(Copyable, Movable, UnsafeAuditedCapture):
    """Observed incomplete/dirty migration record from `SqlMigrator.inspect_dirty`.

    Stores fixed C-ABI inline byte arrays with zero heap allocations; call `.name()` and
    `.checksum()` for origin-bound `StringSpan` views.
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
                raise SqlError.from_status(SqlError.Decode)
        if ck_len > 0:
            var c_span = Span[UInt8, origin_of(raw.checksum_buf)](
                unsafe_ptr=raw.checksum_buf.unsafe_ptr(), length=ck_len
            )
            try:
                _ = StringSpan(from_utf8=c_span)
            except:
                raise SqlError.from_status(SqlError.Decode)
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

    def checksum(self) -> StringSpan[origin_of(self)]:
        if self._checksum_len <= 0:
            return StringSpan(
                unsafe_from_utf8=Span[mut=False, UInt8, origin_of(self)]()
            )
        var c_span = Span[mut=False, UInt8, origin_of(self)](
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(self._checksum_buf.unsafe_ptr())
            ),
            length=self._checksum_len,
        )
        return StringSpan(unsafe_from_utf8=c_span)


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
            options.statement_cache_capacity,
            options.busy_timeout_ms,
            UInt8(1) if options.foreign_keys else UInt8(0),
            UInt8(1) if options.create_if_missing else UInt8(0),
            UInt8(1) if options.read_only else UInt8(0),
            UInt8(1) if options.experimental_fts else UInt8(0),
            UInt8(1) if options.acknowledge_native_turso_memory else UInt8(0),
            UInt8(1) if options.in_memory else UInt8(0),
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
        """Borrowed `*const effect_sql::kernel::SqlKernel` for sibling Rust bridges.
        """
        return ffi_sql_client_kernel_ptr(self.raw_handle())

    def client_raw_handle(self) -> c_size_t:
        """Borrowed `*const effect_sql::SqlClient` for sibling Rust bridges."""
        return ffi_sql_client_ptr(self.raw_handle())

    def is_sync_replica(self) -> Bool:
        return ffi_sql_client_is_sync_replica(self.raw_handle()) != UInt8(0)

    def close(self):
        """Close the SQL pool explicitly (idempotent; also closes on final drop).
        """
        ffi_sql_client_close(self.raw_handle())

    def memory_report(self) raises SqlError -> SqlMemorySnapshot:
        """Snapshot exact active, peak, capacity, and refusal metrics across all 7 SQL partitions.
        """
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

    @inline(.always)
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

    @inline(.always)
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

    @inline(.always)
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

    @inline(.always)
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

    @inline(.always)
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

    @inline(.always)
    def open_session[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        SqlSession, SqlError, R
    ]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[SqlSession, _extract_session, R](
            construction,
            _SqlOpCapture(
                _OP_SESSION_OPEN,
                self.raw_handle(),
                client_keepalive=ka^,
                init_error=err^,
            ),
        )

    @inline(.always)
    def open_cursor[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlCursor, SqlError, R]:
        var err: Optional[SqlError] = None
        var ka = self._clone_for_cap(err)
        return _make_effect[SqlCursor, _extract_cursor, R](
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

    @inline(.always)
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

    @inline(.always)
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

    @inline(.always)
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
# SqlSession (pooled regional session handle)
# ---------------------------------------------------------------------------


struct SqlSession(Movable, UnsafeAuditedCapture):
    """Pooled regional SQL session acquired from `PreparedSqlSessionPool`."""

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

    @inline(.always)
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

    @inline(.always)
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

    @inline(.always)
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

    @inline(.always)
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

    @inline(.always)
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

    @inline(.always)
    def open_cursor[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[SqlError, R],
        var stmt: OneShotStatement,
    ) -> Effect[SqlCursor, SqlError, R]:
        return _make_effect[SqlCursor, _extract_cursor, R](
            construction,
            _SqlOpCapture(
                _OP_CURSOR_OPEN,
                self._client_handle,
                aux_handle=self._handle,
                one_shot=True,
                stmt=stmt^,
            ),
        )

    @inline(.always)
    def begin_transaction[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        SqlTransaction, SqlError, R
    ]:
        """Begin an authoritative `BEGIN IMMEDIATE` transaction on this session.
        """
        return _make_effect[SqlTransaction, _extract_tx, R](
            construction,
            _SqlOpCapture(
                _OP_TX_BEGIN,
                self._client_handle,
                aux_handle=self._handle,
            ),
        )

    @inline(.always)
    def close[
        R: HasMemory & Deinitable
    ](deinit self, construction: EffectConstruction[SqlError, R]) -> Effect[
        NoneType, SqlError, R
    ]:
        """Consume and close this session asynchronously, settling cleanup in `sql.cleanup`.
        """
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


# ---------------------------------------------------------------------------
# Linear SqlTransaction (`BEGIN IMMEDIATE`, consuming `deinit self` commit/rollback)
# ---------------------------------------------------------------------------


struct SqlTransaction(Movable, UnsafeAuditedCapture):
    """Linear `BEGIN IMMEDIATE` transaction handle.

    `commit(deinit self)` and `rollback(deinit self)` consume `self` linearly so reuse
    after terminal settlement is a compile-time error in Mojo 1.3. `CommitOutcomeUnknown`
    is preserved distinctly and NEVER collapsed into ordinary rollback.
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

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            ffi_sql_session_destroy(self._handle)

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

    @inline(.always)
    def savepoint[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        SqlSavepoint, SqlError, R
    ]:
        return _make_effect[SqlSavepoint, _extract_savepoint, R](
            construction,
            _SqlOpCapture(
                _OP_SP_BEGIN,
                self._client_handle,
                aux_handle=self._handle,
            ),
        )

    @inline(.always)
    def commit[
        R: HasMemory & Deinitable
    ](deinit self, construction: EffectConstruction[SqlError, R]) -> Effect[
        NoneType, SqlError, R
    ]:
        """Linearly consume and commit this transaction (preserves `CommitOutcomeUnknown`).
        """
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

    @inline(.always)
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


# ---------------------------------------------------------------------------
# Linear SqlSavepoint (consuming `deinit self` release / rollback_to)
# ---------------------------------------------------------------------------


struct SqlSavepoint(Movable, UnsafeAuditedCapture):
    """Linear nested savepoint handle with consuming `release` and `rollback_to`.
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

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            ffi_sql_session_destroy(self._handle)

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

    def savepoint[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        SqlSavepoint, SqlError, R
    ]:
        return _make_effect[SqlSavepoint, _extract_savepoint, R](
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


# ---------------------------------------------------------------------------
# Streaming Incremental SqlCursor (1-row-at-a-time over PreparedSqlRowLanes)
# ---------------------------------------------------------------------------


struct SqlCursor(Movable, UnsafeAuditedCapture):
    """Streaming incremental cursor holding at most 1 live row in `sql.row_lanes`.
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

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            ffi_sql_cursor_destroy(self._handle)

    def next[
        R: HasMemory & Deinitable
    ](self, construction: EffectConstruction[SqlError, R]) -> Effect[
        Bool, SqlError, R
    ]:
        """Advance to the next row (`True` if a row is ready, `False` on EOF).
        """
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


# ---------------------------------------------------------------------------
# SqlMigrator (checksummed forward/rollback/dirty-inspect/recover migrations)
# ---------------------------------------------------------------------------


struct SqlMigrator(Movable, UnsafeAuditedCapture):
    """Validated checksummed schema migrator backed by untouched `effect_sql::SqlMigrator`.
    """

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
        var handle = ffi_sql_migrator_create(
            keepalive.raw_handle(),
            CMojoSlice.from_static(journal_name),
            entries_ptr,
            c_size_t(n),
            status,
        )
        _ = c_entries^
        if handle == c_size_t(0) or status != SQL_OK:
            raise SqlError.from_status(status)
        return Self(keepalive.raw_handle(), handle, keepalive^)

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
        step_was_applied: Bool,
    ) -> Effect[NoneType, SqlError, R]:
        var decision = (
            SQL_RECOVERY_STEP_APPLIED if step_was_applied else SQL_RECOVERY_STEP_NOT_APPLIED
        )
        return _make_effect[NoneType, _extract_unit, R](
            construction,
            _SqlOpCapture(
                _OP_MIGRATE_RECOVER,
                self._client_handle,
                aux_handle=self._handle,
                arg_u8=decision,
            ),
        )
