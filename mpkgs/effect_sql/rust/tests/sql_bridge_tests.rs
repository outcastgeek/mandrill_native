//! Integration tests for `effect_sql_bridge` (`mpkgs/effect_sql/rust`).
//!
//! Verifies: exact demand validation, `validate_native_memory` honesty, disjoint 7-partition
//! isolation & refusal, CRUD + bindings + FK constraints, `BEGIN IMMEDIATE` transactions +
//! commit/rollback + nested savepoints + `CommitOutcomeUnknown`, `SqlMigrator` up/down/dirty,
//! `PreparedSqlRowLanes` zero-copy row sets + 1-row streaming cursors, non-blocking
//! `MojoWakeSlot` notifications, shared `SqlKernel` pointer, FTS5 (`--features fts`),
//! `ReplicaNotAuthoritative` (`--features sync`), and 0 active bytes + full allocator reclamation.

#![allow(
    clippy::too_many_lines,
    clippy::significant_drop_tightening,
    clippy::unnecessary_box_returns,
    clippy::float_cmp,
    clippy::similar_names,
    clippy::items_after_statements
)]

use core::ffi::c_void;
use effect_sql::SqlError;
use effect_sql_bridge::abi::{
    SQL_OBS_OP_EXECUTE, SQL_OBS_OP_FIRST, SQL_OBS_OP_QUERY, SQL_PHASE_VALIDATE,
    SQL_RECOVERY_STEP_APPLIED, SQL_TX_CONCURRENT, SqlBatchStatement, SqlCapacities,
    SqlCompletionRecord, SqlConnectOptions, SqlDemand, SqlDirtyMigrationInfo, SqlMemoryReport,
    SqlMigrationEntry, SqlObserverCallbacks, SqlOpOutcome, SqlParam, SqlSegmentBudget, SqlStatus,
    SqlVerificationQueryEntry, SqlVerificationSummary,
};
use effect_sql_bridge::client::SqlBridgeClient;
use effect_sql_bridge::{
    effect_sql_batch_results_destroy, effect_sql_batch_results_item_info,
    effect_sql_batch_results_len, effect_sql_batch_results_row_get_i64,
    effect_sql_batch_results_row_get_text, effect_sql_batch_results_start, effect_sql_batch_start,
    effect_sql_client_close, effect_sql_client_destroy, effect_sql_client_kernel_ptr,
    effect_sql_client_open, effect_sql_client_ptr, effect_sql_cursor_close_start,
    effect_sql_cursor_destroy, effect_sql_cursor_next_start, effect_sql_cursor_open_start,
    effect_sql_cursor_row_column_index, effect_sql_cursor_row_get_i64,
    effect_sql_cursor_row_get_text, effect_sql_dirty_handle_destroy, effect_sql_dirty_handle_read,
    effect_sql_down_plan_destroy, effect_sql_down_plan_len, effect_sql_down_plan_version_at,
    effect_sql_execute_blocking, effect_sql_execute_start, effect_sql_first_row_start,
    effect_sql_memory_report, effect_sql_migrator_create, effect_sql_migrator_create_with_options,
    effect_sql_migrator_destroy, effect_sql_migrator_down_plan_start,
    effect_sql_migrator_down_start, effect_sql_migrator_initialize_start,
    effect_sql_migrator_inspect_dirty_blocking, effect_sql_migrator_inspect_dirty_start,
    effect_sql_migrator_plan_down_start, effect_sql_migrator_plan_up_start,
    effect_sql_migrator_recover_begin_start, effect_sql_migrator_up_start, effect_sql_op_destroy,
    effect_sql_op_poll, effect_sql_query_demand, effect_sql_query_rows_blocking,
    effect_sql_query_rows_start, effect_sql_recovery_dirty_info, effect_sql_recovery_scalar_i64_start,
    effect_sql_recovery_settle_start, effect_sql_rows_column_count, effect_sql_rows_column_index,
    effect_sql_rows_column_name, effect_sql_rows_destroy, effect_sql_rows_get_blob,
    effect_sql_rows_get_f64, effect_sql_rows_get_i64, effect_sql_rows_get_text,
    effect_sql_rows_is_null, effect_sql_rows_len, effect_sql_savepoint_begin_start,
    effect_sql_savepoint_release_start, effect_sql_savepoint_rollback_to_start,
    effect_sql_scalar_f64_start, effect_sql_scalar_i64_blocking, effect_sql_session_close_start,
    effect_sql_session_destroy, effect_sql_session_open_start, effect_sql_set_observer,
    effect_sql_tx_begin_start, effect_sql_tx_begin_with_mode_start, effect_sql_tx_commit_start,
    effect_sql_tx_rollback_start, effect_sql_verify_catalog_start,
    effect_sql_verify_summary_destroy, effect_sql_verify_summary_read,
    effect_sql_version_list_destroy, effect_sql_version_list_get, effect_sql_version_list_len,
};
use mojo_effect_bridge::abi::{BridgeStatus, MojoAllocatorVTable, MojoSlice, MojoTokioConfig};
use mojo_effect_bridge::tokio_runtime::StandaloneTokioRuntime;
use std::alloc::{Global, Layout};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

struct TrackedAllocatorState {
    allocs: AtomicUsize,
    deallocs: AtomicUsize,
    active_bytes: AtomicUsize,
    dropped: AtomicUsize,
}

impl TrackedAllocatorState {
    fn new() -> Box<Self> {
        Box::new(Self {
            allocs: AtomicUsize::new(0),
            deallocs: AtomicUsize::new(0),
            active_bytes: AtomicUsize::new(0),
            dropped: AtomicUsize::new(0),
        })
    }

    fn vtable(state: &Self) -> MojoAllocatorVTable {
        MojoAllocatorVTable {
            ctx: core::ptr::from_ref(state).cast_mut().cast::<c_void>(),
            allocate: tracked_alloc,
            deallocate: tracked_dealloc,
            drop_ctx: tracked_drop_ctx,
        }
    }
}

unsafe extern "C" fn tracked_alloc(
    ctx: *mut c_void,
    size: usize,
    align: usize,
    err: *mut i32,
) -> *mut u8 {
    // SAFETY: test passes valid `&TrackedAllocatorState`.
    let state = unsafe { &*ctx.cast::<TrackedAllocatorState>() };
    let Ok(layout) = Layout::from_size_align(size, align) else {
        if !err.is_null() {
            // SAFETY: writable pointer.
            unsafe { *err = BridgeStatus::Invalid.as_i32() };
        }
        return core::ptr::null_mut();
    };
    std::alloc::Allocator::allocate(&Global, layout).map_or_else(
        |_| {
            if !err.is_null() {
                // SAFETY: writable pointer.
                unsafe { *err = BridgeStatus::MemoryBudget.as_i32() };
            }
            core::ptr::null_mut()
        },
        |ptr| {
            state.allocs.fetch_add(1, Ordering::SeqCst);
            state.active_bytes.fetch_add(size, Ordering::SeqCst);
            ptr.as_ptr().cast::<u8>()
        },
    )
}

unsafe extern "C" fn tracked_dealloc(ctx: *mut c_void, ptr: *mut u8, size: usize, align: usize) {
    // SAFETY: test passes valid `&TrackedAllocatorState`.
    let state = unsafe { &*ctx.cast::<TrackedAllocatorState>() };
    if let (Some(nn), Ok(layout)) = (
        std::ptr::NonNull::new(ptr),
        Layout::from_size_align(size, align),
    ) {
        // SAFETY: matches `tracked_alloc`.
        unsafe { std::alloc::Allocator::deallocate(&Global, nn, layout) };
        state.deallocs.fetch_add(1, Ordering::SeqCst);
        state.active_bytes.fetch_sub(size, Ordering::SeqCst);
    }
}

unsafe extern "C" fn tracked_drop_ctx(ctx: *mut c_void) {
    // SAFETY: test passes valid `&TrackedAllocatorState`.
    let state = unsafe { &*ctx.cast::<TrackedAllocatorState>() };
    state.dropped.fetch_add(1, Ordering::SeqCst);
}

struct WakeFlag {
    woken: AtomicBool,
    parker: std::sync::Condvar,
    lock: std::sync::Mutex<bool>,
}

impl WakeFlag {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            woken: AtomicBool::new(false),
            parker: std::sync::Condvar::new(),
            lock: std::sync::Mutex::new(false),
        })
    }

    fn wait_ready(&self) {
        let mut guard = match self.lock.lock() {
            Ok(g) => g,
            Err(poisoned) => poisoned.into_inner(),
        };
        while !*guard {
            let (g, _) = match self.parker.wait_timeout(guard, Duration::from_secs(5)) {
                Ok(pair) => pair,
                Err(poisoned) => poisoned.into_inner(),
            };
            guard = g;
            if !*guard && self.woken.load(Ordering::Acquire) {
                break;
            }
        }
    }
}

unsafe extern "C" fn wake_flag_cb(ctx: *mut c_void) {
    // SAFETY: `ctx` points to live `WakeFlag`.
    let flag = unsafe { &*ctx.cast::<WakeFlag>() };
    flag.woken.store(true, Ordering::Release);
    let mut guard = match flag.lock.lock() {
        Ok(g) => g,
        Err(poisoned) => poisoned.into_inner(),
    };
    *guard = true;
    drop(guard);
    flag.parker.notify_all();
}

fn await_async_op(op: *mut effect_sql_bridge::ops::SqlAsyncOp, flag: &WakeFlag) -> SqlOpOutcome {
    flag.wait_ready();
    let mut outcome = SqlOpOutcome::default();
    let mut poll_rc = SqlStatus::Pending.as_i32();
    for _ in 0..1000 {
        // SAFETY: `op` is live and `outcome` is writable.
        poll_rc = unsafe { effect_sql_op_poll(op, &raw mut outcome) };
        if poll_rc != SqlStatus::Pending.as_i32() {
            break;
        }
        std::thread::yield_now();
    }
    assert_eq!(poll_rc, SqlStatus::Ok.as_i32());
    // SAFETY: op settled and outcome taken.
    unsafe { effect_sql_op_destroy(op) };
    outcome
}

const fn test_capacities() -> SqlCapacities {
    SqlCapacities {
        max_connections: 2,
        sessions: 4,
        frames_per_session: 8,
        row_lanes: 2,
        rows_per_lane: 8,
        max_columns_per_row: 8,
        bytes_per_row: 1024,
        column_name_bytes: 256,
        column_type_bytes: 256,
        prepared_statements: 8,
        statement_sql_bytes: 1024,
        statement_bindings: 16,
        statement_binding_bytes: 1024,
        prepared_batches: 2,
        statements_per_batch: 8,
        result_outputs: 2,
        rows_per_output: 6,
        cleanup_buffers: 8,
        cleanup_retained_entries: 4,
        panic_slots: 16,
        panic_bytes_per_message: 256,
        recipe_frames: 16,
    }
}

fn budget_from_demand(demand: &SqlDemand) -> SqlSegmentBudget {
    let meta = demand.min_meta_bytes + 64 * 1024;
    let sessions = demand.min_sessions_bytes + 32 * 1024;
    let row_lanes = demand.min_row_lanes_bytes + 64 * 1024;
    let statements = demand.min_statements_bytes + 32 * 1024;
    let batches = demand.min_batches_bytes + 32 * 1024;
    let rows = demand.min_rows_bytes + 32 * 1024;
    let cleanup = demand.min_cleanup_bytes + 32 * 1024;
    let total = (meta + sessions + row_lanes + statements + batches + rows + cleanup + 256 * 1024)
        .max(demand.min_total_bytes + 256 * 1024);
    SqlSegmentBudget {
        total_segment_bytes: total,
        alignment: demand.required_alignment.max(64),
        meta_bytes: meta,
        sessions_bytes: sessions,
        row_lanes_bytes: row_lanes,
        statements_bytes: statements,
        batches_bytes: batches,
        rows_bytes: rows,
        cleanup_bytes: cleanup,
    }
}

fn in_memory_options(ack_native: bool, experimental_fts: bool) -> SqlConnectOptions {
    SqlConnectOptions {
        url_or_path: MojoSlice::from_bytes(b":memory:"),
        sync_remote_url: MojoSlice::empty(),
        sync_auth_token: MojoSlice::empty(),
        encryption_cipher: MojoSlice::empty(),
        encryption_hexkey: MojoSlice::empty(),
        sync_client_name: MojoSlice::empty(),
        sync_long_poll_timeout_ms: 0,
        statement_cache_capacity: 0,
        busy_timeout_ms: 2000,
        experimental_features_mask: 0,
        foreign_keys: 1,
        create_if_missing: 1,
        read_only: 0,
        experimental_fts: u8::from(experimental_fts),
        acknowledge_native_turso_memory: u8::from(ack_native),
        in_memory: 1,
        mvcc: 0,
        sync_bootstrap_if_empty: 1,
        sync_logical_mvcc_pull: -1,
        pad: [0; 3],
    }
}

fn make_standalone_tokio() -> Result<(Box<TrackedAllocatorState>, StandaloneTokioRuntime), String> {
    let rt_alloc = TrackedAllocatorState::new();
    let vt = TrackedAllocatorState::vtable(&rt_alloc);
    let cfg = MojoTokioConfig {
        worker_threads: 2,
        max_blocking_threads: 2,
        task_admission_limit: 16,
        blocking_admission_limit: 8,
        prepared_timers: 0,
        install_os_signal_cancel: 0,
        pad: [0; 3],
        diag_entries: 16,
        diag_messages: 16,
        diag_bytes_per_message: 256,
        diag_snapshots: 2,
    };
    let rt = StandaloneTokioRuntime::create(vt, 1024 * 1024, 64, cfg)
        .map_err(|e| format!("failed to create standalone tokio: {e:?}"))?;
    Ok((rt_alloc, rt))
}

