"""Compiled Mojo 1.3 runtime test suite for `mpkgs/effect_sql`.

Verifies end-to-end:
  1. C-ABI layout locks (`assert_sql_c_abi_layouts`) and `comptime` identifier/schema validators.
  2. Standalone `SqlTokioRuntime` + `Region[SqlSegment]` isolation.
  3. Exact `query_sql_demand` validation, undersized-budget refusal, and
     `validate_native_memory` honesty gate (`NativeMemoryUnacknowledged`, 0 active bytes).
  4. `SqlMigrator` schema creation (`migrate_up`, idempotent `migrate_up`, `inspect_dirty`,
     `migrate_down`, re-`migrate_up`) driven as lazy `Effect`s via `run_sql_effect_exit`.
  5. CRUD with `StaticIdentifier`, `StaticInsert`, `StaticUpdate` (+ explicit `SqlPredicate`),
     `StatementBuilder`, affine `OneShotStatement`, FK constraint violation (`SqlError.Constraint`),
     and `scalar_i64` / `scalar_text`.
  6. Borrowed zero-copy `BorrowedSqlRow` (`get_i64`, `get_f64`, `get_text`, `get_blob`, `is_null`,
     `copy_text_into_region`) and 1-row streaming `SqlCursor`.
  7. Linear `SqlTransaction` (`BEGIN IMMEDIATE` commit & rollback), nested `SqlSavepoint`
     (`release` & `rollback_to`), atomic `SqlBatch`, and `SqlClient.kernel_raw_handle()`.
  8. 7-partition `memory_report()` metrics and 0 active slots/bytes across ALL regions on teardown.
"""

from std.ffi import c_size_t
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    Effect,
    EffectConstruction,
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionAllocator,
    RegionKey,
)
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import (
    BorrowedCursorRow,
    BorrowedSqlRow,
    CellCodec,
    Cols,
    HasSqlClient,
    HasSqlMemory,
    HasSqlTokioRuntime,
    MigrationStep,
    OneShotStatement,
    RecoveryDecision,
    RowDecoder,
    SQL_BOOL,
    SQL_INT64,
    SQL_REAL,
    SQL_TEXT,
    SharedTokioRuntime,
    SqlBatch,
    SqlCapacities,
    SqlClient,
    SqlCol,
    SqlConnectOptions,
    SqlCursor,
    SqlDemand,
    SqlError,
    SqlMigrator,
    SqlParamValue,
    SqlPredicate,
    SqlRowFoldStep,
    SqlRowSet,
    SqlSavepoint,
    SqlSchema,
    SqlSegmentBudget,
    SqlSession,
    SqlTokioConfig,
    SqlTokioRuntime,
    SqlTransaction,
    SqlTransactionMode,
    SqlVerificationQuery,
    StatementBuilder,
    StaticChoices,
    StaticCol,
    StaticIdentifier,
    StaticInsert,
    StaticMigrationCatalog,
    StaticMigrationStep,
    StaticUpdate,
    assert_sql_c_abi_layouts,
    checked_raw_sql,
    comptime_assert_sql_budget,
    comptime_query_sql_demand,
    query_sql_demand,
    run_sql_effect_exit,
    verify_catalog_and_queries_effect,
    verify_migrations_comptime,
    verify_schema_query_comptime,
    with_transaction_effect,
)


struct _TokioSeg:
    pass


struct _SqlSeg:
    pass


struct _ControlSeg:
    pass


struct _CopySeg:
    pass


struct _SqlEnv(HasSqlMemory, HasSqlTokioRuntime, UnsafeAuditedCapture):
    var control_mem: PreparedMemory
    var sql_alloc: RegionAllocator
    var tokio_rt: SharedTokioRuntime

    @staticmethod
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


def _on_mem(err: MemoryError) -> SqlError:
    return SqlError.from_memory(err)


def _test_capacities() -> SqlCapacities:
    return SqlCapacities(
        max_connections=UInt32(2),
        sessions=UInt32(4),
        frames_per_session=UInt32(6),
        row_lanes=UInt32(4),
        rows_per_lane=UInt32(32),
        max_columns_per_row=UInt32(8),
        bytes_per_row=UInt32(1024),
        column_name_bytes=UInt32(64),
        column_type_bytes=UInt32(32),
        prepared_statements=UInt32(16),
        statement_sql_bytes=UInt32(2048),
        statement_bindings=UInt32(16),
        statement_binding_bytes=UInt32(1024),
        prepared_batches=UInt32(4),
        statements_per_batch=UInt32(8),
        result_outputs=UInt32(4),
        rows_per_output=UInt32(32),
        cleanup_buffers=UInt32(4),
        cleanup_retained_entries=UInt32(8),
        panic_slots=UInt32(4),
        panic_bytes_per_message=UInt32(256),
        recipe_frames=UInt32(32),
    )


def _test_tokio_config() -> SqlTokioConfig:
    return SqlTokioConfig(
        worker_threads=UInt32(2),
        max_blocking_threads=UInt32(2),
        task_admission_limit=UInt32(32),
        blocking_admission_limit=UInt32(8),
        prepared_timers=UInt32(16),
        install_os_signal_cancel=False,
        diag_entries=UInt32(16),
        diag_messages=UInt32(16),
        diag_bytes_per_message=UInt32(256),
        diag_snapshots=UInt32(4),
    )


def _budget_from_demand(d: SqlDemand) -> SqlSegmentBudget:
    return SqlSegmentBudget(
        total_segment_bytes=d.min_total_bytes,
        alignment=d.required_alignment,
        meta_bytes=d.min_meta_bytes,
        sessions_bytes=d.min_sessions_bytes,
        row_lanes_bytes=d.min_row_lanes_bytes,
        statements_bytes=d.min_statements_bytes,
        batches_bytes=d.min_batches_bytes,
        rows_bytes=d.min_rows_bytes,
        cleanup_bytes=d.min_cleanup_bytes,
    )


def _in_memory_options(ack_native: Bool) -> SqlConnectOptions:
    return SqlConnectOptions(
        url_or_path=String(""),
        statement_cache_capacity=UInt32(32),
        busy_timeout_ms=UInt32(5000),
        foreign_keys=True,
        create_if_missing=True,
        read_only=False,
        experimental_fts=False,
        acknowledge_native_turso_memory=ack_native,
        in_memory=True,
        sync_remote_url=String(""),
        sync_auth_token=String(""),
    )


def _run_ok[
    A: Movable & Deinitable, //
](
    var effect: Effect[A, SqlError, _SqlEnv],
    control_mem: PreparedMemory,
    sql_alloc: RegionAllocator,
    tokio_rt: SharedTokioRuntime,
) raises -> A:
    var env = _SqlEnv(
        control_mem.try_clone(),
        sql_alloc.try_clone(),
        tokio_rt.try_clone(),
    )
    var exit = run_sql_effect_exit(effect^, env^)
    if not exit.is_success():
        raise Error("expected SQL effect to succeed")
    try:
        return exit^.take()
    except reason:
        _ = reason^
        raise Error("failed taking SQL effect success value")


def _run_settle[
    A: Movable & Deinitable, //
](
    var effect: Effect[A, SqlError, _SqlEnv],
    control_mem: PreparedMemory,
    sql_alloc: RegionAllocator,
    tokio_rt: SharedTokioRuntime,
):
    try:
        var env = _SqlEnv(
            control_mem.try_clone(),
            sql_alloc.try_clone(),
            tokio_rt.try_clone(),
        )
        var exit = run_sql_effect_exit(effect^, env^)
        _ = exit^
    except:
        pass


def _run_expect_err[
    A: Movable & Deinitable, //
](
    var effect: Effect[A, SqlError, _SqlEnv],
    control_mem: PreparedMemory,
    sql_alloc: RegionAllocator,
    tokio_rt: SharedTokioRuntime,
) raises -> SqlError:
    var env = _SqlEnv(
        control_mem.try_clone(),
        sql_alloc.try_clone(),
        tokio_rt.try_clone(),
    )
    var exit = run_sql_effect_exit(effect^, env^)
    assert_false(exit.is_success())
    try:
        var v = exit^.take()
        _ = v^
    except reason:
        try:
            return reason^.take_expected()
        except other:
            _ = other^
            raise Error("expected typed SqlError failure")
    raise Error("expected SQL effect failure")


def test_comptime_validators_and_demand() raises:
    assert_sql_c_abi_layouts()
    _ = StaticIdentifier["accounts"]()
    _ = StaticIdentifier["main.accounts"]()
    _ = StaticCol["id"]()
    _ = StaticInsert[
        "accounts",
        Tuple[StaticCol["id"], StaticCol["name"], StaticCol["balance_cents"]],
    ]()
    _ = StaticUpdate["accounts", Tuple[StaticCol["balance_cents"]]]()

    # Zero capacity MUST be rejected (zero invented defaults).
    var bad_cap = _test_capacities()
    bad_cap.sessions = UInt32(0)
    var rejected = False
    try:
        _ = query_sql_demand(bad_cap)
    except err:
        assert_equal(err.code, SqlError.Invalid)
        rejected = True
    assert_true(rejected)

    var cap = _test_capacities()
    var demand = query_sql_demand(cap)
    assert_true(demand.min_total_bytes > 0)
    assert_true(demand.required_alignment >= 64)
    assert_true(demand.min_meta_bytes > 0)
    assert_true(demand.min_sessions_bytes > 0)
    assert_true(demand.min_row_lanes_bytes > 0)
    assert_true(demand.min_statements_bytes > 0)
    assert_true(demand.min_batches_bytes > 0)
    assert_true(demand.min_rows_bytes > 0)
    assert_true(demand.min_cleanup_bytes > 0)

    var good_budget = _budget_from_demand(demand)
    assert_false(Bool(demand.validate_budget(good_budget)))
    var tiny_budget = good_budget
    tiny_budget.rows_bytes = demand.min_rows_bytes - 1
    assert_true(Bool(demand.validate_budget(tiny_budget)))

    # Zero diagnostic capacity or <2 worker threads MUST be rejected with SqlError.Config.
    var bad_tokio_diag = _test_tokio_config()
    bad_tokio_diag.diag_entries = UInt32(0)
    var diag_rejected = False
    try:
        bad_tokio_diag.validate()
    except err:
        assert_equal(err.code, SqlError.Config)
        diag_rejected = True
    assert_true(diag_rejected)

    var bad_tokio_workers = _test_tokio_config()
    bad_tokio_workers.worker_threads = UInt32(1)
    var workers_rejected = False
    try:
        bad_tokio_workers.validate()
    except err:
        assert_equal(err.code, SqlError.Config)
        workers_rejected = True
    assert_true(workers_rejected)