#[test]
fn demand_honesty_and_budget_refusal_cleanly_reclaim() -> Result<(), String> {
    // 1. Invalid zero capacity MUST be rejected (zero invented defaults!).
    let mut bad_cap = test_capacities();
    bad_cap.sessions = 0;
    let mut demand = SqlDemand::default();
    let rc = unsafe { effect_sql_query_demand(&raw const bad_cap, &raw mut demand) };
    assert_eq!(rc, SqlStatus::Invalid.as_i32());

    // 2. Valid demand returns strict non-zero floors for all 7 partitions.
    let cap = test_capacities();
    let rc = unsafe { effect_sql_query_demand(&raw const cap, &raw mut demand) };
    assert_eq!(rc, SqlStatus::Ok.as_i32());
    assert!(demand.min_total_bytes > 0);
    assert!(demand.required_alignment >= 64);
    assert!(demand.min_meta_bytes > 0);
    assert!(demand.min_sessions_bytes > 0);
    assert!(demand.min_row_lanes_bytes > 0);
    assert!(demand.min_statements_bytes > 0);
    assert!(demand.min_batches_bytes > 0);
    assert!(demand.min_rows_bytes > 0);
    assert!(demand.min_cleanup_bytes > 0);

    let (rt_alloc, rt) = make_standalone_tokio()?;

    // 3. `validate_native_memory` honesty gate: unacknowledged native Turso memory MUST fail!
    let sql_alloc_honesty = TrackedAllocatorState::new();
    let budget = budget_from_demand(&demand);
    let unacked_opts = in_memory_options(false, false);
    let mut status = -1;
    let sql_vtable_honesty = TrackedAllocatorState::vtable(&sql_alloc_honesty);
    let client = unsafe {
        effect_sql_client_open(
            &raw const sql_vtable_honesty,
            &raw const rt.shared,
            &raw const cap,
            &raw const budget,
            &raw const unacked_opts,
            &raw mut status,
        )
    };
    assert!(client.is_null());
    assert_eq!(status, SqlStatus::NativeMemoryUnacknowledged.as_i32());
    assert_eq!(sql_alloc_honesty.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(sql_alloc_honesty.dropped.load(Ordering::SeqCst), 1);

    // 4. Undersized partition budget MUST refuse with MemoryBudget and 0 active bytes!
    let sql_alloc_small = TrackedAllocatorState::new();
    let mut tiny_budget = budget;
    tiny_budget.rows_bytes = demand.min_rows_bytes.saturating_sub(4096);
    let acked_opts = in_memory_options(true, false);
    let mut status2 = -1;
    let sql_vtable_small = TrackedAllocatorState::vtable(&sql_alloc_small);
    let client2 = unsafe {
        effect_sql_client_open(
            &raw const sql_vtable_small,
            &raw const rt.shared,
            &raw const cap,
            &raw const tiny_budget,
            &raw const acked_opts,
            &raw mut status2,
        )
    };
    assert!(client2.is_null());
    assert_eq!(status2, SqlStatus::MemoryBudget.as_i32());
    assert_eq!(sql_alloc_small.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(sql_alloc_small.dropped.load(Ordering::SeqCst), 1);

    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
fn crud_params_constraints_zero_copy_rows_and_partition_isolation() -> Result<(), String> {
    let cap = test_capacities();
    let mut demand = SqlDemand::default();
    assert_eq!(
        unsafe { effect_sql_query_demand(&raw const cap, &raw mut demand) },
        SqlStatus::Ok.as_i32()
    );
    let budget = budget_from_demand(&demand);
    let (rt_alloc, rt) = make_standalone_tokio()?;
    let sql_alloc = TrackedAllocatorState::new();
    let vt = TrackedAllocatorState::vtable(&sql_alloc);
    let opts = in_memory_options(true, false);

    let mut status = -1;
    let client = unsafe {
        effect_sql_client_open(
            &raw const vt,
            &raw const rt.shared,
            &raw const cap,
            &raw const budget,
            &raw const opts,
            &raw mut status,
        )
    };
    assert_eq!(status, SqlStatus::Ok.as_i32());
    assert!(!client.is_null());

    // Verify shared SqlKernel & SqlClient pointers are live and match Rust methods!
    let kernel_ptr = unsafe { effect_sql_client_kernel_ptr(client) };
    let client_ptr = unsafe { effect_sql_client_ptr(client) };
    assert!(!kernel_ptr.is_null());
    assert!(!client_ptr.is_null());
    let client_ref: &SqlBridgeClient = unsafe { &*client };
    assert_eq!(
        kernel_ptr,
        core::ptr::from_ref(client_ref.kernel()).cast::<c_void>()
    );
    assert_eq!(
        client_ptr,
        core::ptr::from_ref(client_ref.client()).cast::<c_void>()
    );

    // Verify memory report reports all 7 disjoint partitions!
    let mut report = SqlMemoryReport::default();
    assert_eq!(
        unsafe { effect_sql_memory_report(client, &raw mut report) },
        SqlStatus::Ok.as_i32()
    );
    assert!(report.committed_bytes >= budget.total_segment_bytes);
    assert!(report.sessions.capacity_bytes >= budget.sessions_bytes);
    assert!(report.row_lanes.capacity_bytes >= budget.row_lanes_bytes);
    assert!(report.statements.capacity_bytes >= budget.statements_bytes);
    assert!(report.batches.capacity_bytes >= budget.batches_bytes);
    assert!(report.rows.capacity_bytes >= budget.rows_bytes);
    assert!(report.cleanup.capacity_bytes >= budget.cleanup_bytes);

    // Create parent + child tables to verify foreign_keys = ON constraint enforcement.
    let ddl1 = MojoSlice::from_bytes(
        b"CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT NOT NULL)",
    );
    let ddl2 = MojoSlice::from_bytes(
        b"CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER NOT NULL REFERENCES customers(id), drink TEXT NOT NULL, price REAL NOT NULL, payload BLOB, note TEXT)",
    );
    let mut affected = 0u64;
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const ddl1,
                core::ptr::null(),
                0,
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const ddl2,
                core::ptr::null(),
                0,
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );

    // Insert customer + order via async execute + MojoWakeSlot!
    let ins_cust = MojoSlice::from_bytes(b"INSERT INTO customers (id, name) VALUES (?, ?)");
    let cust_params = [SqlParam::int64(7), SqlParam::text(b"Ada")];
    let flag = WakeFlag::new();
    let mut st = -1;
    let op = unsafe {
        effect_sql_execute_start(
            client,
            core::ptr::null(),
            &raw const ins_cust,
            cust_params.as_ptr(),
            cust_params.len(),
            Arc::as_ptr(&flag).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    assert_eq!(st, SqlStatus::Ok.as_i32());
    let out = await_async_op(op, &flag);
    assert_eq!(out.status, SqlStatus::Ok.as_i32());
    assert_eq!(out.u64_val, 1);

    // Foreign key violation MUST classify as SqlStatus::Constraint!
    let ins_bad_fk = MojoSlice::from_bytes(
        b"INSERT INTO orders (id, customer_id, drink, price, payload, note) VALUES (?, ?, ?, ?, ?, ?)",
    );
    let bad_params = [
        SqlParam::int64(99),
        SqlParam::int64(999),
        SqlParam::text(b"espresso"),
        SqlParam::float64(3.5),
        SqlParam::blob(b"\xde\xad\xbe\xef"),
        SqlParam::null(),
    ];
    let fk_rc = unsafe {
        effect_sql_execute_blocking(
            client,
            core::ptr::null(),
            &raw const ins_bad_fk,
            bad_params.as_ptr(),
            bad_params.len(),
            &raw mut affected,
        )
    };
    assert_eq!(fk_rc, SqlStatus::Constraint.as_i32());

    // Valid parameterized insert with all 5 SQL types (INT, TEXT, REAL, BLOB, NULL).
    let good_params = [
        SqlParam::int64(1),
        SqlParam::int64(7),
        SqlParam::text(b"flat white"),
        SqlParam::float64(4.25),
        SqlParam::blob(&[0xca, 0xfe, 0xba, 0xbe]),
        SqlParam::null(),
    ];
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const ins_bad_fk,
                good_params.as_ptr(),
                good_params.len(),
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(affected, 1);

    // Query rows using PreparedSqlRowLanes & verify zero-copy column accessors!
    let sel =
        MojoSlice::from_bytes(b"SELECT id, drink, price, payload, note FROM orders WHERE id = ?");
    let sel_params = [SqlParam::int64(1)];
    let mut q_status = -1;
    let rows = unsafe {
        effect_sql_query_rows_blocking(
            client,
            core::ptr::null(),
            &raw const sel,
            sel_params.as_ptr(),
            sel_params.len(),
            &raw mut q_status,
        )
    };
    assert_eq!(q_status, SqlStatus::Ok.as_i32());
    assert!(!rows.is_null());
    assert_eq!(unsafe { effect_sql_rows_len(rows) }, 1);
    assert_eq!(unsafe { effect_sql_rows_column_count(rows, 0) }, 5);

    let mut col_name = MojoSlice::empty();
    assert_eq!(
        unsafe { effect_sql_rows_column_name(rows, 0, 1, &raw mut col_name) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(unsafe { col_name.as_bytes() }, Some(b"drink".as_slice()));

    let mut drink_idx = 99usize;
    let drink_lookup = MojoSlice::from_bytes(b"drink");
    assert_eq!(
        unsafe {
            effect_sql_rows_column_index(rows, 0, &raw const drink_lookup, &raw mut drink_idx)
        },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(drink_idx, 1);

    let mut id_val = 0i64;
    assert_eq!(
        unsafe { effect_sql_rows_get_i64(rows, 0, 0, &raw mut id_val) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(id_val, 1);

    let mut drink_slice = MojoSlice::empty();
    assert_eq!(
        unsafe { effect_sql_rows_get_text(rows, 0, 1, &raw mut drink_slice) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe { drink_slice.as_bytes() },
        Some(b"flat white".as_slice())
    );

    let mut price_val = 0.0f64;
    assert_eq!(
        unsafe { effect_sql_rows_get_f64(rows, 0, 2, &raw mut price_val) },
        SqlStatus::Ok.as_i32()
    );
    assert!((price_val - 4.25).abs() < 1e-9);

    let mut blob_slice = MojoSlice::empty();
    assert_eq!(
        unsafe { effect_sql_rows_get_blob(rows, 0, 3, &raw mut blob_slice) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe { blob_slice.as_bytes() },
        Some([0xca, 0xfe, 0xba, 0xbe].as_slice())
    );

    let mut is_null = 0u8;
    assert_eq!(
        unsafe { effect_sql_rows_is_null(rows, 0, 4, &raw mut is_null) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(is_null, 1);

    // Partition isolation check: hold BOTH result_outputs slots (`result_outputs = 2`),
    // then a 3rd query_rows MUST refuse with MemoryNoSlot while execute() still succeeds!
    let mut q_status2 = -1;
    let rows2 = unsafe {
        effect_sql_query_rows_blocking(
            client,
            core::ptr::null(),
            &raw const sel,
            sel_params.as_ptr(),
            sel_params.len(),
            &raw mut q_status2,
        )
    };
    assert_eq!(q_status2, SqlStatus::Ok.as_i32());
    assert!(!rows2.is_null());

    let mut q_status3 = -1;
    let rows3 = unsafe {
        effect_sql_query_rows_blocking(
            client,
            core::ptr::null(),
            &raw const sel,
            sel_params.as_ptr(),
            sel_params.len(),
            &raw mut q_status3,
        )
    };
    assert!(rows3.is_null());
    assert_eq!(q_status3, SqlStatus::MemoryNoSlot.as_i32());

    // Sibling partition `sql.statements` + `sql.sessions` still work while `sql.rows` is full!
    let mut count_val = 0i64;
    let cnt_sql = MojoSlice::from_bytes(b"UPDATE orders SET price = ? WHERE id = ?");
    let upd_params = [SqlParam::float64(4.5), SqlParam::int64(1)];
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const cnt_sql,
                upd_params.as_ptr(),
                upd_params.len(),
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(affected, 1);

    // Oversized SQL (> statement_sql_bytes=1024) refuses strictly in `sql.statements`!
    let huge_sql_vec = vec![b' '; 2048];
    let huge_slice = MojoSlice::from_bytes(&huge_sql_vec);
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const huge_slice,
                core::ptr::null(),
                0,
                &raw mut affected,
            )
        },
        SqlStatus::Invalid.as_i32()
    );
    let mut huge_valid = String::from("SELECT ");
    huge_valid.push_str(&"1+".repeat(600));
    huge_valid.push('1');
    let huge_valid_slice = MojoSlice::from_bytes(huge_valid.as_bytes());
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const huge_valid_slice,
                core::ptr::null(),
                0,
                &raw mut affected,
            )
        },
        SqlStatus::MemoryTooLarge.as_i32()
    );

    // Release both held row sets -> `sql.rows` slot immediately reusable!
    unsafe { effect_sql_rows_destroy(rows) };
    unsafe { effect_sql_rows_destroy(rows2) };

    let scalar_sql = MojoSlice::from_bytes(b"SELECT COUNT(*) FROM orders");
    assert_eq!(
        unsafe {
            effect_sql_scalar_i64_blocking(
                client,
                core::ptr::null(),
                &raw const scalar_sql,
                core::ptr::null(),
                0,
                &raw mut count_val,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(count_val, 1);

    // RowAbsent check
    let absent_sql = MojoSlice::from_bytes(b"SELECT id FROM orders WHERE id = 99999");
    assert_eq!(
        unsafe {
            effect_sql_scalar_i64_blocking(
                client,
                core::ptr::null(),
                &raw const absent_sql,
                core::ptr::null(),
                0,
                &raw mut count_val,
            )
        },
        SqlStatus::RowAbsent.as_i32()
    );

    // Teardown -> assert 0 active bytes & exact allocator reclamation!
    unsafe { effect_sql_client_close(client) };
    unsafe { effect_sql_client_destroy(client) };
    assert_eq!(sql_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(
        sql_alloc.allocs.load(Ordering::SeqCst),
        sql_alloc.deallocs.load(Ordering::SeqCst)
    );
    assert_eq!(sql_alloc.dropped.load(Ordering::SeqCst), 1);

    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
fn transactions_savepoints_batches_streaming_cursor_and_commit_unknown() -> Result<(), String> {
    // Verify CommitOutcomeUnknown classification invariant directly!
    let unknown_err = SqlError::CommitOutcomeUnknown(effect_sql::sqlx::Error::Protocol(
        "simulated lost commit ack".into(),
    ));
    let meta = SqlStatus::classify_sql_error(&unknown_err);
    assert_eq!(meta.status, SqlStatus::CommitOutcomeUnknown);
    assert_eq!(meta.outcome_uncertain, 1);

    let cap = test_capacities();
    let mut demand = SqlDemand::default();
    assert_eq!(
        unsafe { effect_sql_query_demand(&raw const cap, &raw mut demand) },
        SqlStatus::Ok.as_i32()
    );
    let budget = budget_from_demand(&demand);
    let (rt_alloc, rt) = make_standalone_tokio()?;
    let sql_alloc = TrackedAllocatorState::new();
    let vt = TrackedAllocatorState::vtable(&sql_alloc);
    let opts = in_memory_options(true, false);

    let mut status = -1;
    let client = unsafe {
        effect_sql_client_open(
            &raw const vt,
            &raw const rt.shared,
            &raw const cap,
            &raw const budget,
            &raw const opts,
            &raw mut status,
        )
    };
    assert_eq!(status, SqlStatus::Ok.as_i32());

    let ddl =
        MojoSlice::from_bytes(b"CREATE TABLE ledger (id INTEGER PRIMARY KEY, label TEXT NOT NULL)");
    let mut affected = 0u64;
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const ddl,
                core::ptr::null(),
                0,
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );

    // 1. Open session -> BEGIN IMMEDIATE -> insert row 1 -> nested savepoint -> insert row 2 ->
    //    rollback savepoint -> nested savepoint -> insert row 3 -> release savepoint -> COMMIT!
    let flag = WakeFlag::new();
    let mut st = -1;
    let sess_op = unsafe {
        effect_sql_session_open_start(
            client,
            Arc::as_ptr(&flag).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    let sess_out = await_async_op(sess_op, &flag);
    assert_eq!(sess_out.status, SqlStatus::Ok.as_i32());
    let sess = sess_out
        .handle
        .cast::<effect_sql_bridge::ops::SqlSessionHandle>();

    let f2 = WakeFlag::new();
    let tx_op = unsafe {
        effect_sql_tx_begin_start(
            sess,
            Arc::as_ptr(&f2).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    let tx_out = await_async_op(tx_op, &f2);
    assert_eq!(tx_out.status, SqlStatus::Ok.as_i32());
    let tx = tx_out
        .handle
        .cast::<effect_sql_bridge::ops::SqlSessionHandle>();

    let ins = MojoSlice::from_bytes(b"INSERT INTO ledger (id, label) VALUES (?, ?)");
    let p1 = [SqlParam::int64(1), SqlParam::text(b"outer")];
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                tx,
                &raw const ins,
                p1.as_ptr(),
                p1.len(),
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );

    // Savepoint 1: insert row 2, then ROLLBACK TO savepoint 1!
    let f3 = WakeFlag::new();
    let sp1_op = unsafe {
        effect_sql_savepoint_begin_start(
            tx,
            Arc::as_ptr(&f3).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    let sp1 = await_async_op(sp1_op, &f3)
        .handle
        .cast::<effect_sql_bridge::ops::SqlSessionHandle>();

    let p2 = [SqlParam::int64(2), SqlParam::text(b"rolled_back_sp")];
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                sp1,
                &raw const ins,
                p2.as_ptr(),
                p2.len(),
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );

    let f4 = WakeFlag::new();
    let rb_sp1 = unsafe {
        effect_sql_savepoint_rollback_to_start(
            sp1,
            Arc::as_ptr(&f4).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    assert_eq!(await_async_op(rb_sp1, &f4).status, SqlStatus::Ok.as_i32());
    unsafe { effect_sql_session_destroy(sp1) };

    // Savepoint 2: insert row 3, then RELEASE savepoint 2!
    let f5 = WakeFlag::new();
    let sp2_op = unsafe {
        effect_sql_savepoint_begin_start(
            tx,
            Arc::as_ptr(&f5).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    let sp2 = await_async_op(sp2_op, &f5)
        .handle
        .cast::<effect_sql_bridge::ops::SqlSessionHandle>();

    let p3 = [SqlParam::int64(3), SqlParam::text(b"kept_sp")];
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                sp2,
                &raw const ins,
                p3.as_ptr(),
                p3.len(),
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );

    let f6 = WakeFlag::new();
    let rel_sp2 = unsafe {
        effect_sql_savepoint_release_start(
            sp2,
            Arc::as_ptr(&f6).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    assert_eq!(await_async_op(rel_sp2, &f6).status, SqlStatus::Ok.as_i32());
    unsafe { effect_sql_session_destroy(sp2) };

    // Commit outer transaction!
    let f7 = WakeFlag::new();
    let commit_op = unsafe {
        effect_sql_tx_commit_start(
            tx,
            Arc::as_ptr(&f7).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    assert_eq!(
        await_async_op(commit_op, &f7).status,
        SqlStatus::Ok.as_i32()
    );
    unsafe { effect_sql_session_destroy(tx) };

    // Begin a second transaction on the same session and ROLLBACK it!
    let f8 = WakeFlag::new();
    let tx2 = await_async_op(
        unsafe {
            effect_sql_tx_begin_start(
                sess,
                Arc::as_ptr(&f8).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f8,
    )
    .handle
    .cast::<effect_sql_bridge::ops::SqlSessionHandle>();

    let p4 = [SqlParam::int64(4), SqlParam::text(b"rolled_back_tx")];
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                tx2,
                &raw const ins,
                p4.as_ptr(),
                p4.len(),
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );

    let f9 = WakeFlag::new();
    let rb_tx2 = unsafe {
        effect_sql_tx_rollback_start(
            tx2,
            Arc::as_ptr(&f9).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    assert_eq!(await_async_op(rb_tx2, &f9).status, SqlStatus::Ok.as_i32());
    unsafe { effect_sql_session_destroy(tx2) };

    // Close session cleanly.
    let f10 = WakeFlag::new();
    let close_sess = unsafe {
        effect_sql_session_close_start(
            sess,
            Arc::as_ptr(&f10).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    assert_eq!(
        await_async_op(close_sess, &f10).status,
        SqlStatus::Ok.as_i32()
    );
    unsafe { effect_sql_session_destroy(sess) };

    // Verify exact committed state: rows 1 and 3 only!
    let cnt_sql = MojoSlice::from_bytes(b"SELECT COUNT(*) FROM ledger");
    let mut cnt = 0i64;
    assert_eq!(
        unsafe {
            effect_sql_scalar_i64_blocking(
                client,
                core::ptr::null(),
                &raw const cnt_sql,
                core::ptr::null(),
                0,
                &raw mut cnt,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(cnt, 2);

    // 2. Atomic batch: insert 10 rows across two batches (exceeding rows_per_lane=8 when scanning!)
    let b1_p = [
        [SqlParam::int64(10), SqlParam::text(b"b10")],
        [SqlParam::int64(11), SqlParam::text(b"b11")],
        [SqlParam::int64(12), SqlParam::text(b"b12")],
        [SqlParam::int64(13), SqlParam::text(b"b13")],
        [SqlParam::int64(14), SqlParam::text(b"b14")],
        [SqlParam::int64(15), SqlParam::text(b"b15")],
        [SqlParam::int64(16), SqlParam::text(b"b16")],
        [SqlParam::int64(17), SqlParam::text(b"b17")],
    ];
    let batch_stmts: Vec<SqlBatchStatement> = b1_p
        .iter()
        .map(|ps| SqlBatchStatement {
            sql: ins,
            params: ps.as_ptr(),
            param_count: ps.len(),
        })
        .collect();
    let fb = WakeFlag::new();
    let batch_op = unsafe {
        effect_sql_batch_start(
            client,
            core::ptr::null(),
            batch_stmts.as_ptr(),
            batch_stmts.len(),
            Arc::as_ptr(&fb).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    let batch_out = await_async_op(batch_op, &fb);
    assert_eq!(batch_out.status, SqlStatus::Ok.as_i32());
    assert_eq!(batch_out.u64_val, 8);

    // 3. Query > rows_per_output (10 > 6) via query_rows MUST return SqlStatus::RowLimit!
    let all_sql = MojoSlice::from_bytes(b"SELECT id, label FROM ledger ORDER BY id");
    let fq = WakeFlag::new();
    let q_op = unsafe {
        effect_sql_query_rows_start(
            client,
            core::ptr::null(),
            &raw const all_sql,
            core::ptr::null(),
            0,
            Arc::as_ptr(&fq).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    let q_out = await_async_op(q_op, &fq);
    assert_eq!(q_out.status, SqlStatus::RowLimit.as_i32());
    assert!(q_out.handle.is_null());

    // 4. Streaming cursor scans all 10 rows (> rows_per_lane=8!) cleanly using 1 row cell at a time!
    let fc = WakeFlag::new();
    let cur_open = unsafe {
        effect_sql_cursor_open_start(
            client,
            core::ptr::null(),
            &raw const all_sql,
            core::ptr::null(),
            0,
            Arc::as_ptr(&fc).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    let cur_out = await_async_op(cur_open, &fc);
    assert_eq!(cur_out.status, SqlStatus::Ok.as_i32());
    let cur = cur_out
        .handle
        .cast::<effect_sql_bridge::ops::SqlCursorHandle>();

    let mut streamed_ids = Vec::new();
    loop {
        let fnx = WakeFlag::new();
        let next_op = unsafe {
            effect_sql_cursor_next_start(
                cur,
                Arc::as_ptr(&fnx).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        };
        let next_out = await_async_op(next_op, &fnx);
        assert_eq!(next_out.status, SqlStatus::Ok.as_i32());
        if next_out.bool_val == 0 {
            break;
        }
        let mut id = 0i64;
        assert_eq!(
            unsafe { effect_sql_cursor_row_get_i64(cur, 0, &raw mut id) },
            SqlStatus::Ok.as_i32()
        );
        let mut lbl = MojoSlice::empty();
        assert_eq!(
            unsafe { effect_sql_cursor_row_get_text(cur, 1, &raw mut lbl) },
            SqlStatus::Ok.as_i32()
        );
        assert!(lbl.len > 0);
        streamed_ids.push(id);
    }
    assert_eq!(streamed_ids, vec![1, 3, 10, 11, 12, 13, 14, 15, 16, 17]);

    let fcl = WakeFlag::new();
    let close_cur = unsafe {
        effect_sql_cursor_close_start(
            cur,
            Arc::as_ptr(&fcl).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    assert_eq!(
        await_async_op(close_cur, &fcl).status,
        SqlStatus::Ok.as_i32()
    );
    unsafe { effect_sql_cursor_destroy(cur) };

    unsafe { effect_sql_client_close(client) };
    unsafe { effect_sql_client_destroy(client) };
    assert_eq!(sql_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(sql_alloc.dropped.load(Ordering::SeqCst), 1);
    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
fn migrator_up_down_checksums_and_dirty_inspect() -> Result<(), String> {
    let cap = test_capacities();
    let mut demand = SqlDemand::default();
    assert_eq!(
        unsafe { effect_sql_query_demand(&raw const cap, &raw mut demand) },
        SqlStatus::Ok.as_i32()
    );
    let budget = budget_from_demand(&demand);
    let (rt_alloc, rt) = make_standalone_tokio()?;
    let sql_alloc = TrackedAllocatorState::new();
    let vt = TrackedAllocatorState::vtable(&sql_alloc);
    let opts = in_memory_options(true, false);

    let mut status = -1;
    let client = unsafe {
        effect_sql_client_open(
            &raw const vt,
            &raw const rt.shared,
            &raw const cap,
            &raw const budget,
            &raw const opts,
            &raw mut status,
        )
    };
    assert_eq!(status, SqlStatus::Ok.as_i32());

    // 1. Out-of-order versions MUST fail MigrationCatalog::new validation!
    let bad_entries = [
        SqlMigrationEntry {
            version: 2,
            no_tx: 0,
            pad: [0; 7],
            name: MojoSlice::from_bytes(b"second"),
            up_sql: MojoSlice::from_bytes(b"CREATE TABLE t2(id INTEGER)"),
            down_sql: MojoSlice::empty(),
        },
        SqlMigrationEntry {
            version: 1,
            no_tx: 0,
            pad: [0; 7],
            name: MojoSlice::from_bytes(b"first"),
            up_sql: MojoSlice::from_bytes(b"CREATE TABLE t1(id INTEGER)"),
            down_sql: MojoSlice::empty(),
        },
    ];
    let mut mst = -1;
    let bad_mig = unsafe {
        effect_sql_migrator_create(
            client,
            core::ptr::null(),
            bad_entries.as_ptr(),
            bad_entries.len(),
            &raw mut mst,
        )
    };
    assert!(bad_mig.is_null());
    assert_eq!(mst, SqlStatus::Migration.as_i32());

    // 2. Valid 2-step reversible catalog -> up -> idempotent up -> inspect_dirty (none) -> down(1) -> up!
    let entries = [
        SqlMigrationEntry {
            version: 1,
            no_tx: 0,
            pad: [0; 7],
            name: MojoSlice::from_bytes(b"create_items"),
            up_sql: MojoSlice::from_bytes(
                b"CREATE TABLE items (id INTEGER PRIMARY KEY, sku TEXT NOT NULL)",
            ),
            down_sql: MojoSlice::from_bytes(b"DROP TABLE items"),
        },
        SqlMigrationEntry {
            version: 2,
            no_tx: 0,
            pad: [0; 7],
            name: MojoSlice::from_bytes(b"create_tags"),
            up_sql: MojoSlice::from_bytes(
                b"CREATE TABLE tags (id INTEGER PRIMARY KEY, label TEXT NOT NULL)",
            ),
            down_sql: MojoSlice::from_bytes(b"DROP TABLE tags"),
        },
    ];
    let journal = MojoSlice::from_bytes(b"_sqlx_migrations");
    let mig = unsafe {
        effect_sql_migrator_create(
            client,
            &raw const journal,
            entries.as_ptr(),
            entries.len(),
            &raw mut mst,
        )
    };
    assert_eq!(mst, SqlStatus::Ok.as_i32());
    assert!(!mig.is_null());

    let f_up = WakeFlag::new();
    let up_out = await_async_op(
        unsafe {
            effect_sql_migrator_up_start(
                mig,
                Arc::as_ptr(&f_up).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut mst,
            )
        },
        &f_up,
    );
    assert_eq!(up_out.status, SqlStatus::Ok.as_i32());
    assert_eq!(up_out.u64_val, 2);

    // Second up() is idempotent (0 new migrations applied).
    let f_up2 = WakeFlag::new();
    let up_out2 = await_async_op(
        unsafe {
            effect_sql_migrator_up_start(
                mig,
                Arc::as_ptr(&f_up2).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut mst,
            )
        },
        &f_up2,
    );
    assert_eq!(up_out2.status, SqlStatus::Ok.as_i32());
    assert_eq!(up_out2.u64_val, 0);

    // Inspect dirty -> none present.
    let mut dirty = SqlDirtyMigrationInfo::default();
    assert_eq!(
        unsafe { effect_sql_migrator_inspect_dirty_blocking(mig, &raw mut dirty) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(dirty.present, 0);

    // Roll back 1 migration (version 2) -> tags table dropped, items table stays.
    let f_dn = WakeFlag::new();
    let dn_out = await_async_op(
        unsafe {
            effect_sql_migrator_down_start(
                mig,
                1,
                Arc::as_ptr(&f_dn).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut mst,
            )
        },
        &f_dn,
    );
    assert_eq!(dn_out.status, SqlStatus::Ok.as_i32());
    assert_eq!(dn_out.u64_val, 1);

    let chk_journal =
        MojoSlice::from_bytes(b"SELECT COUNT(*) FROM _sqlx_migrations WHERE success = 1");
    let mut applied_cnt = 0i64;
    assert_eq!(
        unsafe {
            effect_sql_scalar_i64_blocking(
                client,
                core::ptr::null(),
                &raw const chk_journal,
                core::ptr::null(),
                0,
                &raw mut applied_cnt,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(applied_cnt, 1);

    // Verify checksum mismatch fails with Migration error when SQL changes!
    let tampered = [SqlMigrationEntry {
        version: 1,
        no_tx: 0,
        pad: [0; 7],
        name: MojoSlice::from_bytes(b"create_items"),
        up_sql: MojoSlice::from_bytes(b"CREATE TABLE items (id INTEGER PRIMARY KEY)"),
        down_sql: MojoSlice::from_bytes(b"DROP TABLE items"),
    }];
    let bad_cs_mig = unsafe {
        effect_sql_migrator_create(
            client,
            &raw const journal,
            tampered.as_ptr(),
            tampered.len(),
            &raw mut mst,
        )
    };
    assert_eq!(mst, SqlStatus::Ok.as_i32());
    let f_bad = WakeFlag::new();
    let bad_out = await_async_op(
        unsafe {
            effect_sql_migrator_up_start(
                bad_cs_mig,
                Arc::as_ptr(&f_bad).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut mst,
            )
        },
        &f_bad,
    );
    assert_eq!(bad_out.status, SqlStatus::Migration.as_i32());
    assert_ne!(bad_out.migration_phase, SQL_PHASE_VALIDATE);

    unsafe { effect_sql_migrator_destroy(bad_cs_mig) };
    unsafe { effect_sql_migrator_destroy(mig) };
    unsafe { effect_sql_client_close(client) };
    unsafe { effect_sql_client_destroy(client) };
    assert_eq!(sql_alloc.active_bytes.load(Ordering::SeqCst), 0);
    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

#[cfg(feature = "fts")]
#[test]
fn fts5_index_and_match_query_work_when_feature_enabled() -> Result<(), String> {
    let cap = test_capacities();
    let mut demand = SqlDemand::default();
    assert_eq!(
        unsafe { effect_sql_query_demand(&raw const cap, &raw mut demand) },
        SqlStatus::Ok.as_i32()
    );
    let budget = budget_from_demand(&demand);
    let (rt_alloc, rt) = make_standalone_tokio()?;
    let sql_alloc = TrackedAllocatorState::new();
    let vt = TrackedAllocatorState::vtable(&sql_alloc);
    let opts = in_memory_options(true, true);

    let mut status = -1;
    let client = unsafe {
        effect_sql_client_open(
            &raw const vt,
            &raw const rt.shared,
            &raw const cap,
            &raw const budget,
            &raw const opts,
            &raw mut status,
        )
    };
    assert_eq!(status, SqlStatus::Ok.as_i32());

    let mut affected = 0u64;
    for stmt in [
        b"CREATE TABLE docs (id INTEGER PRIMARY KEY, body TEXT NOT NULL)".as_slice(),
        b"CREATE INDEX docs_fts ON docs USING fts(body)".as_slice(),
        b"INSERT INTO docs (id, body) VALUES (1, 'oat milk latte'), (2, 'dark roast espresso')"
            .as_slice(),
    ] {
        let s = MojoSlice::from_bytes(stmt);
        assert_eq!(
            unsafe {
                effect_sql_execute_blocking(
                    client,
                    core::ptr::null(),
                    &raw const s,
                    core::ptr::null(),
                    0,
                    &raw mut affected,
                )
            },
            SqlStatus::Ok.as_i32()
        );
    }

    let fts_q = MojoSlice::from_bytes(b"SELECT id FROM docs WHERE fts_match(body, ?)");
    let q_params = [SqlParam::text(b"latte")];
    let mut doc_id = 0i64;
    assert_eq!(
        unsafe {
            effect_sql_scalar_i64_blocking(
                client,
                core::ptr::null(),
                &raw const fts_q,
                q_params.as_ptr(),
                q_params.len(),
                &raw mut doc_id,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(doc_id, 1);

    unsafe { effect_sql_client_close(client) };
    unsafe { effect_sql_client_destroy(client) };
    assert_eq!(sql_alloc.active_bytes.load(Ordering::SeqCst), 0);
    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

#[cfg(feature = "sync")]
#[test]
fn sync_stats_on_local_db_returns_provider_error_and_replica_status_is_preserved()
-> Result<(), String> {
    // 1. Verify ReplicaNotAuthoritative classification invariant!
    let meta = SqlStatus::classify_sql_error(&SqlError::ReplicaNotAuthoritative);
    assert_eq!(meta.status, SqlStatus::ReplicaNotAuthoritative);

    // 2. On a non-sync local pool, `sync_stats` returns an honest error rather than fabricated zeroes.
    let cap = test_capacities();
    let mut demand = SqlDemand::default();
    assert_eq!(
        unsafe { effect_sql_query_demand(&raw const cap, &raw mut demand) },
        SqlStatus::Ok.as_i32()
    );
    let budget = budget_from_demand(&demand);
    let (rt_alloc, rt) = make_standalone_tokio()?;
    let sql_alloc = TrackedAllocatorState::new();
    let vt = TrackedAllocatorState::vtable(&sql_alloc);
    let opts = in_memory_options(true, false);

    let mut status = -1;
    let client = unsafe {
        effect_sql_client_open(
            &raw const vt,
            &raw const rt.shared,
            &raw const cap,
            &raw const budget,
            &raw const opts,
            &raw mut status,
        )
    };
    assert_eq!(status, SqlStatus::Ok.as_i32());

    let mut sync_snapshot = effect_sql_bridge::abi::SqlSyncStats::default();
    let rc = unsafe {
        effect_sql_bridge::effect_sql_sync_stats_blocking(client, &raw mut sync_snapshot)
    };
    assert_ne!(rc, SqlStatus::Ok.as_i32());

    unsafe { effect_sql_client_close(client) };
    unsafe { effect_sql_client_destroy(client) };
    assert_eq!(sql_alloc.active_bytes.load(Ordering::SeqCst), 0);
    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
fn exact_demand_zero_headroom_covers_full_lifecycle() -> Result<(), String> {
    let cap = test_capacities();
    let mut demand = SqlDemand::default();
    assert_eq!(
        unsafe { effect_sql_query_demand(&raw const cap, &raw mut demand) },
        SqlStatus::Ok.as_i32()
    );
    // Exact demand floor with ZERO extra headroom on every single partition!
    let exact_budget = SqlSegmentBudget {
        total_segment_bytes: demand.min_total_bytes,
        alignment: demand.required_alignment,
        meta_bytes: demand.min_meta_bytes,
        sessions_bytes: demand.min_sessions_bytes,
        row_lanes_bytes: demand.min_row_lanes_bytes,
        statements_bytes: demand.min_statements_bytes,
        batches_bytes: demand.min_batches_bytes,
        rows_bytes: demand.min_rows_bytes,
        cleanup_bytes: demand.min_cleanup_bytes,
    };

    let (rt_alloc, rt) = make_standalone_tokio()?;
    let sql_alloc = TrackedAllocatorState::new();
    let vt = TrackedAllocatorState::vtable(&sql_alloc);
    let opts = in_memory_options(true, false);

    let mut status = -1;
    let client = unsafe {
        effect_sql_client_open(
            &raw const vt,
            &raw const rt.shared,
            &raw const cap,
            &raw const exact_budget,
            &raw const opts,
            &raw mut status,
        )
    };
    assert_eq!(status, SqlStatus::Ok.as_i32());
    assert!(!client.is_null());

    // Exact demand frame layout must dominate the upfront PreparedSqlFrameDemand layout.
    let client_ref: &SqlBridgeClient = unsafe { &*client };
    let declared_frame = effect_sql_bridge::demand::run_frame_layout()
        .map_err(|e| format!("run_frame_layout failed: {e:?}"))?;
    let atomic_frame = client_ref.atomic_frame_layout();
    assert!(declared_frame.size() >= atomic_frame.size());
    assert!(declared_frame.align() >= atomic_frame.align());

    // 1. Standalone execute + scalar_i64 + atomic query_rows on exact demand floor.
    let ddl = MojoSlice::from_bytes(b"CREATE TABLE kv (k TEXT PRIMARY KEY, v INTEGER NOT NULL)");
    let mut affected = 0u64;
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const ddl,
                core::ptr::null(),
                0,
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );

    // 2. Standalone PreparedSqlBatchPool atomic batch (2-param + 1-param + 0-param statements).
    let b1_sql = MojoSlice::from_bytes(b"INSERT INTO kv (k, v) VALUES (?, ?)");
    let b1_params = [SqlParam::text(b"alpha"), SqlParam::int64(10)];
    let b2_sql = MojoSlice::from_bytes(b"INSERT INTO kv (k, v) VALUES ('beta', ?)");
    let b2_params = [SqlParam::int64(20)];
    let b3_sql = MojoSlice::from_bytes(b"INSERT INTO kv (k, v) VALUES ('gamma', 30)");
    let batch_entries = [
        SqlBatchStatement {
            sql: b1_sql,
            params: b1_params.as_ptr(),
            param_count: b1_params.len(),
        },
        SqlBatchStatement {
            sql: b2_sql,
            params: b2_params.as_ptr(),
            param_count: b2_params.len(),
        },
        SqlBatchStatement {
            sql: b3_sql,
            params: core::ptr::null(),
            param_count: 0,
        },
    ];
    let b_wake = WakeFlag::new();
    let mut b_status = -1;
    let b_op = unsafe {
        effect_sql_batch_start(
            client,
            core::ptr::null(),
            batch_entries.as_ptr(),
            batch_entries.len(),
            core::ptr::from_ref(&*b_wake).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut b_status,
        )
    };
    assert_eq!(b_status, SqlStatus::Ok.as_i32());
    let b_out = await_async_op(b_op, &b_wake);
    assert_eq!(b_out.status, SqlStatus::Ok.as_i32());
    assert_eq!(b_out.u64_val, 3);

    let sum_sql = MojoSlice::from_bytes(b"SELECT SUM(v) FROM kv");
    let mut sum_val = 0i64;
    assert_eq!(
        unsafe {
            effect_sql_scalar_i64_blocking(
                client,
                core::ptr::null(),
                &raw const sum_sql,
                core::ptr::null(),
                0,
                &raw mut sum_val,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(sum_val, 60);

    let q_sql = MojoSlice::from_bytes(b"SELECT k, v FROM kv WHERE v >= ? ORDER BY v ASC");
    let q_params = [SqlParam::int64(20)];
    let mut q_status = -1;
    let rows_ptr = unsafe {
        effect_sql_query_rows_blocking(
            client,
            core::ptr::null(),
            &raw const q_sql,
            q_params.as_ptr(),
            q_params.len(),
            &raw mut q_status,
        )
    };
    assert_eq!(q_status, SqlStatus::Ok.as_i32());
    assert!(!rows_ptr.is_null());
    assert_eq!(unsafe { effect_sql_rows_len(rows_ptr) }, 2);
    unsafe { effect_sql_rows_destroy(rows_ptr) };

    // 3. Migrator up + down via SqlMigrator::*_effect on exact demand floor.
    let entries = [SqlMigrationEntry {
        version: 1,
        no_tx: 0,
        pad: [0; 7],
        name: MojoSlice::from_bytes(b"create_mig_exact"),
        up_sql: MojoSlice::from_bytes(b"CREATE TABLE mig_exact (id INTEGER PRIMARY KEY)"),
        down_sql: MojoSlice::from_bytes(b"DROP TABLE mig_exact"),
    }];
    let mut m_status = -1;
    let mig = unsafe {
        effect_sql_migrator_create(
            client,
            core::ptr::null(),
            entries.as_ptr(),
            entries.len(),
            &raw mut m_status,
        )
    };
    assert_eq!(m_status, SqlStatus::Ok.as_i32());
    let up_wake = WakeFlag::new();
    let mut up_st = -1;
    let up_op = unsafe {
        effect_sql_migrator_up_start(
            mig,
            core::ptr::from_ref(&*up_wake).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut up_st,
        )
    };
    assert_eq!(up_st, SqlStatus::Ok.as_i32());
    assert_eq!(
        await_async_op(up_op, &up_wake).status,
        SqlStatus::Ok.as_i32()
    );
    let dn_wake = WakeFlag::new();
    let mut dn_st = -1;
    let dn_op = unsafe {
        effect_sql_migrator_down_start(
            mig,
            0,
            core::ptr::from_ref(&*dn_wake).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut dn_st,
        )
    };
    assert_eq!(dn_st, SqlStatus::Ok.as_i32());
    assert_eq!(
        await_async_op(dn_op, &dn_wake).status,
        SqlStatus::Ok.as_i32()
    );
    unsafe { effect_sql_migrator_destroy(mig) };

    // 4. Clean teardown: ZERO leaked bytes across all 7 partitions!
    unsafe { effect_sql_client_close(client) };
    unsafe { effect_sql_client_destroy(client) };
    assert_eq!(sql_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(sql_alloc.dropped.load(Ordering::SeqCst), 1);
    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
fn prepared_statement_direct_bindings_dynamic_batches_and_recover_effect() -> Result<(), String> {
    let cap = test_capacities();
    let mut demand = SqlDemand::default();
    assert_eq!(
        unsafe { effect_sql_query_demand(&raw const cap, &raw mut demand) },
        SqlStatus::Ok.as_i32()
    );
    let budget = budget_from_demand(&demand);
    let (rt_alloc, rt) = make_standalone_tokio()?;
    let sql_alloc = TrackedAllocatorState::new();
    let vt = TrackedAllocatorState::vtable(&sql_alloc);
    let opts = in_memory_options(true, false);

    let mut status = -1;
    let client = unsafe {
        effect_sql_client_open(
            &raw const vt,
            &raw const rt.shared,
            &raw const cap,
            &raw const budget,
            &raw const opts,
            &raw mut status,
        )
    };
    assert_eq!(status, SqlStatus::Ok.as_i32());

    let ddl = MojoSlice::from_bytes(
        b"CREATE TABLE types_t (id INTEGER PRIMARY KEY, f REAL, t TEXT, b BLOB, n TEXT)",
    );
    let mut affected = 0u64;
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const ddl,
                core::ptr::null(),
                0,
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );

    // 1. Direct PreparedSqlStatement 1-param and 2-param updates across all 5 SqlParam variants.
    let ins_id = MojoSlice::from_bytes(b"INSERT INTO types_t (id) VALUES (?)");
    let p_id = [SqlParam::int64(1)];
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const ins_id,
                p_id.as_ptr(),
                p_id.len(),
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );

    let upd_ft = MojoSlice::from_bytes(b"UPDATE types_t SET f = ?, t = ? WHERE id = 1");
    let p_ft = [SqlParam::float64(3.25), SqlParam::text(b"hello")];
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const upd_ft,
                p_ft.as_ptr(),
                p_ft.len(),
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );

    let upd_bn = MojoSlice::from_bytes(b"UPDATE types_t SET b = ?, n = ? WHERE id = 1");
    let p_bn = [SqlParam::blob(&[0xDE, 0xAD, 0xBE, 0xEF]), SqlParam::null()];
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const upd_bn,
                p_bn.as_ptr(),
                p_bn.len(),
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );

    // 2. Standalone PreparedSqlBatchPool rollback on mid-batch PK violation (row 2 must roll back).
    let ok_s = MojoSlice::from_bytes(b"INSERT INTO types_t (id, t) VALUES (?, ?)");
    let ok_p = [SqlParam::int64(2), SqlParam::text(b"should_rollback")];
    let bad_s = MojoSlice::from_bytes(b"INSERT INTO types_t (id, t) VALUES (?, ?)");
    let bad_p = [SqlParam::int64(1), SqlParam::text(b"dup_pk")];
    let rollback_batch = [
        SqlBatchStatement {
            sql: ok_s,
            params: ok_p.as_ptr(),
            param_count: ok_p.len(),
        },
        SqlBatchStatement {
            sql: bad_s,
            params: bad_p.as_ptr(),
            param_count: bad_p.len(),
        },
    ];
    let rb_wake = WakeFlag::new();
    let mut rb_st = -1;
    let rb_op = unsafe {
        effect_sql_batch_start(
            client,
            core::ptr::null(),
            rollback_batch.as_ptr(),
            rollback_batch.len(),
            core::ptr::from_ref(&*rb_wake).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut rb_st,
        )
    };
    assert_eq!(rb_st, SqlStatus::Ok.as_i32());
    assert_eq!(
        await_async_op(rb_op, &rb_wake).status,
        SqlStatus::Constraint.as_i32()
    );

    // 3. Standalone dynamic >=3-param batch (routes via `sql! { kernel_transaction; ... }`) rollback!
    let dyn_ok = MojoSlice::from_bytes(b"INSERT INTO types_t (id, f, t) VALUES (?, ?, ?)");
    let dyn_ok_p = [
        SqlParam::int64(3),
        SqlParam::float64(9.5),
        SqlParam::text(b"dyn_rollback"),
    ];
    let dyn_bad_p = [
        SqlParam::int64(1),
        SqlParam::float64(1.0),
        SqlParam::text(b"dyn_dup"),
    ];
    let dyn_batch = [
        SqlBatchStatement {
            sql: dyn_ok,
            params: dyn_ok_p.as_ptr(),
            param_count: dyn_ok_p.len(),
        },
        SqlBatchStatement {
            sql: dyn_ok,
            params: dyn_bad_p.as_ptr(),
            param_count: dyn_bad_p.len(),
        },
    ];
    let drb_wake = WakeFlag::new();
    let mut drb_st = -1;
    let drb_op = unsafe {
        effect_sql_batch_start(
            client,
            core::ptr::null(),
            dyn_batch.as_ptr(),
            dyn_batch.len(),
            core::ptr::from_ref(&*drb_wake).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut drb_st,
        )
    };
    assert_eq!(drb_st, SqlStatus::Ok.as_i32());
    assert_eq!(
        await_async_op(drb_op, &drb_wake).status,
        SqlStatus::Constraint.as_i32()
    );

    let cnt_sql = MojoSlice::from_bytes(b"SELECT COUNT(*) FROM types_t");
    let mut cnt = 0i64;
    assert_eq!(
        unsafe {
            effect_sql_scalar_i64_blocking(
                client,
                core::ptr::null(),
                &raw const cnt_sql,
                core::ptr::null(),
                0,
                &raw mut cnt,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(cnt, 1);

    // 4. Verify `effect_sql_migrator_recover_start` rejects invalid decision code (`Config`)
    //    AND executes `SqlMigrator::recover_effect` on `RunFrames` for a valid decision code.
    let entries = [SqlMigrationEntry {
        version: 1,
        no_tx: 0,
        pad: [0; 7],
        name: MojoSlice::from_bytes(b"create_mig_rec"),
        up_sql: MojoSlice::from_bytes(b"CREATE TABLE mig_rec (id INTEGER PRIMARY KEY)"),
        down_sql: MojoSlice::from_bytes(b"DROP TABLE mig_rec"),
    }];
    let mut m_st = -1;
    let mig = unsafe {
        effect_sql_migrator_create(
            client,
            core::ptr::null(),
            entries.as_ptr(),
            entries.len(),
            &raw mut m_st,
        )
    };
    assert_eq!(m_st, SqlStatus::Ok.as_i32());
    let rec_wake = WakeFlag::new();
    let mut rec_st = -1;
    let rec_op = unsafe {
        effect_sql_bridge::effect_sql_migrator_recover_start(
            mig,
            99,
            core::ptr::from_ref(&*rec_wake).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut rec_st,
        )
    };
    assert_eq!(rec_st, SqlStatus::Ok.as_i32());
    assert_eq!(
        await_async_op(rec_op, &rec_wake).status,
        SqlStatus::Config.as_i32()
    );

    let rec_wake2 = WakeFlag::new();
    let mut rec_st2 = -1;
    let rec_op2 = unsafe {
        effect_sql_bridge::effect_sql_migrator_recover_start(
            mig,
            effect_sql_bridge::abi::SQL_RECOVERY_STEP_APPLIED,
            core::ptr::from_ref(&*rec_wake2).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut rec_st2,
        )
    };
    assert_eq!(rec_st2, SqlStatus::Ok.as_i32());
    assert_eq!(
        await_async_op(rec_op2, &rec_wake2).status,
        SqlStatus::Migration.as_i32()
    );
    unsafe { effect_sql_migrator_destroy(mig) };

    unsafe { effect_sql_client_close(client) };
    unsafe { effect_sql_client_destroy(client) };
    assert_eq!(sql_alloc.active_bytes.load(Ordering::SeqCst), 0);
    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
fn runner_host_cancellation_uses_owned_cancellation_wait() -> Result<(), String> {
    struct MockDriver {
        cancelled: Arc<AtomicBool>,
        destroyed: Arc<AtomicBool>,
        cancel_to_trigger: Option<effect::Cancellation>,
    }

    unsafe extern "C" fn mock_poll(ctx: *mut c_void) -> i32 {
        let drv = unsafe { &mut *ctx.cast::<MockDriver>() };
        if drv.cancelled.load(Ordering::SeqCst) {
            return SqlStatus::Cancelled.as_i32();
        }
        if let Some(cancel) = drv.cancel_to_trigger.take() {
            std::thread::spawn(move || {
                std::thread::sleep(Duration::from_millis(15));
                let _ = cancel.request();
            });
        }
        SqlStatus::Pending.as_i32()
    }

    unsafe extern "C" fn mock_cancel(ctx: *mut c_void) {
        let drv = unsafe { &*ctx.cast::<MockDriver>() };
        drv.cancelled.store(true, Ordering::SeqCst);
    }

    unsafe extern "C" fn mock_destroy(ctx: *mut c_void) {
        let drv = unsafe { Box::from_raw(ctx.cast::<MockDriver>()) };
        drv.destroyed.store(true, Ordering::SeqCst);
    }

    unsafe extern "C" fn mock_install_waker(
        _ctx: *mut c_void,
        _wake_ctx: *mut c_void,
        _wake_fn: mojo_effect_bridge::abi::MojoWakeFn,
    ) {
    }

    let (rt_alloc, rt) = make_standalone_tokio()?;
    let cancelled = Arc::new(AtomicBool::new(false));
    let destroyed = Arc::new(AtomicBool::new(false));
    let trigger = rt
        .shared
        .cancellation
        .try_clone()
        .map_err(|e| format!("failed to clone host cancellation: {e:?}"))?;
    let drv_ptr = Box::into_raw(Box::new(MockDriver {
        cancelled: Arc::clone(&cancelled),
        destroyed: Arc::clone(&destroyed),
        cancel_to_trigger: Some(trigger),
    }))
    .cast::<c_void>();

    let status = unsafe {
        effect_sql_bridge::effect_sql_run_mojo_effect_blocking(
            &raw const rt.shared,
            drv_ptr,
            mock_poll,
            mock_cancel,
            mock_destroy,
            mock_install_waker,
        )
    };
    assert_eq!(status, SqlStatus::Cancelled.as_i32());
    assert!(cancelled.load(Ordering::SeqCst));
    assert!(destroyed.load(Ordering::SeqCst));
    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
fn regional_gt8_batch_cursor_open_error_cleanup_and_readonly_resource_query() -> Result<(), String>
{
    // 1. Exact-demand client with statements_per_batch = 12 (> MAX_PREPARED_BATCH_ARITY=8)
    //    and prepared_statements = 14 to test regional >8-statement batches + cursor open error cleanup.
    let mut cap = test_capacities();
    cap.prepared_statements = 14;
    cap.statements_per_batch = 12;
    cap.sessions = 2;

    let mut demand = SqlDemand::default();
    assert_eq!(
        unsafe { effect_sql_query_demand(&raw const cap, &raw mut demand) },
        SqlStatus::Ok.as_i32()
    );
    let exact_budget = SqlSegmentBudget {
        total_segment_bytes: demand.min_total_bytes,
        alignment: demand.required_alignment,
        meta_bytes: demand.min_meta_bytes,
        sessions_bytes: demand.min_sessions_bytes,
        row_lanes_bytes: demand.min_row_lanes_bytes,
        statements_bytes: demand.min_statements_bytes,
        batches_bytes: demand.min_batches_bytes,
        rows_bytes: demand.min_rows_bytes,
        cleanup_bytes: demand.min_cleanup_bytes,
    };

    let tmp_path = std::env::temp_dir().join(format!(
        "effect_sql_bridge_ro_test_{}.db",
        std::process::id()
    ));
    let _ = std::fs::remove_file(&tmp_path);
    let path_str = tmp_path.to_string_lossy().into_owned();

    let (rt_alloc, rt) = make_standalone_tokio()?;
    let sql_alloc = TrackedAllocatorState::new();
    let vt = TrackedAllocatorState::vtable(&sql_alloc);
    let rw_opts = SqlConnectOptions {
        url_or_path: MojoSlice::from_bytes(path_str.as_bytes()),
        sync_remote_url: MojoSlice::empty(),
        sync_auth_token: MojoSlice::empty(),
        encryption_cipher: MojoSlice::empty(),
        encryption_hexkey: MojoSlice::empty(),
        sync_client_name: MojoSlice::empty(),
        sync_long_poll_timeout_ms: 0,
        statement_cache_capacity: 0,
        busy_timeout_ms: 2000,
        experimental_features_mask: 0,
        foreign_keys: 1,
        create_if_missing: 1,
        read_only: 0,
        experimental_fts: 0,
        acknowledge_native_turso_memory: 1,
        in_memory: 0,
        mvcc: 0,
        sync_bootstrap_if_empty: 1,
        sync_logical_mvcc_pull: -1,
        pad: [0; 3],
    };

    let mut status = -1;
    let client = unsafe {
        effect_sql_client_open(
            &raw const vt,
            &raw const rt.shared,
            &raw const cap,
            &raw const exact_budget,
            &raw const rw_opts,
            &raw mut status,
        )
    };
    assert_eq!(status, SqlStatus::Ok.as_i32());
    assert!(!client.is_null());

    let ddl = MojoSlice::from_bytes(b"CREATE TABLE bigbatch (id INTEGER PRIMARY KEY, label TEXT)");
    let mut affected = 0u64;
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const ddl,
                core::ptr::null(),
                0,
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );

    // 10-statement standalone batch (> MAX_PREPARED_BATCH_ARITY=8) takes StagedBatch::Regional (memory_vec!).
    let ins = MojoSlice::from_bytes(b"INSERT INTO bigbatch (id, label) VALUES (?, ?)");
    let params_10: Vec<[SqlParam; 2]> = (1..=10)
        .map(|i| [SqlParam::int64(i), SqlParam::text(b"row")])
        .collect();
    let batch_10: Vec<SqlBatchStatement> = params_10
        .iter()
        .map(|ps| SqlBatchStatement {
            sql: ins,
            params: ps.as_ptr(),
            param_count: ps.len(),
        })
        .collect();
    let fb = WakeFlag::new();
    let mut bst = -1;
    let bop = unsafe {
        effect_sql_batch_start(
            client,
            core::ptr::null(),
            batch_10.as_ptr(),
            batch_10.len(),
            Arc::as_ptr(&fb).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut bst,
        )
    };
    assert_eq!(bst, SqlStatus::Ok.as_i32());
    let bout = await_async_op(bop, &fb);
    assert_eq!(bout.status, SqlStatus::Ok.as_i32());
    assert_eq!(bout.u64_val, 10);

    // Repeated cursor_open failures (5 > sessions=2!) MUST release owned sessions cleanly via effect_resource!.
    let bad_cur_sql = MojoSlice::from_bytes(b"SELECT * FROM does_not_exist_table");
    for _ in 0..5 {
        let fc = WakeFlag::new();
        let mut cst = -1;
        let cop = unsafe {
            effect_sql_cursor_open_start(
                client,
                core::ptr::null(),
                &raw const bad_cur_sql,
                core::ptr::null(),
                0,
                Arc::as_ptr(&fc).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut cst,
            )
        };
        assert_eq!(cst, SqlStatus::Ok.as_i32());
        let cout = await_async_op(cop, &fc);
        assert_eq!(cout.status, SqlStatus::Provider.as_i32());
        assert!(cout.handle.is_null());
    }

    // Verify all 10 rows committed and sessions remain completely un-leaked.
    let cnt_sql = MojoSlice::from_bytes(b"SELECT COUNT(*) FROM bigbatch");
    let mut cnt = 0i64;
    assert_eq!(
        unsafe {
            effect_sql_scalar_i64_blocking(
                client,
                core::ptr::null(),
                &raw const cnt_sql,
                core::ptr::null(),
                0,
                &raw mut cnt,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(cnt, 10);

    unsafe { effect_sql_client_close(client) };
    unsafe { effect_sql_client_destroy(client) };
    assert_eq!(sql_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(sql_alloc.dropped.load(Ordering::SeqCst), 1);

    // 2. Reopen read-only and query rows via `query_rows_effect`'s `effect_resource!` path.
    let readonly_alloc = TrackedAllocatorState::new();
    let readonly_vtable = TrackedAllocatorState::vtable(&readonly_alloc);
    let readonly_opts = SqlConnectOptions {
        read_only: 1,
        create_if_missing: 0,
        ..rw_opts
    };
    let mut readonly_status = -1;
    let readonly_client = unsafe {
        effect_sql_client_open(
            &raw const readonly_vtable,
            &raw const rt.shared,
            &raw const cap,
            &raw const exact_budget,
            &raw const readonly_opts,
            &raw mut readonly_status,
        )
    };
    assert_eq!(readonly_status, SqlStatus::Ok.as_i32());
    assert!(!readonly_client.is_null());

    let sel = MojoSlice::from_bytes(b"SELECT id, label FROM bigbatch WHERE id <= ? ORDER BY id");
    let sel_p = [SqlParam::int64(4)];
    let mut q_st = -1;
    let rows = unsafe {
        effect_sql_query_rows_blocking(
            readonly_client,
            core::ptr::null(),
            &raw const sel,
            sel_p.as_ptr(),
            sel_p.len(),
            &raw mut q_st,
        )
    };
    assert_eq!(q_st, SqlStatus::Ok.as_i32());
    assert!(!rows.is_null());
    assert_eq!(unsafe { effect_sql_rows_len(rows) }, 4);
    unsafe { effect_sql_rows_destroy(rows) };

    unsafe { effect_sql_client_close(readonly_client) };
    unsafe { effect_sql_client_destroy(readonly_client) };
    assert_eq!(readonly_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(readonly_alloc.dropped.load(Ordering::SeqCst), 1);

    let _ = std::fs::remove_file(&tmp_path);
    let _ = std::fs::remove_file(format!("{path_str}-wal"));
    let _ = std::fs::remove_file(format!("{path_str}-shm"));
    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
fn minimal_exact_floor_zero_clamps_and_concurrent_zero_headroom() -> Result<(), String> {
    use effect_sql_bridge::demand::{
        CLEANUP_FRAMES_PER_PROTECTED_OP, QUERY_CLEANUP_BUFFERS_PER_RUN, QUERY_PANIC_SLOTS_PER_RUN,
        ROOT_TRANSACTION_PANIC_SLOTS, RUN_CLEANUP_CANCELLATION_LISTENERS, SAVEPOINT_PANIC_SLOTS,
        async_op_handle_capacity, compute_sql_demand, migrator_handle_capacity,
        minimum_panic_slots, recipe_frame_layout, run_cleanup_cancellation_count,
        run_cleanup_frame_count, run_cleanup_frame_layout, run_frame_layout, sql_frame_demand,
        sql_operation_demand, sql_recipe_demand,
    };

    // 0. Verify Stage 3C upfront zero-probe demand & panic-slot constants.
    const {
        assert!(ROOT_TRANSACTION_PANIC_SLOTS > 0);
        assert!(SAVEPOINT_PANIC_SLOTS > 0);
        assert!(QUERY_PANIC_SLOTS_PER_RUN > 0);
        assert!(QUERY_CLEANUP_BUFFERS_PER_RUN > 0);
    }
    let panic_floor =
        minimum_panic_slots(1, 2, 1).map_err(|e| format!("minimum panic slots: {e:?}"))?;
    assert_eq!(
        panic_floor,
        ROOT_TRANSACTION_PANIC_SLOTS + 2 * SAVEPOINT_PANIC_SLOTS + QUERY_PANIC_SLOTS_PER_RUN
    );
    let frame_d = sql_frame_demand().map_err(|e| format!("sql_frame_demand: {e:?}"))?;
    let op_d = sql_operation_demand().map_err(|e| format!("sql_operation_demand: {e:?}"))?;
    let recipe_d = sql_recipe_demand().map_err(|e| format!("sql_recipe_demand: {e:?}"))?;
    assert!(frame_d.maximum_layout().is_ok());
    assert!(op_d.maximum_work_layout().is_ok());
    assert!(recipe_d.frame_count >= 2);

    // 1. Minimal exact-floor capacities verify zero silent floor clamps and zero 4096B page rounding.
    let min_cap = SqlCapacities {
        max_connections: 1,
        sessions: 1,
        frames_per_session: 1,
        row_lanes: 1,
        rows_per_lane: 2,
        max_columns_per_row: 2,
        bytes_per_row: 0,
        column_name_bytes: 16,
        column_type_bytes: 16,
        prepared_statements: 1,
        statement_sql_bytes: 64,
        statement_bindings: 0,
        statement_binding_bytes: 0,
        prepared_batches: 1,
        statements_per_batch: 1,
        result_outputs: 1,
        rows_per_output: 2,
        cleanup_buffers: 1,
        cleanup_retained_entries: 1,
        panic_slots: 0,
        panic_bytes_per_message: 0,
        recipe_frames: 2,
    };
    assert_eq!(RUN_CLEANUP_CANCELLATION_LISTENERS, 0);
    assert_eq!(
        run_cleanup_cancellation_count(&min_cap)
            .map_err(|e| format!("cleanup cancel count: {e:?}"))?,
        1
    );
    assert_eq!(
        run_cleanup_frame_count(&min_cap).map_err(|e| format!("cleanup frame count: {e:?}"))?,
        CLEANUP_FRAMES_PER_PROTECTED_OP
    );
    assert_eq!(
        migrator_handle_capacity(&min_cap).map_err(|e| format!("migrator cap: {e:?}"))?,
        1
    );
    assert_eq!(
        async_op_handle_capacity(&min_cap).map_err(|e| format!("async op cap: {e:?}"))?,
        3
    );

    let recipe_layout = recipe_frame_layout().map_err(|e| format!("recipe layout: {e:?}"))?;
    let work_layout = run_frame_layout().map_err(|e| format!("work layout: {e:?}"))?;
    let cleanup_layout =
        run_cleanup_frame_layout().map_err(|e| format!("cleanup layout: {e:?}"))?;
    assert_eq!(recipe_d.frame_layout, recipe_layout);
    assert!(recipe_layout.size() < 4096);
    assert!(cleanup_layout.size() < work_layout.size());

    let demand = compute_sql_demand(&min_cap).map_err(|e| format!("min demand failed: {e:?}"))?;
    // Sub-4KiB partitions prove PARTITION_ALIGN = 4096 rounding is completely gone.
    assert!(demand.min_sessions_bytes < 4096);
    assert!(demand.min_statements_bytes < 4096);
    assert!(demand.min_rows_bytes < 4096);
    assert_eq!(demand.min_total_bytes % demand.required_alignment, 0);

    let exact_min_budget = SqlSegmentBudget {
        total_segment_bytes: demand.min_total_bytes,
        alignment: demand.required_alignment,
        meta_bytes: demand.min_meta_bytes,
        sessions_bytes: demand.min_sessions_bytes,
        row_lanes_bytes: demand.min_row_lanes_bytes,
        statements_bytes: demand.min_statements_bytes,
        batches_bytes: demand.min_batches_bytes,
        rows_bytes: demand.min_rows_bytes,
        cleanup_bytes: demand.min_cleanup_bytes,
    };

    let (rt_alloc, rt) = make_standalone_tokio()?;
    let sql_alloc = TrackedAllocatorState::new();
    let vt = TrackedAllocatorState::vtable(&sql_alloc);
    let opts = in_memory_options(true, false);
    let mut status = -1;
    let client = unsafe {
        effect_sql_client_open(
            &raw const vt,
            &raw const rt.shared,
            &raw const min_cap,
            &raw const exact_min_budget,
            &raw const opts,
            &raw mut status,
        )
    };
    assert_eq!(status, SqlStatus::Ok.as_i32());
    assert!(!client.is_null());

    // Execute, scalar, query_rows, streaming cursor (protected cleanup!), and migrator on 1-slot exact floor.
    let ddl = MojoSlice::from_bytes(b"CREATE TABLE t (id INTEGER PRIMARY KEY)");
    let mut affected = 0u64;
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const ddl,
                core::ptr::null(),
                0,
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    let ins = MojoSlice::from_bytes(b"INSERT INTO t VALUES (7)");
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const ins,
                core::ptr::null(),
                0,
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    let sel = MojoSlice::from_bytes(b"SELECT id FROM t");
    let mut val = 0i64;
    assert_eq!(
        unsafe {
            effect_sql_scalar_i64_blocking(
                client,
                core::ptr::null(),
                &raw const sel,
                core::ptr::null(),
                0,
                &raw mut val,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(val, 7);

    // Streaming cursor exercises `effect_resource!` + `ensuring_release` on `cleanup_buffers = 1`.
    let c_wake = WakeFlag::new();
    let mut c_st = -1;
    let c_op = unsafe {
        effect_sql_cursor_open_start(
            client,
            core::ptr::null(),
            &raw const sel,
            core::ptr::null(),
            0,
            Arc::as_ptr(&c_wake).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut c_st,
        )
    };
    assert_eq!(c_st, SqlStatus::Ok.as_i32());
    let c_out = await_async_op(c_op, &c_wake);
    assert_eq!(c_out.status, SqlStatus::Ok.as_i32());
    let cursor = c_out
        .handle
        .cast::<effect_sql_bridge::ops::SqlCursorHandle>();
    assert!(!cursor.is_null());

    let n_wake = WakeFlag::new();
    let n_op = unsafe {
        effect_sql_cursor_next_start(
            cursor,
            Arc::as_ptr(&n_wake).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut c_st,
        )
    };
    assert_eq!(c_st, SqlStatus::Ok.as_i32());
    let n_out = await_async_op(n_op, &n_wake);
    assert_eq!(n_out.status, SqlStatus::Ok.as_i32());
    assert_eq!(n_out.bool_val, 1);
    let mut cur_id = 0i64;
    assert_eq!(
        unsafe { effect_sql_cursor_row_get_i64(cursor, 0, &raw mut cur_id) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(cur_id, 7);

    let close_wake = WakeFlag::new();
    let close_op = unsafe {
        effect_sql_cursor_close_start(
            cursor,
            Arc::as_ptr(&close_wake).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut c_st,
        )
    };
    assert_eq!(c_st, SqlStatus::Ok.as_i32());
    assert_eq!(
        await_async_op(close_op, &close_wake).status,
        SqlStatus::Ok.as_i32()
    );
    unsafe { effect_sql_cursor_destroy(cursor) };

    // Migrator on exact 1-slot `migrator_handle_capacity`.
    let entries = [SqlMigrationEntry {
        version: 1,
        no_tx: 0,
        pad: [0; 7],
        name: MojoSlice::from_bytes(b"min_m"),
        up_sql: MojoSlice::from_bytes(b"CREATE TABLE m1 (id INTEGER PRIMARY KEY)"),
        down_sql: MojoSlice::from_bytes(b"DROP TABLE m1"),
    }];
    let mut m_st = -1;
    let mig = unsafe {
        effect_sql_migrator_create(
            client,
            core::ptr::null(),
            entries.as_ptr(),
            entries.len(),
            &raw mut m_st,
        )
    };
    assert_eq!(m_st, SqlStatus::Ok.as_i32());
    assert!(!mig.is_null());
    let up_wake = WakeFlag::new();
    let up_op = unsafe {
        effect_sql_migrator_up_start(
            mig,
            Arc::as_ptr(&up_wake).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut m_st,
        )
    };
    assert_eq!(m_st, SqlStatus::Ok.as_i32());
    assert_eq!(
        await_async_op(up_op, &up_wake).status,
        SqlStatus::Ok.as_i32()
    );
    unsafe { effect_sql_migrator_destroy(mig) };

    unsafe { effect_sql_client_close(client) };
    unsafe { effect_sql_client_destroy(client) };
    assert_eq!(sql_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(sql_alloc.dropped.load(Ordering::SeqCst), 1);

    // 2. Concurrent 4x 3-param dynamic `query_rows` (2 active connections + 2 queued) on
    //    exact zero-headroom budget verifies tightened `run_work_frame_count`, `run_cleanup_frame_count`,
    //    and `async_op_handle_capacity` under concurrency.
    let conc_cap = SqlCapacities {
        max_connections: 2,
        sessions: 4,
        frames_per_session: 2,
        row_lanes: 4,
        rows_per_lane: 4,
        max_columns_per_row: 2,
        bytes_per_row: 64,
        column_name_bytes: 32,
        column_type_bytes: 32,
        prepared_statements: 4,
        statement_sql_bytes: 128,
        statement_bindings: 4,
        statement_binding_bytes: 64,
        prepared_batches: 1,
        statements_per_batch: 1,
        result_outputs: 4,
        rows_per_output: 4,
        cleanup_buffers: 4,
        cleanup_retained_entries: 2,
        panic_slots: 0,
        panic_bytes_per_message: 0,
        recipe_frames: 8,
    };
    let conc_demand = compute_sql_demand(&conc_cap).map_err(|e| format!("conc demand: {e:?}"))?;
    let conc_budget = SqlSegmentBudget {
        total_segment_bytes: conc_demand.min_total_bytes,
        alignment: conc_demand.required_alignment,
        meta_bytes: conc_demand.min_meta_bytes,
        sessions_bytes: conc_demand.min_sessions_bytes,
        row_lanes_bytes: conc_demand.min_row_lanes_bytes,
        statements_bytes: conc_demand.min_statements_bytes,
        batches_bytes: conc_demand.min_batches_bytes,
        rows_bytes: conc_demand.min_rows_bytes,
        cleanup_bytes: conc_demand.min_cleanup_bytes,
    };
    let conc_alloc = TrackedAllocatorState::new();
    let conc_vt = TrackedAllocatorState::vtable(&conc_alloc);
    let conc_client = unsafe {
        effect_sql_client_open(
            &raw const conc_vt,
            &raw const rt.shared,
            &raw const conc_cap,
            &raw const conc_budget,
            &raw const opts,
            &raw mut status,
        )
    };
    assert_eq!(status, SqlStatus::Ok.as_i32());
    assert!(!conc_client.is_null());

    let create_c = MojoSlice::from_bytes(b"CREATE TABLE ct (id INTEGER PRIMARY KEY, name TEXT)");
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                conc_client,
                core::ptr::null(),
                &raw const create_c,
                core::ptr::null(),
                0,
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    let ins_c = MojoSlice::from_bytes(b"INSERT INTO ct VALUES (1, 'one'), (2, 'two')");
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                conc_client,
                core::ptr::null(),
                &raw const ins_c,
                core::ptr::null(),
                0,
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );

    let dyn_q = MojoSlice::from_bytes(b"SELECT id, name FROM ct WHERE id = ? OR id = ? OR id = ?");
    let dyn_params = [SqlParam::int64(1), SqlParam::int64(2), SqlParam::int64(99)];
    let mut inflight = Vec::new();
    for _ in 0..4 {
        let wake = WakeFlag::new();
        let mut st = -1;
        let op = unsafe {
            effect_sql_query_rows_start(
                conc_client,
                core::ptr::null(),
                &raw const dyn_q,
                dyn_params.as_ptr(),
                dyn_params.len(),
                Arc::as_ptr(&wake).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        };
        assert_eq!(st, SqlStatus::Ok.as_i32());
        assert!(!op.is_null());
        inflight.push((op, wake));
    }
    for (op, wake) in inflight {
        let outcome = await_async_op(op, &wake);
        assert_eq!(outcome.status, SqlStatus::Ok.as_i32());
        assert_eq!(outcome.u64_val, 2);
        let rows_ptr = outcome.handle.cast::<effect_sql_bridge::ops::SqlRowSet>();
        assert!(!rows_ptr.is_null());
        unsafe { effect_sql_rows_destroy(rows_ptr) };
    }

    unsafe { effect_sql_client_close(conc_client) };
    unsafe { effect_sql_client_destroy(conc_client) };
    assert_eq!(conc_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(conc_alloc.dropped.load(Ordering::SeqCst), 1);

    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
fn dirty_migration_name_overflow_returns_memory_too_large_without_truncation() -> Result<(), String>
{
    use effect_sql_bridge::abi::{DIRTY_MIGRATION_CHECKSUM_BUF_LEN, DIRTY_MIGRATION_NAME_BUF_LEN};

    let cap = test_capacities();
    let mut demand = SqlDemand::default();
    assert_eq!(
        unsafe { effect_sql_query_demand(&raw const cap, &raw mut demand) },
        SqlStatus::Ok.as_i32()
    );
    let budget = SqlSegmentBudget {
        total_segment_bytes: demand.min_total_bytes,
        alignment: demand.required_alignment,
        meta_bytes: demand.min_meta_bytes,
        sessions_bytes: demand.min_sessions_bytes,
        row_lanes_bytes: demand.min_row_lanes_bytes,
        statements_bytes: demand.min_statements_bytes,
        batches_bytes: demand.min_batches_bytes,
        rows_bytes: demand.min_rows_bytes,
        cleanup_bytes: demand.min_cleanup_bytes,
    };
    let (rt_alloc, rt) = make_standalone_tokio()?;
    let opts = in_memory_options(true, false);

    // 1. Oversized (129-byte) dirty migration name MUST fail with `MemoryTooLarge` (no truncation).
    let sql_alloc_over = TrackedAllocatorState::new();
    let vt_over = TrackedAllocatorState::vtable(&sql_alloc_over);
    let mut status = -1;
    let client_over = unsafe {
        effect_sql_client_open(
            &raw const vt_over,
            &raw const rt.shared,
            &raw const cap,
            &raw const budget,
            &raw const opts,
            &raw mut status,
        )
    };
    assert_eq!(status, SqlStatus::Ok.as_i32());

    let long_name = "m".repeat(DIRTY_MIGRATION_NAME_BUF_LEN + 1);
    let over_entries = [SqlMigrationEntry {
        version: 1,
        no_tx: 0,
        pad: [0; 7],
        name: MojoSlice::from_bytes(long_name.as_bytes()),
        up_sql: MojoSlice::from_bytes(b"CREATE TABLE m_over (id INTEGER PRIMARY KEY)"),
        down_sql: MojoSlice::from_bytes(b"DROP TABLE m_over"),
    }];
    let mut m_st = -1;
    let mig_over = unsafe {
        effect_sql_migrator_create(
            client_over,
            core::ptr::null(),
            over_entries.as_ptr(),
            over_entries.len(),
            &raw mut m_st,
        )
    };
    assert_eq!(m_st, SqlStatus::Ok.as_i32());
    let up_wake = WakeFlag::new();
    let up_op = unsafe {
        effect_sql_migrator_up_start(
            mig_over,
            Arc::as_ptr(&up_wake).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut m_st,
        )
    };
    assert_eq!(m_st, SqlStatus::Ok.as_i32());
    assert_eq!(
        await_async_op(up_op, &up_wake).status,
        SqlStatus::Ok.as_i32()
    );

    // Flip the recorded migration to dirty (`success = 0`) keeping its authentic SHA-384 checksum.
    let mark_dirty_sql =
        MojoSlice::from_bytes(b"UPDATE _sqlx_migrations SET success = 0 WHERE version = 1");
    let mut affected = 0u64;
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client_over,
                core::ptr::null(),
                &raw const mark_dirty_sql,
                core::ptr::null(),
                0,
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(affected, 1);

    let mut dirty_over = SqlDirtyMigrationInfo::default();
    assert_eq!(
        unsafe { effect_sql_migrator_inspect_dirty_blocking(mig_over, &raw mut dirty_over) },
        SqlStatus::MemoryTooLarge.as_i32()
    );
    assert_eq!(dirty_over.present, 0);

    unsafe { effect_sql_migrator_destroy(mig_over) };
    unsafe { effect_sql_client_close(client_over) };
    unsafe { effect_sql_client_destroy(client_over) };
    assert_eq!(sql_alloc_over.active_bytes.load(Ordering::SeqCst), 0);

    // 2. Exact boundary (128-byte) dirty migration name + 48-byte SHA-384 checksum MUST succeed intact.
    let sql_alloc_exact = TrackedAllocatorState::new();
    let vt_exact = TrackedAllocatorState::vtable(&sql_alloc_exact);
    let client_exact = unsafe {
        effect_sql_client_open(
            &raw const vt_exact,
            &raw const rt.shared,
            &raw const cap,
            &raw const budget,
            &raw const opts,
            &raw mut status,
        )
    };
    assert_eq!(status, SqlStatus::Ok.as_i32());

    let exact_name = "e".repeat(DIRTY_MIGRATION_NAME_BUF_LEN);
    let exact_entries = [SqlMigrationEntry {
        version: 1,
        no_tx: 0,
        pad: [0; 7],
        name: MojoSlice::from_bytes(exact_name.as_bytes()),
        up_sql: MojoSlice::from_bytes(b"CREATE TABLE m_exact (id INTEGER PRIMARY KEY)"),
        down_sql: MojoSlice::from_bytes(b"DROP TABLE m_exact"),
    }];
    let mig_exact = unsafe {
        effect_sql_migrator_create(
            client_exact,
            core::ptr::null(),
            exact_entries.as_ptr(),
            exact_entries.len(),
            &raw mut m_st,
        )
    };
    assert_eq!(m_st, SqlStatus::Ok.as_i32());
    let up_wake2 = WakeFlag::new();
    let up_op2 = unsafe {
        effect_sql_migrator_up_start(
            mig_exact,
            Arc::as_ptr(&up_wake2).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut m_st,
        )
    };
    assert_eq!(m_st, SqlStatus::Ok.as_i32());
    assert_eq!(
        await_async_op(up_op2, &up_wake2).status,
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client_exact,
                core::ptr::null(),
                &raw const mark_dirty_sql,
                core::ptr::null(),
                0,
                &raw mut affected,
            )
        },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(affected, 1);

    let mut exact_dirty = SqlDirtyMigrationInfo::default();
    assert_eq!(
        unsafe { effect_sql_migrator_inspect_dirty_blocking(mig_exact, &raw mut exact_dirty) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(exact_dirty.present, 1);
    assert_eq!(exact_dirty.version, 1);
    assert_eq!(exact_dirty.name_len, DIRTY_MIGRATION_NAME_BUF_LEN);
    assert_eq!(exact_dirty.name_buf.as_slice(), exact_name.as_bytes());
    assert_eq!(exact_dirty.checksum_len, DIRTY_MIGRATION_CHECKSUM_BUF_LEN);

    unsafe { effect_sql_migrator_destroy(mig_exact) };
    unsafe { effect_sql_client_close(client_exact) };
    unsafe { effect_sql_client_destroy(client_exact) };
    assert_eq!(sql_alloc_exact.active_bytes.load(Ordering::SeqCst), 0);

    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
fn runner_precancelled_skips_wait_and_exhausted_listeners_refuse_without_heap_fallback()
-> Result<(), String> {
    struct MockDriver {
        cancelled: Arc<AtomicBool>,
        destroyed: Arc<AtomicBool>,
    }

    unsafe extern "C" fn mock_poll(ctx: *mut c_void) -> i32 {
        let drv = unsafe { &*ctx.cast::<MockDriver>() };
        if drv.cancelled.load(Ordering::SeqCst) {
            return SqlStatus::Cancelled.as_i32();
        }
        SqlStatus::Pending.as_i32()
    }

    unsafe extern "C" fn mock_cancel(ctx: *mut c_void) {
        let drv = unsafe { &*ctx.cast::<MockDriver>() };
        drv.cancelled.store(true, Ordering::SeqCst);
    }

    unsafe extern "C" fn mock_destroy(ctx: *mut c_void) {
        let drv = unsafe { Box::from_raw(ctx.cast::<MockDriver>()) };
        drv.destroyed.store(true, Ordering::SeqCst);
    }

    unsafe extern "C" fn mock_install_waker(
        _ctx: *mut c_void,
        _wake_ctx: *mut c_void,
        _wake_fn: mojo_effect_bridge::abi::MojoWakeFn,
    ) {
    }

    // Create a StandaloneTokioRuntime with exactly 1 prepared host-cancellation listener
    // (`prepared_timers = 0, task_admission_limit = 1`).
    let rt_alloc = TrackedAllocatorState::new();
    let vt = TrackedAllocatorState::vtable(&rt_alloc);
    let cfg = MojoTokioConfig {
        worker_threads: 2,
        max_blocking_threads: 1,
        task_admission_limit: 1,
        blocking_admission_limit: 1,
        prepared_timers: 0,
        install_os_signal_cancel: 0,
        pad: [0; 3],
        diag_entries: 16,
        diag_messages: 16,
        diag_bytes_per_message: 256,
        diag_snapshots: 2,
    };
    let rt = StandaloneTokioRuntime::create(vt, 512 * 1024, 64, cfg)
        .map_err(|e| format!("failed to create standalone tokio: {e:?}"))?;

    // Exhaust the sole prepared cancellation listener.
    let held_wait = rt
        .shared
        .cancellation
        .reserve_prepared_wait_owned()
        .map_err(|e| format!("failed to reserve sole cancellation listener: {e:?}"))?;

    // 1. With listeners exhausted and cancellation NOT requested, runner MUST refuse with
    //    `MemoryNoSlot` (zero heap fallback!) and tear down the driver cleanly.
    let c1 = Arc::new(AtomicBool::new(false));
    let d1 = Arc::new(AtomicBool::new(false));
    let drv1 = Box::into_raw(Box::new(MockDriver {
        cancelled: Arc::clone(&c1),
        destroyed: Arc::clone(&d1),
    }))
    .cast::<c_void>();
    let rc1 = unsafe {
        effect_sql_bridge::effect_sql_run_mojo_effect_blocking(
            &raw const rt.shared,
            drv1,
            mock_poll,
            mock_cancel,
            mock_destroy,
            mock_install_waker,
        )
    };
    assert_eq!(rc1, SqlStatus::MemoryNoSlot.as_i32());
    assert!(c1.load(Ordering::SeqCst));
    assert!(d1.load(Ordering::SeqCst));

    // 2. Once host cancellation IS already requested, runner skips listener reservation
    //    even while 0 listeners remain free, forwards cancellation, and settles cleanly.
    assert!(rt.shared.cancellation.request());
    let c2 = Arc::new(AtomicBool::new(false));
    let d2 = Arc::new(AtomicBool::new(false));
    let drv2 = Box::into_raw(Box::new(MockDriver {
        cancelled: Arc::clone(&c2),
        destroyed: Arc::clone(&d2),
    }))
    .cast::<c_void>();
    let rc2 = unsafe {
        effect_sql_bridge::effect_sql_run_mojo_effect_blocking(
            &raw const rt.shared,
            drv2,
            mock_poll,
            mock_cancel,
            mock_destroy,
            mock_install_waker,
        )
    };
    assert_eq!(rc2, SqlStatus::Cancelled.as_i32());
    assert!(c2.load(Ordering::SeqCst));
    assert!(d2.load(Ordering::SeqCst));

    drop(held_wait);
    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
fn mvcc_concurrent_tx_first_row_scalar_f64_batch_results_and_observer() -> Result<(), String> {
    let mut cap = test_capacities();
    cap.max_connections = 4;
    cap.sessions = 6;
    cap.prepared_statements = 16;
    cap.statement_bindings = 16;
    cap.statements_per_batch = 12;
    cap.rows_per_output = 16;
    let mut demand = SqlDemand::default();
    let rc = unsafe { effect_sql_query_demand(&raw const cap, &raw mut demand) };
    assert_eq!(rc, SqlStatus::Ok.as_i32());
    let budget = budget_from_demand(&demand);

    let (rt_alloc, rt) = make_standalone_tokio()?;
    let sql_alloc = TrackedAllocatorState::new();
    let vt = TrackedAllocatorState::vtable(&sql_alloc);

    let tmp_path = std::env::temp_dir().join(format!(
        "effect-sql-mvcc-bridge-{}-{}.db",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    let _ = std::fs::remove_file(&tmp_path);
    let path_str = tmp_path.to_string_lossy().into_owned();
    let mut opts = in_memory_options(true, false);
    opts.url_or_path = MojoSlice::from_bytes(path_str.as_bytes());
    opts.in_memory = 0;
    opts.mvcc = 1;

    let mut st = -1;
    let client = unsafe {
        effect_sql_client_open(
            &raw const vt,
            &raw const rt.shared,
            &raw const cap,
            &raw const budget,
            &raw const opts,
            &raw mut st,
        )
    };
    assert_eq!(st, SqlStatus::Ok.as_i32());
    assert!(!client.is_null());

    // Register redacted SQL observer and verify completion counts/ops arrive cleanly.
    struct ObsCounters {
        executes: AtomicUsize,
        queries: AtomicUsize,
        firsts: AtomicUsize,
        dropped: AtomicUsize,
    }
    unsafe extern "C" fn on_obs_completed(ctx: *mut c_void, rec: *const SqlCompletionRecord) {
        // SAFETY: test passes live `Box<ObsCounters>`.
        let c = unsafe { &*ctx.cast::<ObsCounters>() };
        let r = unsafe { &*rec };
        if r.succeeded == 1 {
            match r.operation {
                SQL_OBS_OP_EXECUTE => {
                    c.executes.fetch_add(1, Ordering::SeqCst);
                }
                SQL_OBS_OP_QUERY => {
                    c.queries.fetch_add(1, Ordering::SeqCst);
                }
                SQL_OBS_OP_FIRST => {
                    c.firsts.fetch_add(1, Ordering::SeqCst);
                }
                _ => {}
            }
        }
    }
    unsafe extern "C" fn on_obs_drop(ctx: *mut c_void) {
        // SAFETY: test passes `&ObsCounters` owned on stack until client destroy.
        let c = unsafe { &*ctx.cast::<ObsCounters>() };
        c.dropped.fetch_add(1, Ordering::SeqCst);
    }
    let obs_state = Box::new(ObsCounters {
        executes: AtomicUsize::new(0),
        queries: AtomicUsize::new(0),
        firsts: AtomicUsize::new(0),
        dropped: AtomicUsize::new(0),
    });
    let obs_cb = SqlObserverCallbacks {
        ctx: core::ptr::from_ref(&*obs_state).cast_mut().cast::<c_void>(),
        on_completed: Some(on_obs_completed),
        drop_ctx: Some(on_obs_drop),
    };
    assert_eq!(
        unsafe { effect_sql_set_observer(client, &raw const obs_cb) },
        SqlStatus::Ok.as_i32()
    );
    // Duplicate registration rejected deterministically.
    assert_eq!(
        unsafe { effect_sql_set_observer(client, &raw const obs_cb) },
        SqlStatus::Consumed.as_i32()
    );

    // 1. Create table and insert with 6 parameters (> old 2-param direct ceiling, zero heap fallback).
    let ddl = MojoSlice::from_bytes(
        b"CREATE TABLE items (id INTEGER PRIMARY KEY, a TEXT, b TEXT, c TEXT, d TEXT, score REAL)",
    );
    let flag = WakeFlag::new();
    let op = unsafe {
        effect_sql_execute_start(
            client,
            core::ptr::null(),
            &raw const ddl,
            core::ptr::null(),
            0,
            Arc::as_ptr(&flag).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    assert_eq!(st, SqlStatus::Ok.as_i32());
    assert_eq!(await_async_op(op, &flag).status, SqlStatus::Ok.as_i32());

    let ins = MojoSlice::from_bytes(
        b"INSERT INTO items (id, a, b, c, d, score) VALUES (?, ?, ?, ?, ?, ?)",
    );
    let ins_params = [
        SqlParam::int64(1),
        SqlParam::text(b"alpha"),
        SqlParam::text(b"beta"),
        SqlParam::text(b"gamma"),
        SqlParam::text(b"delta"),
        SqlParam::float64(98.5),
    ];
    let flag2 = WakeFlag::new();
    let op2 = unsafe {
        effect_sql_execute_start(
            client,
            core::ptr::null(),
            &raw const ins,
            ins_params.as_ptr(),
            ins_params.len(),
            Arc::as_ptr(&flag2).cast_mut().cast::<c_void>(),
            wake_flag_cb,
            &raw mut st,
        )
    };
    assert_eq!(st, SqlStatus::Ok.as_i32());
    let out2 = await_async_op(op2, &flag2);
    assert_eq!(out2.status, SqlStatus::Ok.as_i32());
    assert_eq!(out2.u64_val, 1);

    // 2. Native Turso MVCC `BEGIN CONCURRENT` on two disjoint sessions simultaneously!
    let f_s1 = WakeFlag::new();
    let s1_out = await_async_op(
        unsafe {
            effect_sql_session_open_start(
                client,
                Arc::as_ptr(&f_s1).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_s1,
    );
    assert_eq!(s1_out.status, SqlStatus::Ok.as_i32());
    let s1 = s1_out.handle.cast::<effect_sql_bridge::ops::SqlSessionHandle>();

    let f_s2 = WakeFlag::new();
    let s2_out = await_async_op(
        unsafe {
            effect_sql_session_open_start(
                client,
                Arc::as_ptr(&f_s2).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_s2,
    );
    assert_eq!(s2_out.status, SqlStatus::Ok.as_i32());
    let s2 = s2_out.handle.cast::<effect_sql_bridge::ops::SqlSessionHandle>();

    let f_tx1 = WakeFlag::new();
    let tx1_out = await_async_op(
        unsafe {
            effect_sql_tx_begin_with_mode_start(
                s1,
                SQL_TX_CONCURRENT,
                Arc::as_ptr(&f_tx1).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_tx1,
    );
    assert_eq!(tx1_out.status, SqlStatus::Ok.as_i32());
    let tx1 = tx1_out.handle.cast::<effect_sql_bridge::ops::SqlSessionHandle>();

    let f_tx2 = WakeFlag::new();
    let tx2_out = await_async_op(
        unsafe {
            effect_sql_tx_begin_with_mode_start(
                s2,
                SQL_TX_CONCURRENT,
                Arc::as_ptr(&f_tx2).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_tx2,
    );
    assert_eq!(tx2_out.status, SqlStatus::Ok.as_i32());
    let tx2 = tx2_out.handle.cast::<effect_sql_bridge::ops::SqlSessionHandle>();

    let ins_row = MojoSlice::from_bytes(
        b"INSERT INTO items (id, a, b, c, d, score) VALUES (?, 'x', 'y', 'z', 'w', ?)",
    );
    let p_t1 = [SqlParam::int64(2), SqlParam::float64(42.25)];
    let p_t2 = [SqlParam::int64(3), SqlParam::float64(77.75)];
    let f_w1 = WakeFlag::new();
    assert_eq!(
        await_async_op(
            unsafe {
                effect_sql_execute_start(
                    client,
                    tx1,
                    &raw const ins_row,
                    p_t1.as_ptr(),
                    p_t1.len(),
                    Arc::as_ptr(&f_w1).cast_mut().cast::<c_void>(),
                    wake_flag_cb,
                    &raw mut st,
                )
            },
            &f_w1
        )
        .status,
        SqlStatus::Ok.as_i32()
    );
    let f_w2 = WakeFlag::new();
    assert_eq!(
        await_async_op(
            unsafe {
                effect_sql_execute_start(
                    client,
                    tx2,
                    &raw const ins_row,
                    p_t2.as_ptr(),
                    p_t2.len(),
                    Arc::as_ptr(&f_w2).cast_mut().cast::<c_void>(),
                    wake_flag_cb,
                    &raw mut st,
                )
            },
            &f_w2
        )
        .status,
        SqlStatus::Ok.as_i32()
    );

    let f_c1 = WakeFlag::new();
    assert_eq!(
        await_async_op(
            unsafe {
                effect_sql_tx_commit_start(
                    tx1,
                    Arc::as_ptr(&f_c1).cast_mut().cast::<c_void>(),
                    wake_flag_cb,
                    &raw mut st,
                )
            },
            &f_c1
        )
        .status,
        SqlStatus::Ok.as_i32()
    );
    let f_c2 = WakeFlag::new();
    assert_eq!(
        await_async_op(
            unsafe {
                effect_sql_tx_commit_start(
                    tx2,
                    Arc::as_ptr(&f_c2).cast_mut().cast::<c_void>(),
                    wake_flag_cb,
                    &raw mut st,
                )
            },
            &f_c2
        )
        .status,
        SqlStatus::Ok.as_i32()
    );
    unsafe {
        effect_sql_session_destroy(tx1);
        effect_sql_session_destroy(tx2);
    }
    for sess in [s1, s2] {
        let fc = WakeFlag::new();
        assert_eq!(
            await_async_op(
                unsafe {
                    effect_sql_session_close_start(
                        sess,
                        Arc::as_ptr(&fc).cast_mut().cast::<c_void>(),
                        wake_flag_cb,
                        &raw mut st,
                    )
                },
                &fc
            )
            .status,
            SqlStatus::Ok.as_i32()
        );
        unsafe { effect_sql_session_destroy(sess) };
    }

    // 3. `scalar_f64_start` + `first_row_start` (present & absent) + `cursor_row_column_index`.
    let q_score = MojoSlice::from_bytes(b"SELECT score FROM items WHERE id = ?");
    let p_id1 = [SqlParam::int64(1)];
    let f_sf = WakeFlag::new();
    let sf_out = await_async_op(
        unsafe {
            effect_sql_scalar_f64_start(
                client,
                core::ptr::null(),
                &raw const q_score,
                p_id1.as_ptr(),
                p_id1.len(),
                Arc::as_ptr(&f_sf).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_sf,
    );
    assert_eq!(sf_out.status, SqlStatus::Ok.as_i32());
    assert_eq!(sf_out.f64_val, 98.5);

    let f_first = WakeFlag::new();
    let first_out = await_async_op(
        unsafe {
            effect_sql_first_row_start(
                client,
                core::ptr::null(),
                &raw const q_score,
                p_id1.as_ptr(),
                p_id1.len(),
                Arc::as_ptr(&f_first).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_first,
    );
    assert_eq!(first_out.status, SqlStatus::Ok.as_i32());
    assert_eq!(first_out.bool_val, 1);
    assert!(!first_out.handle.is_null());
    unsafe { effect_sql_rows_destroy(first_out.handle.cast()) };

    let p_missing = [SqlParam::int64(999)];
    let f_miss = WakeFlag::new();
    let miss_out = await_async_op(
        unsafe {
            effect_sql_first_row_start(
                client,
                core::ptr::null(),
                &raw const q_score,
                p_missing.as_ptr(),
                p_missing.len(),
                Arc::as_ptr(&f_miss).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_miss,
    );
    assert_eq!(miss_out.status, SqlStatus::Ok.as_i32());
    assert_eq!(miss_out.bool_val, 0);
    assert!(miss_out.handle.is_null());

    // Cursor column_index lookup.
    let q_cur = MojoSlice::from_bytes(b"SELECT id, a FROM items ORDER BY id");
    let f_co = WakeFlag::new();
    let co_out = await_async_op(
        unsafe {
            effect_sql_cursor_open_start(
                client,
                core::ptr::null(),
                &raw const q_cur,
                core::ptr::null(),
                0,
                Arc::as_ptr(&f_co).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_co,
    );
    assert_eq!(co_out.status, SqlStatus::Ok.as_i32());
    let cur = co_out.handle.cast::<effect_sql_bridge::ops::SqlCursorHandle>();
    let f_cn = WakeFlag::new();
    assert_eq!(
        await_async_op(
            unsafe {
                effect_sql_cursor_next_start(
                    cur,
                    Arc::as_ptr(&f_cn).cast_mut().cast::<c_void>(),
                    wake_flag_cb,
                    &raw mut st,
                )
            },
            &f_cn
        )
        .bool_val,
        1
    );
    let col_a = MojoSlice::from_bytes(b"a");
    let mut col_idx: usize = 99;
    assert_eq!(
        unsafe { effect_sql_cursor_row_column_index(cur, &raw const col_a, &raw mut col_idx) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(col_idx, 1);
    let f_cc = WakeFlag::new();
    assert_eq!(
        await_async_op(
            unsafe {
                effect_sql_cursor_close_start(
                    cur,
                    Arc::as_ptr(&f_cc).cast_mut().cast::<c_void>(),
                    wake_flag_cb,
                    &raw mut st,
                )
            },
            &f_cc
        )
        .status,
        SqlStatus::Ok.as_i32()
    );
    unsafe { effect_sql_cursor_destroy(cur) };

    // 4. Row-returning `batch_results_start` with 10 statements (> old 8-stmt ceiling!).
    let b_ins = MojoSlice::from_bytes(
        b"INSERT INTO items (id, a, b, c, d, score) VALUES (?, 'm', 'n', 'o', 'p', 1.0)",
    );
    let b_sel = MojoSlice::from_bytes(b"SELECT id, a FROM items WHERE id = ? ORDER BY id");
    let p_b: [SqlParam; 9] = [
        SqlParam::int64(10),
        SqlParam::int64(11),
        SqlParam::int64(12),
        SqlParam::int64(13),
        SqlParam::int64(14),
        SqlParam::int64(15),
        SqlParam::int64(16),
        SqlParam::int64(17),
        SqlParam::int64(18),
    ];
    let p_sel = [SqlParam::int64(18)];
    let batch_stmts: [SqlBatchStatement; 10] = [
        SqlBatchStatement { sql: b_ins, params: &raw const p_b[0], param_count: 1 },
        SqlBatchStatement { sql: b_ins, params: &raw const p_b[1], param_count: 1 },
        SqlBatchStatement { sql: b_ins, params: &raw const p_b[2], param_count: 1 },
        SqlBatchStatement { sql: b_ins, params: &raw const p_b[3], param_count: 1 },
        SqlBatchStatement { sql: b_ins, params: &raw const p_b[4], param_count: 1 },
        SqlBatchStatement { sql: b_ins, params: &raw const p_b[5], param_count: 1 },
        SqlBatchStatement { sql: b_ins, params: &raw const p_b[6], param_count: 1 },
        SqlBatchStatement { sql: b_ins, params: &raw const p_b[7], param_count: 1 },
        SqlBatchStatement { sql: b_ins, params: &raw const p_b[8], param_count: 1 },
        SqlBatchStatement { sql: b_sel, params: p_sel.as_ptr(), param_count: 1 },
    ];
    let f_br = WakeFlag::new();
    let br_out = await_async_op(
        unsafe {
            effect_sql_batch_results_start(
                client,
                core::ptr::null(),
                batch_stmts.as_ptr(),
                batch_stmts.len(),
                Arc::as_ptr(&f_br).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_br,
    );
    assert_eq!(br_out.status, SqlStatus::Ok.as_i32());
    let br_handle = br_out.handle.cast::<effect_sql_bridge::ops::SqlBatchResultSet>();
    let br_len = unsafe { effect_sql_batch_results_len(br_handle) };
    assert!(br_len >= 10);
    let mut found_row_18 = false;
    for idx in 0..br_len {
        let (mut s_idx, mut is_row, mut aff, mut lid) = (0usize, 0u8, 0u64, 0i64);
        assert_eq!(
            unsafe {
                effect_sql_batch_results_item_info(
                    br_handle,
                    idx,
                    &raw mut s_idx,
                    &raw mut is_row,
                    &raw mut aff,
                    &raw mut lid,
                )
            },
            SqlStatus::Ok.as_i32()
        );
        if is_row == 1 {
            let mut id_val = 0i64;
            let mut a_slice = MojoSlice::empty();
            assert_eq!(
                unsafe { effect_sql_batch_results_row_get_i64(br_handle, idx, 0, &raw mut id_val) },
                SqlStatus::Ok.as_i32()
            );
            assert_eq!(
                unsafe { effect_sql_batch_results_row_get_text(br_handle, idx, 1, &raw mut a_slice) },
                SqlStatus::Ok.as_i32()
            );
            assert_eq!(id_val, 18);
            assert_eq!(unsafe { a_slice.as_bytes() }, Some(b"m".as_slice()));
            found_row_18 = true;
        }
    }
    assert!(found_row_18);
    unsafe { effect_sql_batch_results_destroy(br_handle) };

    assert!(obs_state.executes.load(Ordering::SeqCst) >= 2);
    assert_eq!(obs_state.queries.load(Ordering::SeqCst), 0);
    assert!(obs_state.firsts.load(Ordering::SeqCst) >= 2);

    unsafe {
        effect_sql_client_close(client);
        effect_sql_client_destroy(client);
    }
    assert_eq!(obs_state.dropped.load(Ordering::SeqCst), 1);
    assert_eq!(sql_alloc.active_bytes.load(Ordering::SeqCst), 0);
    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    let _ = std::fs::remove_file(&tmp_path);
    let _ = std::fs::remove_file(tmp_path.with_extension("db-wal"));
    let _ = std::fs::remove_file(tmp_path.with_extension("db-shm"));
    Ok(())
}

#[test]
fn migrator_plan_up_down_plan_interactive_recovery_no_tx_and_verifier() -> Result<(), String> {
    let mut cap = test_capacities();
    cap.max_connections = 4;
    cap.sessions = 6;
    cap.prepared_statements = 16;
    let mut demand = SqlDemand::default();
    assert_eq!(
        unsafe { effect_sql_query_demand(&raw const cap, &raw mut demand) },
        SqlStatus::Ok.as_i32()
    );
    let budget = budget_from_demand(&demand);
    let (rt_alloc, rt) = make_standalone_tokio()?;
    let sql_alloc = TrackedAllocatorState::new();
    let vt = TrackedAllocatorState::vtable(&sql_alloc);
    let opts = in_memory_options(true, false);

    let mut st = -1;
    let client = unsafe {
        effect_sql_client_open(
            &raw const vt,
            &raw const rt.shared,
            &raw const cap,
            &raw const budget,
            &raw const opts,
            &raw mut st,
        )
    };
    assert_eq!(st, SqlStatus::Ok.as_i32());

    let entries = [
        SqlMigrationEntry {
            version: 1,
            no_tx: 0,
            pad: [0; 7],
            name: MojoSlice::from_bytes(b"create_notes"),
            up_sql: MojoSlice::from_bytes(
                b"CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)",
            ),
            down_sql: MojoSlice::from_bytes(b"DROP TABLE notes"),
        },
        SqlMigrationEntry {
            version: 2,
            no_tx: 0,
            pad: [0; 7],
            name: MojoSlice::from_bytes(b"add_tag"),
            up_sql: MojoSlice::from_bytes(b"ALTER TABLE notes ADD COLUMN tag TEXT"),
            down_sql: MojoSlice::from_bytes(b"ALTER TABLE notes DROP COLUMN tag"),
        },
    ];
    let journal = MojoSlice::empty();
    let mig = unsafe {
        effect_sql_migrator_create_with_options(
            client,
            &raw const journal,
            entries.as_ptr(),
            entries.len(),
            1,
            &raw mut st,
        )
    };
    assert_eq!(st, SqlStatus::Ok.as_i32());

    // 1. `initialize` + `plan_up` -> [1, 2] -> `up` -> 2.
    let f_init = WakeFlag::new();
    assert_eq!(
        await_async_op(
            unsafe {
                effect_sql_migrator_initialize_start(
                    mig,
                    Arc::as_ptr(&f_init).cast_mut().cast::<c_void>(),
                    wake_flag_cb,
                    &raw mut st,
                )
            },
            &f_init
        )
        .status,
        SqlStatus::Ok.as_i32()
    );

    let f_pu = WakeFlag::new();
    let pu_out = await_async_op(
        unsafe {
            effect_sql_migrator_plan_up_start(
                mig,
                Arc::as_ptr(&f_pu).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_pu,
    );
    assert_eq!(pu_out.status, SqlStatus::Ok.as_i32());
    let vlist = pu_out.handle.cast::<effect_sql_bridge::migrator::SqlVersionList>();
    assert_eq!(unsafe { effect_sql_version_list_len(vlist) }, 2);
    let mut v0 = 0i64;
    let mut v1 = 0i64;
    assert_eq!(
        unsafe { effect_sql_version_list_get(vlist, 0, &raw mut v0) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe { effect_sql_version_list_get(vlist, 1, &raw mut v1) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!((v0, v1), (1, 2));
    unsafe { effect_sql_version_list_destroy(vlist) };

    let f_up = WakeFlag::new();
    let up_out = await_async_op(
        unsafe {
            effect_sql_migrator_up_start(
                mig,
                Arc::as_ptr(&f_up).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_up,
    );
    assert_eq!(up_out.status, SqlStatus::Ok.as_i32());
    assert_eq!(up_out.u64_val, 2);

    // 2. Two-phase `plan_down` -> inspect version 2 -> consume linearly in `down_plan_start`
    //    (verifies native Turso `ALTER TABLE ... DROP COLUMN` works without table rebuilds!).
    let f_pd = WakeFlag::new();
    let pd_out = await_async_op(
        unsafe {
            effect_sql_migrator_plan_down_start(
                mig,
                1,
                Arc::as_ptr(&f_pd).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_pd,
    );
    assert_eq!(pd_out.status, SqlStatus::Ok.as_i32());
    let plan = pd_out.handle.cast::<effect_sql_bridge::migrator::SqlDownPlanHandle>();
    assert_eq!(unsafe { effect_sql_down_plan_len(plan) }, 1);
    let mut dv = 0i64;
    assert_eq!(
        unsafe { effect_sql_down_plan_version_at(plan, 0, &raw mut dv) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(dv, 2);

    let f_dp = WakeFlag::new();
    let dp_out = await_async_op(
        unsafe {
            effect_sql_migrator_down_plan_start(
                mig,
                plan,
                Arc::as_ptr(&f_dp).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_dp,
    );
    assert_eq!(dp_out.status, SqlStatus::Ok.as_i32());
    assert_eq!(dp_out.u64_val, 1);

    // Also verify discarding an unexecuted down plan reclaims its regional slot cleanly.
    let f_pd2 = WakeFlag::new();
    let pd2_out = await_async_op(
        unsafe {
            effect_sql_migrator_plan_down_start(
                mig,
                1,
                Arc::as_ptr(&f_pd2).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_pd2,
    );
    assert_eq!(pd2_out.status, SqlStatus::Ok.as_i32());
    let plan2 = pd2_out.handle.cast::<effect_sql_bridge::migrator::SqlDownPlanHandle>();
    assert_eq!(unsafe { effect_sql_down_plan_len(plan2) }, 1);
    unsafe { effect_sql_down_plan_destroy(plan2) };

    // 3. Async `inspect_dirty_start` cleanly reports clean state (`present == 0`).
    let f_id = WakeFlag::new();
    let id_out = await_async_op(
        unsafe {
            effect_sql_migrator_inspect_dirty_start(
                mig,
                Arc::as_ptr(&f_id).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_id,
    );
    assert_eq!(id_out.status, SqlStatus::Ok.as_i32());
    assert_eq!(id_out.bool_val, 0);
    let dh = id_out.handle.cast::<effect_sql_bridge::migrator::SqlDirtyMigrationHandle>();
    let mut dirty_info = SqlDirtyMigrationInfo::default();
    assert_eq!(
        unsafe { effect_sql_dirty_handle_read(dh, &raw mut dirty_info) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(dirty_info.present, 0);
    unsafe { effect_sql_dirty_handle_destroy(dh) };

    // 4. Mark migration 2 dirty (success = 0) using its exact SHA-384 checksum and resolve via
    //    interactive locked-tx recovery!
    use effect_sql::sqlx::SqlSafeStr;
    let mig2_checksum = effect_sql::sqlx::migrate::Migration::new(
        2,
        std::borrow::Cow::Borrowed("add_tag"),
        effect_sql::sqlx::migrate::MigrationType::ReversibleUp,
        effect_sql::sqlx::AssertSqlSafe("ALTER TABLE notes ADD COLUMN tag TEXT").into_sql_str(),
        false,
    )
    .checksum;
    let mark_dirty = MojoSlice::from_bytes(
        b"INSERT INTO _sqlx_migrations (version, description, installed_on, success, checksum, execution_time) VALUES (2, 'add_tag', CURRENT_TIMESTAMP, 0, ?, 0)",
    );
    let mark_dirty_params = [SqlParam {
        kind: effect_sql_bridge::abi::SQL_PARAM_BLOB,
        pad: [0; 7],
        i64_val: 0,
        f64_val: 0.0,
        bytes: MojoSlice::from_bytes(mig2_checksum.as_ref()),
    }];
    assert_eq!(
        unsafe {
            effect_sql_execute_blocking(
                client,
                core::ptr::null(),
                &raw const mark_dirty,
                mark_dirty_params.as_ptr(),
                mark_dirty_params.len(),
                core::ptr::null_mut(),
            )
        },
        SqlStatus::Ok.as_i32()
    );
    let f_rb = WakeFlag::new();
    let rb_out = await_async_op(
        unsafe {
            effect_sql_migrator_recover_begin_start(
                mig,
                Arc::as_ptr(&f_rb).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_rb,
    );
    assert_eq!(rb_out.status, SqlStatus::Ok.as_i32());
    let rec = rb_out.handle.cast::<effect_sql_bridge::migrator::SqlRecoverySessionHandle>();
    let mut rec_dirty = SqlDirtyMigrationInfo::default();
    assert_eq!(
        unsafe { effect_sql_recovery_dirty_info(rec, &raw mut rec_dirty) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(rec_dirty.present, 1);
    assert_eq!(rec_dirty.version, 2);
    // Run async SQL query on the locked recovery transaction!
    let q_cnt = MojoSlice::from_bytes(b"SELECT COUNT(*) FROM notes");
    let f_rq = WakeFlag::new();
    let rq_out = await_async_op(
        unsafe {
            effect_sql_recovery_scalar_i64_start(
                rec,
                &raw const q_cnt,
                core::ptr::null(),
                0,
                Arc::as_ptr(&f_rq).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_rq,
    );
    assert_eq!(rq_out.status, SqlStatus::Ok.as_i32());
    assert_eq!(rq_out.i64_val, 0);
    // Settle recovery session linearly (consumes `rec`).
    let f_rs = WakeFlag::new();
    let rs_out = await_async_op(
        unsafe {
            effect_sql_recovery_settle_start(
                rec,
                SQL_RECOVERY_STEP_APPLIED,
                Arc::as_ptr(&f_rs).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_rs,
    );
    assert_eq!(rs_out.status, SqlStatus::Ok.as_i32());

    // 5. Runtime `effect_sql_verify_catalog_start` (positive + negative bad-column query).
    let good_queries = [SqlVerificationQueryEntry {
        name: MojoSlice::from_bytes(b"select_notes"),
        sql: MojoSlice::from_bytes(b"SELECT id, body, tag FROM notes WHERE id = ?"),
        expected_params: 1,
    }];
    let f_vg = WakeFlag::new();
    let vg_out = await_async_op(
        unsafe {
            effect_sql_verify_catalog_start(
                client,
                &raw const journal,
                entries.as_ptr(),
                entries.len(),
                good_queries.as_ptr(),
                good_queries.len(),
                1,
                Arc::as_ptr(&f_vg).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_vg,
    );
    assert_eq!(vg_out.status, SqlStatus::Ok.as_i32());
    let sum_h = vg_out.handle.cast::<SqlVerificationSummary>();
    let mut summary = SqlVerificationSummary::default();
    assert_eq!(
        unsafe { effect_sql_verify_summary_read(sum_h, &raw mut summary) },
        SqlStatus::Ok.as_i32()
    );
    assert_eq!(summary.migrations_applied, 2);
    assert_eq!(summary.queries_verified, 1);
    assert_eq!(summary.reversibility_verified, 1);
    unsafe { effect_sql_verify_summary_destroy(sum_h) };

    let bad_queries = [SqlVerificationQueryEntry {
        name: MojoSlice::from_bytes(b"bad_col"),
        sql: MojoSlice::from_bytes(b"SELECT nonexistent_col FROM notes"),
        expected_params: 0,
    }];
    let f_vb = WakeFlag::new();
    let vb_out = await_async_op(
        unsafe {
            effect_sql_verify_catalog_start(
                client,
                &raw const journal,
                entries.as_ptr(),
                entries.len(),
                bad_queries.as_ptr(),
                bad_queries.len(),
                0,
                Arc::as_ptr(&f_vb).cast_mut().cast::<c_void>(),
                wake_flag_cb,
                &raw mut st,
            )
        },
        &f_vb,
    );
    assert_ne!(vb_out.status, SqlStatus::Ok.as_i32());

    // Clean teardown verifies 0 leaked bytes across all partitions!
    unsafe {
        effect_sql_migrator_destroy(mig);
        effect_sql_client_close(client);
        effect_sql_client_destroy(client);
    }
    assert_eq!(sql_alloc.active_bytes.load(Ordering::SeqCst), 0);
    drop(rt);
    assert_eq!(rt_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}