def test_full_sql_runtime_lifecycle() raises:
    var cap = _test_capacities()
    var demand = query_sql_demand(cap)
    var budget = _budget_from_demand(demand)
    var align = budget.alignment

    var tokio_seg_bytes = 1024 * 1024
    var tokio_part = Partition[_TokioSeg](1, tokio_seg_bytes, alignment=align)
    var sql_part = Partition[_SqlSeg](
        1, budget.total_segment_bytes, alignment=align
    )
    var control_part = Partition[_ControlSeg](512, 4096, alignment=64)
    var copy_part = Partition[_CopySeg](16, 1024, alignment=64)
    var root_bytes = (
        PreparedMemory.storage_bytes(0, 0, align)
        + tokio_part.storage_bytes()
        + sql_part.storage_bytes()
        + control_part.storage_bytes()
        + copy_part.storage_bytes()
        + 4 * align
    )

    var plan = MemoryPlan(root_bytes, alignment=align)
    var tokio_reg = plan.partition(tokio_part)
    var sql_reg = plan.partition(sql_part)
    var control_reg = plan.partition(control_part)
    var copy_reg = plan.partition(copy_part)
    var sealed = plan^.seal()

    var tokio_mem = tokio_reg.select(RegionKey[_TokioSeg]()).try_clone()
    var sql_mem = sql_reg.select(RegionKey[_SqlSeg]()).try_clone()
    var control_mem = control_reg.select(RegionKey[_ControlSeg]()).try_clone()
    var copy_mem = copy_reg.select(RegionKey[_CopySeg]()).try_clone()

    var tokio_alloc = RegionAllocator(tokio_mem)
    var sql_alloc = RegionAllocator(sql_mem)
    var copy_alloc = RegionAllocator(copy_mem)

    assert_equal(tokio_mem.usage().active, 0)
    assert_equal(sql_mem.usage().active, 0)

    # 1. Invalid SqlTokioConfig MUST refuse with SqlError.Config and 0 active Tokio slots.
    var bad_rt_cfg = _test_tokio_config()
    bad_rt_cfg.diag_snapshots = UInt32(0)
    var rt_cfg_refused = False
    try:
        _ = SqlTokioRuntime.prepare(
            tokio_alloc, control_mem, tokio_seg_bytes, align, bad_rt_cfg
        )
    except err:
        assert_equal(err.code, SqlError.Config)
        rt_cfg_refused = True
    assert_true(rt_cfg_refused)
    assert_equal(tokio_mem.usage().active, 0)

    # 2. Prepare standalone regional Tokio runtime & extract SharedTokioRuntime.
    var standalone_rt = SqlTokioRuntime.prepare(
        tokio_alloc,
        control_mem,
        tokio_seg_bytes,
        align,
        _test_tokio_config(),
    )
    assert_equal(tokio_mem.usage().active, 1)
    var shared_rt = standalone_rt.shared_runtime(control_mem)

    # 2. Honesty gate: unacknowledged native Turso memory MUST refuse with 0 active SQL bytes.
    var honesty_refused = False
    try:
        _ = SqlClient.open(
            sql_alloc,
            control_mem,
            shared_rt,
            cap,
            budget,
            _in_memory_options(ack_native=False),
        )
    except err:
        assert_true(err.is_native_memory_unacknowledged())
        honesty_refused = True
    assert_true(honesty_refused)
    assert_equal(sql_mem.usage().active, 0)

    # 3. Undersized SQL partition budget MUST refuse with MemoryBudget and 0 active SQL bytes.
    var tiny_budget = budget
    tiny_budget.rows_bytes = demand.min_rows_bytes - 1
    var budget_refused = False
    try:
        _ = SqlClient.open(
            sql_alloc,
            control_mem,
            shared_rt,
            cap,
            tiny_budget,
            _in_memory_options(ack_native=True),
        )
    except err:
        assert_equal(err.code, SqlError.MemoryBudget)
        budget_refused = True
    assert_true(budget_refused)
    assert_equal(sql_mem.usage().active, 0)

    # 4. Valid open -> verify backing charged in Region[SqlSegment] & shared SqlKernel handle!
    var client = SqlClient.open(
        sql_alloc,
        control_mem,
        shared_rt,
        cap,
        budget,
        _in_memory_options(ack_native=True),
    )
    assert_equal(sql_mem.usage().active, 1)
    assert_true(client.kernel_raw_handle() != c_size_t(0))
    assert_true(client.client_raw_handle() != c_size_t(0))
    assert_false(client.is_sync_replica())

    var c = EffectConstruction[SqlError, _SqlEnv](
        control_mem.try_clone(), _on_mem
    )

    # 5. SqlMigrator: up -> idempotent up -> inspect_dirty -> down -> re-up!
    var steps = List[MigrationStep]()
    steps.append(
        MigrationStep.static_step(
            Int64(1),
            "create_accounts",
            (
                "CREATE TABLE accounts (id INTEGER PRIMARY KEY, name TEXT NOT"
                " NULL, balance_cents INTEGER NOT NULL, rating REAL NOT NULL)"
            ),
            "DROP TABLE accounts",
        )
    )
    steps.append(
        MigrationStep.static_step(
            Int64(2),
            "create_orders",
            (
                "CREATE TABLE orders (id INTEGER PRIMARY KEY, account_id"
                " INTEGER NOT NULL REFERENCES accounts(id), note TEXT, payload"
                " BLOB NOT NULL)"
            ),
            "DROP TABLE orders",
        )
    )
    var migrator = SqlMigrator.create(client, "_mojo_sql_migrations", steps)
    var applied1 = _run_ok(
        migrator.migrate_up(c), control_mem, sql_alloc, shared_rt
    )
    assert_equal(applied1, UInt64(2))

    var applied2 = _run_ok(
        migrator.migrate_up(c), control_mem, sql_alloc, shared_rt
    )
    assert_equal(applied2, UInt64(0))

    var dirty = migrator.inspect_dirty()
    assert_false(dirty.present)
    assert_equal(len(dirty.name().as_bytes()), 0)
    assert_equal(len(dirty.checksum_bytes()), 0)
    assert_equal(len(dirty.checksum_hex().as_bytes()), 0)

    var reverted = _run_ok(
        migrator.migrate_down(c, 1), control_mem, sql_alloc, shared_rt
    )
    assert_equal(reverted, UInt64(1))

    var reapplied = _run_ok(
        migrator.migrate_up(c), control_mem, sql_alloc, shared_rt
    )
    assert_equal(reapplied, UInt64(1))
    _ = migrator^

    # 6. CRUD with StaticInsert, StaticUpdate (+ explicit SqlPredicate), StatementBuilder & OneShotStatement!
    var insert_acct = StaticInsert[
        "accounts",
        Tuple[
            StaticCol["id"],
            StaticCol["name"],
            StaticCol["balance_cents"],
            StaticCol["rating"],
        ],
    ]()
    var vals1 = List[SqlParamValue]()
    vals1.append(SqlParamValue.int64(1))
    vals1.append(SqlParamValue.text_static("Alice"))
    vals1.append(SqlParamValue.int64(5000))
    vals1.append(SqlParamValue.float64(4.75))
    var aff1 = _run_ok(
        client.execute(c, insert_acct.build(vals1^)),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    assert_equal(aff1, UInt64(1))

    # StaticUpdate requires explicit SqlPredicate WHERE
    var upd_acct = StaticUpdate["accounts", Tuple[StaticCol["balance_cents"]]]()
    var upd_vals = List[SqlParamValue]()
    upd_vals.append(SqlParamValue.int64(7500))
    var upd_aff = _run_ok(
        client.execute(
            c, upd_acct.build(upd_vals^, SqlPredicate.equal_i64["id"](1))
        ),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    assert_equal(upd_aff, UInt64(1))

    # scalar_i64 & scalar_text (lazy Effect + blocking)
    var bal_sb = StatementBuilder()
    bal_sb.text("SELECT balance_cents FROM ")
    bal_sb.identifier["accounts"]()
    bal_sb.where_predicate(SqlPredicate.equal_i64["id"](1))
    var bal = _run_ok(
        client.scalar_i64(c, bal_sb^.finish()),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    assert_equal(bal, Int64(7500))

    var name_sb = StatementBuilder()
    name_sb.text("SELECT name FROM ")
    name_sb.identifier["accounts"]()
    name_sb.where_predicate(SqlPredicate.equal_i64["id"](1))
    var name_txt = _run_ok(
        client.scalar_text(c, name_sb^.finish()),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    assert_equal(String(name_txt.as_str()), "Alice")
    _ = name_txt^

    # Insert order with NULL note and BLOB payload
    var payload = List[UInt8]()
    payload.append(UInt8(0xDE))
    payload.append(UInt8(0xAD))
    payload.append(UInt8(0xBE))
    payload.append(UInt8(0xEF))
    var ord_sb = StatementBuilder()
    ord_sb.text("INSERT INTO ")
    ord_sb.identifier["orders"]()
    ord_sb.text(" (id, account_id, note, payload) VALUES (")
    ord_sb.param_i64(10)
    ord_sb.text(", ")
    ord_sb.param_i64(1)
    ord_sb.text(", ")
    ord_sb.param_null()
    ord_sb.text(", ")
    ord_sb.param_blob(payload^)
    ord_sb.text(")")
    var ord_aff = _run_ok(
        client.execute(c, ord_sb^.finish()),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    assert_equal(ord_aff, UInt64(1))

    # FK constraint violation MUST surface as SqlError.Constraint!
    var bad_fk = StatementBuilder()
    bad_fk.text(
        "INSERT INTO orders (id, account_id, note, payload) VALUES (11, 9999,"
        " 'bad', X'01')"
    )
    var fk_err = _run_expect_err(
        client.execute(c, bad_fk^.finish()),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    assert_true(fk_err.is_constraint())

    # 7. Zero-copy BorrowedSqlRow reads + copy_text_into_region + SqlCursor streaming!
    var q_sb = StatementBuilder()
    q_sb.text(
        "SELECT a.id, a.name, a.rating, o.note, o.payload FROM accounts a JOIN"
        " orders o ON o.account_id = a.id"
    )
    var rows = _run_ok(
        client.query_rows(c, q_sb^.finish()),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    assert_equal(rows.len(), 1)
    var r0 = rows.row(0)
    assert_equal(r0.column_count(), 5)
    assert_equal(String(r0.column_name(1)), "name")
    assert_equal(r0.column_index("payload"), 4)
    assert_equal(r0.get_i64(0), Int64(1))
    assert_equal(String(r0.get_text(1)), "Alice")
    assert_true(r0.get_f64(2) > 4.7 and r0.get_f64(2) < 4.8)
    assert_true(r0.is_null(3))
    var blob_span = r0.get_blob(4)
    assert_equal(len(blob_span), 4)
    assert_equal(blob_span[0], UInt8(0xDE))
    assert_equal(blob_span[3], UInt8(0xEF))
    var copied_name = r0.copy_text_into_region(1, copy_alloc)
    assert_equal(len(copied_name), 5)
    assert_equal(copy_mem.usage().active, 1)
    _ = copied_name^
    assert_equal(copy_mem.usage().active, 0)
    _ = rows^

    # Empty text column copied into region MUST preserve exact length 0 (zero silent 1-byte clamp).
    var empty_rows = client.query_rows_blocking(
        OneShotStatement.static_sql("SELECT ''")
    )
    var empty_row = empty_rows.row(0)
    var copied_empty = empty_row.copy_text_into_region(0, copy_alloc)
    assert_equal(len(copied_empty), 0)
    assert_equal(copy_mem.usage().active, 0)
    _ = copied_empty^
    _ = empty_rows^

    # 8. Linear SqlTransaction (`BEGIN IMMEDIATE`) + nested SqlSavepoint (release & rollback_to) + rollback!
    var session = _run_ok(
        client.open_session(c), control_mem, sql_alloc, shared_rt
    ).take()
    try:
        var tx = _run_ok(
            session.begin_transaction(c), control_mem, sql_alloc, shared_rt
        ).take()
        try:
            _ = _run_ok(
                tx.execute(
                    c,
                    OneShotStatement.static_sql(
                        "INSERT INTO accounts (id, name, balance_cents, rating)"
                        " VALUES (2, 'Bob', 1000, 5.0)"
                    ),
                ),
                control_mem,
                sql_alloc,
                shared_rt,
            )

            # Savepoint 1 -> insert id=3 -> rollback_to (undoes id=3)
            var sp1 = _run_ok(
                tx.savepoint(c), control_mem, sql_alloc, shared_rt
            ).take()
            try:
                _ = _run_ok(
                    sp1.execute(
                        c,
                        OneShotStatement.static_sql(
                            "INSERT INTO accounts (id, name, balance_cents,"
                            " rating) VALUES (3, 'Temp', 1, 1.0)"
                        ),
                    ),
                    control_mem,
                    sql_alloc,
                    shared_rt,
                )
            except err:
                _run_settle(
                    sp1^.rollback_to(c), control_mem, sql_alloc, shared_rt
                )
                raise err^
            _ = _run_ok(sp1^.rollback_to(c), control_mem, sql_alloc, shared_rt)

            # Savepoint 2 -> insert id=4 -> release (keeps id=4)
            var sp2 = _run_ok(
                tx.savepoint(c), control_mem, sql_alloc, shared_rt
            ).take()
            try:
                _ = _run_ok(
                    sp2.execute(
                        c,
                        OneShotStatement.static_sql(
                            "INSERT INTO accounts (id, name, balance_cents,"
                            " rating) VALUES (4, 'Carol', 3000, 4.9)"
                        ),
                    ),
                    control_mem,
                    sql_alloc,
                    shared_rt,
                )
            except err:
                _run_settle(
                    sp2^.rollback_to(c), control_mem, sql_alloc, shared_rt
                )
                raise err^
            _ = _run_ok(sp2^.release(c), control_mem, sql_alloc, shared_rt)
        except err:
            _run_settle(tx^.rollback(c), control_mem, sql_alloc, shared_rt)
            raise err^

        # Linear commit consumes `tx`!
        _ = _run_ok(tx^.commit(c), control_mem, sql_alloc, shared_rt)

        # Second transaction -> insert id=5 -> linear rollback consumes `tx2`!
        var tx2 = _run_ok(
            session.begin_transaction(c), control_mem, sql_alloc, shared_rt
        ).take()
        try:
            _ = _run_ok(
                tx2.execute(
                    c,
                    OneShotStatement.static_sql(
                        "INSERT INTO accounts (id, name, balance_cents, rating)"
                        " VALUES (5, 'Aborted', 999, 0.0)"
                    ),
                ),
                control_mem,
                sql_alloc,
                shared_rt,
            )
        except err:
            _run_settle(tx2^.rollback(c), control_mem, sql_alloc, shared_rt)
            raise err^
        _ = _run_ok(tx2^.rollback(c), control_mem, sql_alloc, shared_rt)
    except err:
        _run_settle(session^.close(c), control_mem, sql_alloc, shared_rt)
        raise err^
    _ = _run_ok(session^.close(c), control_mem, sql_alloc, shared_rt)

    # Verify exact rows persisted: id 1, 2, 4 (3 total; id 3 & id 5 rolled back!)
    var count = client.scalar_i64_blocking(
        OneShotStatement.static_sql("SELECT COUNT(*) FROM accounts")
    )
    assert_equal(count, Int64(3))

    # 9. Atomic SqlBatch + Streaming SqlCursor!
    var batch = SqlBatch()
    batch.push(
        OneShotStatement.static_sql(
            "INSERT INTO accounts (id, name, balance_cents, rating) VALUES (6,"
            " 'Dave', 400, 4.2)"
        )
    )
    batch.push(
        OneShotStatement.static_sql(
            "INSERT INTO accounts (id, name, balance_cents, rating) VALUES (7,"
            " 'Eve', 600, 4.8)"
        )
    )
    var batch_aff = _run_ok(
        client.batch(c, batch^), control_mem, sql_alloc, shared_rt
    )
    assert_equal(batch_aff, UInt64(2))

    var cursor = _run_ok(
        client.open_cursor(
            c,
            OneShotStatement.static_sql(
                "SELECT id, name FROM accounts ORDER BY id"
            ),
        ),
        control_mem,
        sql_alloc,
        shared_rt,
    ).take()
    var seen = 0
    try:
        while _run_ok(cursor.next(c), control_mem, sql_alloc, shared_rt):
            var cur_row = cursor.current_row()
            assert_equal(cur_row.column_index("name"), 1)
            assert_true(cur_row.get_i64(0) > 0)
            assert_true(len(cur_row.get_text(1).as_bytes()) > 0)
            seen += 1
    except err:
        _run_settle(cursor^.close(c), control_mem, sql_alloc, shared_rt)
        raise err^
    _ = _run_ok(cursor^.close(c), control_mem, sql_alloc, shared_rt)
    assert_equal(seen, 5)

    # 10. 7-partition memory report & 0 active bytes on teardown!
    var report = client.memory_report()
    assert_true(report.committed_bytes >= budget.total_segment_bytes)
    assert_true(report.meta.capacity_bytes >= budget.meta_bytes)
    assert_true(report.sessions.capacity_bytes >= budget.sessions_bytes)
    assert_true(report.row_lanes.capacity_bytes >= budget.row_lanes_bytes)
    assert_true(report.statements.capacity_bytes >= budget.statements_bytes)
    assert_true(report.batches.capacity_bytes >= budget.batches_bytes)
    assert_true(report.rows.capacity_bytes >= budget.rows_bytes)
    assert_true(report.cleanup.capacity_bytes >= budget.cleanup_bytes)
    assert_true(report.statements.peak_bytes > 0)
    assert_true(report.rows.peak_bytes > 0)
    assert_true(report.row_lanes.peak_bytes > 0)

    # Tear down SQL client -> Region[SqlSegment] drops immediately to 0 active slots!
    client.close()
    _ = client^
    assert_equal(sql_mem.usage().active, 0)

    # Tear down Tokio runtime & control memory -> ALL regions drop to 0 active slots!
    _ = c^
    _ = shared_rt^
    _ = standalone_rt^
    assert_equal(tokio_mem.usage().active, 0)
    assert_equal(control_mem.usage().active, 0)
    assert_equal(copy_mem.usage().active, 0)
    _ = sealed^


comptime _ADD5_SCHEMA = (
    SqlSchema()
    .table[
        "products",
        SqlCol["id", SQL_INT64, pk=True],
        SqlCol["slug", SQL_TEXT],
        SqlCol["price_cents", SQL_INT64],
        SqlCol["rating", SQL_REAL],
        SqlCol["active", SQL_BOOL],
        SqlCol["notes", SQL_TEXT, nullable=True],
    ]()
    .table[
        "orders",
        SqlCol["id", SQL_INT64, pk=True],
        SqlCol["product_slug", SQL_TEXT, fk_table="products", fk_col="slug"],
        SqlCol["status", SQL_TEXT],
        SqlCol["qty", SQL_INT64],
    ]()
)

comptime _ADD5_MIGS = StaticMigrationCatalog[
    StaticMigrationStep[
        1,
        "create_products",
        "CREATE TABLE products (id INTEGER PRIMARY KEY, slug TEXT NOT NULL UNIQUE, price_cents INTEGER NOT NULL, rating REAL NOT NULL, active INTEGER NOT NULL, notes TEXT)",
        "DROP TABLE products",
    ],
    StaticMigrationStep[
        2,
        "create_orders",
        "CREATE TABLE orders (id INTEGER PRIMARY KEY, product_slug TEXT NOT NULL REFERENCES products(slug), status TEXT NOT NULL, qty INTEGER NOT NULL)",
        "DROP TABLE orders",
    ],
    StaticMigrationStep[
        3,
        "add_order_tag",
        "ALTER TABLE orders ADD COLUMN tag TEXT",
        "ALTER TABLE orders DROP COLUMN tag",
    ],
]

comptime _ADD5_MIGS_PROOF = verify_migrations_comptime[
    _ADD5_MIGS, verify_reversibility=True
]()

comptime _Q_INS_PRODUCT = _ADD5_SCHEMA.insert[
    "products", Cols["id", "slug", "price_cents", "rating", "active", "notes"]
]()
comptime _Q_FIND_PRODUCT = (
    _ADD5_SCHEMA.select[
        "products", Cols["id", "slug", "price_cents", "rating", "active", "notes"]
    ]()
    .where_eq["id"]()
)
comptime _Q_UPD_PRODUCT = (
    _ADD5_SCHEMA.update["products", Cols["price_cents"]]()
    .where_eq["id"]()
)
comptime _Q_CTE_SUMMARY = checked_raw_sql[
    _ADD5_MIGS,
    "WITH active_p AS (SELECT id, price_cents FROM products WHERE active = ?)"
    " SELECT COUNT(*) AS cnt, COALESCE(SUM(price_cents), 0) AS total_cents FROM active_p",
    expected_params=1,
]()
comptime _Q_FIND_VERIFIED = verify_schema_query_comptime[
    _ADD5_MIGS, type_of(_Q_FIND_PRODUCT)
]()

comptime _ADD5_CAP = SqlCapacities(
    max_connections=UInt32(4),
    sessions=UInt32(6),
    frames_per_session=UInt32(8),
    row_lanes=UInt32(2),
    rows_per_lane=UInt32(8),
    max_columns_per_row=UInt32(8),
    bytes_per_row=UInt32(1024),
    column_name_bytes=UInt32(256),
    column_type_bytes=UInt32(256),
    prepared_statements=UInt32(16),
    statement_sql_bytes=UInt32(1024),
    statement_bindings=UInt32(16),
    statement_binding_bytes=UInt32(1024),
    prepared_batches=UInt32(2),
    statements_per_batch=UInt32(8),
    result_outputs=UInt32(2),
    rows_per_output=UInt32(12),
    cleanup_buffers=UInt32(8),
    cleanup_retained_entries=UInt32(4),
    panic_slots=UInt32(8),
    panic_bytes_per_message=UInt32(256),
    recipe_frames=UInt32(16),
)


@fieldwise_init
struct _ProductRow(Copyable, Movable, UnsafeAuditedCapture):
    var id: Int64
    var slug: String
    var price_cents: Int64
    var rating: Float64
    var active: Bool
    var notes: Optional[String]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


struct _ProductDecoder(RowDecoder):
    comptime Output = _ProductRow

    @staticmethod
    def decode[o: ImmOrigin](row: BorrowedSqlRow[o]) raises SqlError -> _ProductRow:
        return _ProductRow(
            CellCodec.i64_positive(row, "id"),
            CellCodec.choice_text(
                row, "slug", StaticChoices["espresso", "latte", "cortado"]()
            ),
            CellCodec.i64_positive(row, "price_cents"),
            CellCodec.finite_real(row, "rating"),
            CellCodec.bool_strict(row, "active"),
            CellCodec.optional_text(row, "notes"),
        )


struct _SumPricesStep(SqlRowFoldStep):
    comptime Acc = Int64
    comptime Ctx = NoneType

    @staticmethod
    def step[
        o: ImmOrigin
    ](mut acc: Int64, row: BorrowedCursorRow[o], _ctx: NoneType) raises SqlError -> Bool:
        acc += CellCodec.i64(row, "price_cents")
        return True


def _scoped_tx_body(
    var cap: NoneType,
    ref tx: SqlTransaction,
    c: EffectConstruction[SqlError, _SqlEnv],
) -> Effect[UInt64, SqlError, _SqlEnv]:
    _ = cap
    return tx.execute(
        c,
        _Q_INS_PRODUCT.bind(
            Int64(2),
            String("latte"),
            Int64(550),
            Float64(4.8),
            True,
            Optional[String](None),
        ),
    )


def test_addendum5_schema_comptime_verify_and_full_sql_api() raises:
    # 1. Exact comptime Rust demand check & comptime Turso verification witnesses!
    comptime ct_demand = comptime_query_sql_demand[_ADD5_CAP]()
    assert_true(ct_demand.min_total_bytes > 0)
    assert_true(_ADD5_MIGS_PROOF.reversibility_verified)
    assert_equal(_ADD5_MIGS_PROOF.step_count, 3)
    assert_true(_Q_FIND_VERIFIED >= 6)
    comptime_assert_sql_budget[_ADD5_CAP, ct_demand.min_total_bytes + 524288, 64]()

    var demand = query_sql_demand(_ADD5_CAP)
    var budget = SqlSegmentBudget(
        total_segment_bytes=demand.min_total_bytes + 524288,
        alignment=64,
        meta_bytes=demand.min_meta_bytes + 65536,
        sessions_bytes=demand.min_sessions_bytes + 32768,
        row_lanes_bytes=demand.min_row_lanes_bytes + 65536,
        statements_bytes=demand.min_statements_bytes + 32768,
        batches_bytes=demand.min_batches_bytes + 32768,
        rows_bytes=demand.min_rows_bytes + 32768,
        cleanup_bytes=demand.min_cleanup_bytes + 32768,
    )
    var align = budget.alignment
    var tokio_seg_bytes = 1024 * 1024
    var tokio_part = Partition[_TokioSeg](1, tokio_seg_bytes, alignment=align)
    var sql_part = Partition[_SqlSeg](
        1, budget.total_segment_bytes, alignment=align
    )
    var control_part = Partition[_ControlSeg](512, 4096, alignment=64)
    var copy_part = Partition[_CopySeg](16, 1024, alignment=64)
    var root_bytes = (
        PreparedMemory.storage_bytes(0, 0, align)
        + tokio_part.storage_bytes()
        + sql_part.storage_bytes()
        + control_part.storage_bytes()
        + copy_part.storage_bytes()
        + 4 * align
    )
    var plan = MemoryPlan(root_bytes, alignment=align)
    var tokio_reg = plan.partition(tokio_part)
    var sql_reg = plan.partition(sql_part)
    var control_reg = plan.partition(control_part)
    var copy_reg = plan.partition(copy_part)
    var sealed = plan^.seal()

    var tokio_mem = tokio_reg.select(RegionKey[_TokioSeg]()).try_clone()
    var sql_mem = sql_reg.select(RegionKey[_SqlSeg]()).try_clone()
    var control_mem = control_reg.select(RegionKey[_ControlSeg]()).try_clone()
    var copy_mem = copy_reg.select(RegionKey[_CopySeg]()).try_clone()
    var tokio_alloc = RegionAllocator(tokio_mem)
    var sql_alloc = RegionAllocator(sql_mem)

    var standalone_rt = SqlTokioRuntime.prepare(
        tokio_alloc,
        control_mem,
        tokio_seg_bytes,
        align,
        _test_tokio_config(),
    )
    var shared_rt = standalone_rt.shared_runtime(control_mem)
    var opts = _in_memory_options(ack_native=True)
    var client = SqlClient.open(
        sql_alloc, control_mem, shared_rt, _ADD5_CAP, budget, opts
    )
    var c = EffectConstruction[SqlError, _SqlEnv](
        control_mem.try_clone(), _on_mem
    )

    # 2. Migrator: initialize -> plan_up -> up -> two-phase plan_down/down -> re-up!
    var steps = _ADD5_MIGS.to_migration_steps()
    var migrator = SqlMigrator.create(
        client, "", steps, allow_local_maintenance=True
    )
    _ = _run_ok(migrator.initialize(c), control_mem, sql_alloc, shared_rt)
    var pending = _run_ok(migrator.plan_up(c), control_mem, sql_alloc, shared_rt)
    assert_equal(len(pending), 3)
    assert_equal(pending[0], Int64(1))
    assert_equal(pending[2], Int64(3))
    _ = pending^

    var up_n = _run_ok(migrator.migrate_up(c), control_mem, sql_alloc, shared_rt)
    assert_equal(up_n, UInt64(3))

    var dplan = _run_ok(
        migrator.plan_down(c, 1), control_mem, sql_alloc, shared_rt
    ).take()
    var dplan_len = dplan.len()
    var dplan_ver0: Int64
    try:
        dplan_ver0 = dplan.version_at(0)
    except err:
        dplan^.discard()
        raise err
    var rev_n = _run_ok(
        migrator.down(c, dplan^), control_mem, sql_alloc, shared_rt
    )
    assert_equal(dplan_len, 1)
    assert_equal(dplan_ver0, Int64(3))
    assert_equal(rev_n, UInt64(1))
    _ = _run_ok(migrator.migrate_up(c), control_mem, sql_alloc, shared_rt)

    # 3. Async inspect_dirty_effect + binary SHA-384 checksum + interactive locked-tx recovery!
    var clean_dirty = _run_ok(
        migrator.inspect_dirty_effect(c), control_mem, sql_alloc, shared_rt
    )
    assert_false(clean_dirty.present)
    _ = _run_ok(
        client.execute(
            c,
            OneShotStatement.static_sql(
                "UPDATE _sqlx_migrations SET success = 0 WHERE version = 3"
            ),
        ),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    var dirty_now = _run_ok(
        migrator.inspect_dirty_effect(c), control_mem, sql_alloc, shared_rt
    )
    assert_true(dirty_now.present)
    assert_equal(dirty_now.version, Int64(3))
    assert_true(len(dirty_now.checksum_bytes()) > 0)
    assert_equal(len(dirty_now.checksum_hex().as_bytes()), len(dirty_now.checksum_bytes()) * 2)

    var rec_sess = _run_ok(
        migrator.begin_recovery(c), control_mem, sql_alloc, shared_rt
    ).take()
    var rec_info_present: Bool
    var rec_cnt: Int64
    try:
        var rec_info = rec_sess.dirty_info()
        rec_info_present = rec_info.present
        rec_cnt = _run_ok(
            rec_sess.scalar_i64(
                c, OneShotStatement.static_sql("SELECT COUNT(*) FROM products")
            ),
            control_mem,
            sql_alloc,
            shared_rt,
        )
    except err:
        rec_sess^.discard()
        raise err^
    _ = _run_ok(
        rec_sess^.settle(c, RecoveryDecision.step_applied),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    assert_true(rec_info_present)
    assert_equal(rec_cnt, Int64(0))
    _ = migrator^

    # 4. Schema-typed insert + first_decoded + RowDecoder/CellCodec + scalar_f64 + checked_raw_sql CTE + fold_rows!
    _ = _run_ok(
        client.execute(
            c,
            _Q_INS_PRODUCT.bind(
                Int64(1),
                String("espresso"),
                Int64(450),
                Float64(4.9),
                True,
                Optional[String](String("single origin")),
            ),
        ),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    # Scoped `with_transaction_effect` inserts row 2 and commits + closes session automatically!
    var tx_aff = _run_ok(
        with_transaction_effect[NoneType, UInt64, _SqlEnv, _scoped_tx_body](
            c,
            client,
            SqlTransactionMode.immediate,
            None,
        ),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    assert_equal(tx_aff, UInt64(1))

    var decoded_opt = _run_ok(
        client.first_decoded[_ProductDecoder](c, _Q_FIND_PRODUCT.bind(Int64(1))),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    assert_true(Bool(decoded_opt))
    if case .some(ref p) = decoded_opt:
        assert_equal(p.slug, "espresso")
        assert_equal(p.price_cents, Int64(450))
        assert_true(p.active)

    var r_f64 = _run_ok(
        client.scalar_f64(
            c,
            OneShotStatement.static_sql(
                "SELECT rating FROM products WHERE id = 1"
            ),
        ),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    assert_true(r_f64 > Float64(4.8))

    var cte_rows = _run_ok(
        client.query_rows(c, _Q_CTE_SUMMARY.bind(Int64(1))),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    assert_equal(cte_rows.row(0).get_i64(0), Int64(2))
    assert_equal(cte_rows.row(0).get_i64(1), Int64(1000))
    _ = cte_rows^

    var folded_total = _run_ok(
        client.fold_rows[_SumPricesStep](
            c,
            OneShotStatement.static_sql("SELECT price_cents FROM products"),
            Int64(0),
            None,
        ),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    assert_equal(folded_total, Int64(1000))

    # 5. Row-returning `batch_with_results` + runtime `verify_catalog_and_queries_effect`!
    var rb = SqlBatch()
    rb.push(_Q_UPD_PRODUCT.bind(Int64(475), Int64(1)))
    rb.push(_Q_FIND_PRODUCT.bind(Int64(1)))
    var br = _run_ok(
        client.batch_with_results(c, rb^), control_mem, sql_alloc, shared_rt
    )
    assert_true(br.len() >= 2)
    assert_equal(br.total_rows_affected(), UInt64(1))
    _ = br^

    var vqueries = List[SqlVerificationQuery]()
    vqueries.append(
        SqlVerificationQuery(
            String("find_product"),
            _Q_FIND_PRODUCT.sql_string(),
            Int64(1),
        )
    )
    var vrep = _run_ok(
        verify_catalog_and_queries_effect(
            client,
            c,
            String(""),
            _ADD5_MIGS.to_migration_steps(),
            vqueries^,
            True,
        ),
        control_mem,
        sql_alloc,
        shared_rt,
    )
    assert_equal(vrep.migrations_applied, 3)
    assert_equal(vrep.queries_verified, 1)
    assert_true(vrep.reversibility_verified)

    client.close()
    _ = client^
    assert_equal(sql_mem.usage().active, 0)
    _ = c^
    _ = shared_rt^
    _ = standalone_rt^
    assert_equal(tokio_mem.usage().active, 0)
    assert_equal(control_mem.usage().active, 0)
    assert_equal(copy_mem.usage().active, 0)
    _ = sealed^


def main() raises:
    test_comptime_validators_and_demand()
    test_full_sql_runtime_lifecycle()
    test_addendum5_schema_comptime_verify_and_full_sql_api()
    print("PASS: test_sql_runtime")
