//! Rust FFI bridge crate for `mpkgs/effect_sql` wrapping untouched `crates/effect_sql` + `sqlx_turso`.
//!
//! ZERO `#[global_allocator]` lives here. ZERO HTTP/Axum/Tower dependencies live here.
//! Every SQL partition and opaque FFI handle is funded strictly inside the consumer's dedicated
//! `Region[SqlSegment]`, async operations run on the injected `SharedTokioHandle` (zero duplicate
//! Tokio thread pools), standalone SQL operations and migrations execute through `SqlClient` /
//! `SqlMigrator` Effects on regional `RunFrames`, and `SqlBridgeClient::kernel()` /
//! `effect_sql_client_kernel_ptr` let sibling Rust bridges (`effect_server_identity`,
//! `effect_server_web`) share the exact `SqlKernel` with zero FFI hops.

#![allow(clippy::significant_drop_tightening)]

pub mod abi;
pub mod client;
pub mod demand;
pub mod memory;
pub mod migrator;
pub mod ops;
pub mod runner;

use crate::abi::{
    SQL_TX_IMMEDIATE, SqlBatchStatement, SqlCapacities, SqlConnectOptions, SqlDemand,
    SqlDirtyMigrationInfo, SqlDriverCancelFn, SqlDriverDestroyFn, SqlDriverInstallWakerFn,
    SqlDriverPollFn, SqlMemoryReport, SqlMigrationEntry, SqlObserverCallbacks, SqlOpOutcome,
    SqlParam, SqlSegmentBudget, SqlStatus, SqlSyncStats, SqlVerificationQueryEntry,
    SqlVerificationSummary, parse_tx_mode,
};
use crate::client::{
    CallbackSqlObserver, SqlBridgeClient, SqlBridgeInner, SqlEffectEnv, count_none, count_u64,
};
use crate::demand::compute_sql_demand;
use crate::memory::{
    REGION_SQL_BATCHES, REGION_SQL_META, REGION_SQL_ROW_LANES, REGION_SQL_ROWS, REGION_SQL_SESSIONS,
};
use crate::migrator::{
    SqlDirtyMigrationHandle, SqlDownPlanHandle, SqlMigratorHandle, SqlRecoverySessionHandle,
    SqlVersionList, begin_recovery_session, build_migration_catalog, migrator_down_effect,
    migrator_down_with_plan_effect, migrator_initialize_effect, migrator_inspect_dirty_effect,
    migrator_plan_down_effect, migrator_plan_up_effect, migrator_recover_effect,
    migrator_up_effect, parse_verification_queries, verifier_catalog_effect,
};
use crate::ops::{
    SqlAsyncOp, SqlBatchResultSet, SqlCursorHandle, SqlRowSet, SqlSessionHandle, batch_effect,
    batch_with_results_effect, cursor_close_from_raw_effect, cursor_next_from_raw_effect,
    cursor_open_effect, drop_batch_result_set, drop_cursor_handle, drop_row_set,
    drop_session_handle, execute_effect, first_row_effect, query_rows_effect, row_column_count,
    row_column_index, row_column_name, row_get_blob, row_get_f64, row_get_i64, row_get_text,
    row_is_null, savepoint_begin_effect, scalar_f64_effect, scalar_i64_effect,
    session_close_effect, session_open_effect, stage_batch_statements, tx_begin_with_mode_effect,
    tx_commit_effect, tx_rollback_effect,
};
use crate::runner::run_mojo_effect_blocking;
use core::ffi::c_void;
use effect::{Effect, effect_map, effect_try_future};
use effect_sql::{SqlError, SqlOperation};
use effect_sql::kernel::NativeSession;
use mojo_effect_bridge::abi::{MojoAllocatorVTable, MojoSlice, MojoWakeFn};
use mojo_effect_bridge::allocator::{
    VTableDropGuard, regional_as_mut, regional_as_ref, regional_from_raw,
};
use mojo_effect_bridge::tokio_runtime::SharedTokioHandle;
use native_interop::catch_ffi;
use std::sync::Arc;

pub use mojo_effect_bridge;

#[cfg(feature = "sync")]
use zstd as _;

/// Write `status` into an optional C-ABI `out_status` out-parameter when non-null.
const fn write_status_out(out_status: *mut i32, status: SqlStatus) {
    if !out_status.is_null() {
        // SAFETY: caller supplied a writable `out_status` pointer.
        unsafe { out_status.write(status.as_i32()) };
    }
}

/// Extract borrowed UTF-8 SQL and C-ABI parameter slice safely.
unsafe fn parse_sql_and_params<'a>(
    sql: *const MojoSlice,
    params: *const SqlParam,
    param_count: usize,
) -> Result<(&'a str, &'a [SqlParam]), SqlStatus> {
    if sql.is_null() {
        return Err(SqlStatus::Invalid);
    }
    // SAFETY: validated non-null `sql` pointer.
    let sql_slice = unsafe { *sql };
    // SAFETY: caller guarantees slice bytes are readable during the FFI call.
    let sql_bytes = unsafe { sql_slice.as_bytes() }.ok_or(SqlStatus::Invalid)?;
    let sql_str = core::str::from_utf8(sql_bytes).map_err(|_| SqlStatus::Invalid)?;
    let param_slice = if param_count == 0 {
        &[]
    } else if params.is_null() {
        return Err(SqlStatus::Invalid);
    } else {
        // SAFETY: caller guarantees `params` points to `param_count` initialized `SqlParam`s.
        unsafe { core::slice::from_raw_parts(params, param_count) }
    };
    Ok((sql_str, param_slice))
}

/// Clone the underlying `NativeSession` when `session_opt` points to a live regional handle.
unsafe fn optional_session(session_opt: *const SqlSessionHandle) -> Option<NativeSession> {
    // SAFETY: caller guarantees `session_opt` is null or a live regional `SqlSessionHandle`.
    unsafe { regional_as_ref::<SqlSessionHandle>(session_opt.cast()) }
        .map(|handle| handle.session.clone())
}

/// Spawn `program` on `inner`'s regional `RunFrames` and place its `SqlAsyncOp` in `REGION_SQL_META`.
fn spawn_regional_effect(
    inner: &Arc<SqlBridgeInner>,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    handle_dropper: Option<unsafe fn(*mut c_void)>,
    out_status: *mut i32,
    program: Effect<SqlOpOutcome, SqlError, SqlEffectEnv>,
) -> *mut SqlAsyncOp {
    let op =
        match SqlAsyncOp::spawn_effect(inner, mojo_wake_ctx, mojo_wake_fn, handle_dropper, program)
        {
            Ok(op) => op,
            Err(st) => {
                write_status_out(out_status, st);
                return core::ptr::null_mut();
            }
        };
    match inner.into_regional(op, REGION_SQL_META) {
        Ok(raw) => {
            write_status_out(out_status, SqlStatus::Ok);
            raw
        }
        Err(st) => {
            write_status_out(out_status, st);
            core::ptr::null_mut()
        }
    }
}

/// Regional dropper for `SqlVersionList` stored inside `REGION_SQL_META`.
///
/// # Safety
/// `ptr` must be null or a unique regional pointer returned by `into_regional::<SqlVersionList>`.
unsafe fn drop_version_list(ptr: *mut c_void) {
    // SAFETY: caller transfers sole ownership of the regional `SqlVersionList`.
    drop(unsafe { regional_from_raw::<SqlVersionList>(ptr) });
}

/// Regional dropper for `SqlDownPlanHandle` stored inside `REGION_SQL_META`.
///
/// # Safety
/// `ptr` must be null or a unique regional pointer returned by `into_regional::<SqlDownPlanHandle>`.
unsafe fn drop_down_plan(ptr: *mut c_void) {
    // SAFETY: caller transfers sole ownership of the regional `SqlDownPlanHandle`.
    drop(unsafe { regional_from_raw::<SqlDownPlanHandle>(ptr) });
}

/// Regional dropper for `SqlDirtyMigrationHandle` stored inside `REGION_SQL_META`.
///
/// # Safety
/// `ptr` must be null or a unique regional pointer returned by `into_regional::<SqlDirtyMigrationHandle>`.
unsafe fn drop_dirty_handle(ptr: *mut c_void) {
    // SAFETY: caller transfers sole ownership of the regional `SqlDirtyMigrationHandle`.
    drop(unsafe { regional_from_raw::<SqlDirtyMigrationHandle>(ptr) });
}

/// Regional dropper for `SqlRecoverySessionHandle` stored inside `REGION_SQL_META`.
///
/// # Safety
/// `ptr` must be null or a unique regional pointer returned by `into_regional::<SqlRecoverySessionHandle>`.
unsafe fn drop_recovery_session(ptr: *mut c_void) {
    // SAFETY: caller transfers sole ownership of the regional `SqlRecoverySessionHandle`.
    drop(unsafe { regional_from_raw::<SqlRecoverySessionHandle>(ptr) });
}

/// Regional dropper for `SqlVerificationSummary` stored inside `REGION_SQL_META`.
///
/// # Safety
/// `ptr` must be null or a unique regional pointer returned by `into_regional::<SqlVerificationSummary>`.
unsafe fn drop_verify_summary(ptr: *mut c_void) {
    // SAFETY: caller transfers sole ownership of the regional `SqlVerificationSummary`.
    let _ = unsafe { regional_from_raw::<SqlVerificationSummary>(ptr) };
}

// ---------------------------------------------------------------------------
// 1. Exact Checked Demand & Memory Telemetry
// ---------------------------------------------------------------------------

/// Query exact checked lower-bound SQL partition byte floors for consumer's `SqlCapacities`.
///
/// # Safety
/// `capacities` and `out_demand` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_query_demand(
    capacities: *const SqlCapacities,
    out_demand: *mut SqlDemand,
) -> i32 {
    catch_ffi(|| {
        if capacities.is_null() || out_demand.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: validated non-null `capacities`.
        let cap = unsafe { &*capacities };
        match compute_sql_demand(cap) {
            Ok(demand) => {
                // SAFETY: caller supplied writable `out_demand`.
                unsafe { out_demand.write(demand) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(err) => Ok(SqlStatus::from_memory(err).as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Snapshot per-partition active, peak, capacity, and refusal metrics across all 7 SQL partitions.
///
/// # Safety
/// `client` and `out_report` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_memory_report(
    client: *const SqlBridgeClient,
    out_report: *mut SqlMemoryReport,
) -> i32 {
    catch_ffi(|| {
        if out_report.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        match client_ref.memory_report() {
            Ok(report) => {
                // SAFETY: caller supplied writable `out_report`.
                unsafe { out_report.write(report) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(err) => Ok(SqlStatus::from_memory(err).as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

// ---------------------------------------------------------------------------
// 2. Client Lifecycle & Shared `SqlKernel` Accessors
// ---------------------------------------------------------------------------

/// Open a regional `SqlBridgeClient` inside consumer's dedicated `Region[SqlSegment]`,
/// sharing the injected `SharedTokioHandle` (from `StandaloneTokioRuntime` or `AsgiRustRuntime`).
///
/// # Safety
/// `vtable`, `shared_tokio`, `capacities`, `budget`, and `options` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_client_open(
    vtable: *const MojoAllocatorVTable,
    shared_tokio: *const SharedTokioHandle,
    capacities: *const SqlCapacities,
    budget: *const SqlSegmentBudget,
    options: *const SqlConnectOptions,
    out_status: *mut i32,
) -> *mut SqlBridgeClient {
    catch_ffi(|| {
        if vtable.is_null()
            || shared_tokio.is_null()
            || capacities.is_null()
            || budget.is_null()
            || options.is_null()
        {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: validated non-null pointers.
        let (vt, tokio_ref, cap, bdg, opts) =
            unsafe { (*vtable, &*shared_tokio, *capacities, *budget, &*options) };
        let vtable_guard = VTableDropGuard::new(vt);
        let cloned_tokio = match tokio_ref.try_clone() {
            Ok(t) => t,
            Err(st) => {
                write_status_out(out_status, SqlStatus::from_code(st.as_i32()));
                return Ok(core::ptr::null_mut());
            }
        };
        match SqlBridgeClient::open(vtable_guard.disarm(), cloned_tokio, cap, bdg, opts) {
            Ok(client) => {
                let inner = Arc::clone(client.inner());
                match inner.into_regional(client, REGION_SQL_META) {
                    Ok(raw) => {
                        write_status_out(out_status, SqlStatus::Ok);
                        Ok(raw)
                    }
                    Err(st) => {
                        write_status_out(out_status, st);
                        Ok(core::ptr::null_mut())
                    }
                }
            }
            Err(meta) => {
                write_status_out(out_status, meta.status);
                Ok(core::ptr::null_mut())
            }
        }
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Explicitly close the underlying `TursoPool` before destroying `client`.
///
/// # Safety
/// `client` must be null or a valid live pointer from `effect_sql_client_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_client_close(client: *mut SqlBridgeClient) {
    let _ = catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        if let Some(client_ref) = unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) } {
            client_ref.close();
        }
        Ok(())
    });
}

/// Close and destroy a `SqlBridgeClient`, reclaiming 100% of its 7 SQL partitions.
///
/// # Safety
/// `client` must be null or a unique pointer returned by `effect_sql_client_open`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_client_destroy(client: *mut SqlBridgeClient) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `SqlBridgeClient`.
        if let Some(owned) = unsafe { regional_from_raw::<SqlBridgeClient>(client.cast()) } {
            owned.close();
            drop(owned);
        }
        Ok(())
    });
}

/// Borrow the untouched `&effect_sql::kernel::SqlKernel` pointer for sibling Rust bridges
/// (`mpkgs/effect_server_identity`, `mpkgs/effect_server_web`) with zero FFI round-trips.
///
/// # Safety
/// `client` must be null or a live pointer from `effect_sql_client_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_client_kernel_ptr(
    client: *const SqlBridgeClient,
) -> *const c_void {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            return Ok(core::ptr::null());
        };
        let kernel: &effect_sql::kernel::SqlKernel = client_ref.kernel();
        Ok(core::ptr::from_ref(kernel).cast::<c_void>())
    })
    .unwrap_or(core::ptr::null())
}

/// Borrow the untouched `&effect_sql::SqlClient` pointer for sibling Rust bridges.
///
/// # Safety
/// `client` must be null or a live pointer from `effect_sql_client_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_client_ptr(client: *const SqlBridgeClient) -> *const c_void {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            return Ok(core::ptr::null());
        };
        let sql_client: &effect_sql::SqlClient = client_ref.client();
        Ok(core::ptr::from_ref(sql_client).cast::<c_void>())
    })
    .unwrap_or(core::ptr::null())
}

/// Return `1` if `client` was opened as a synchronized Turso replica, `0` otherwise.
///
/// # Safety
/// `client` must be null or a live pointer from `effect_sql_client_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_client_is_sync_replica(client: *const SqlBridgeClient) -> u8 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            return Ok(0);
        };
        Ok(u8::from(client_ref.inner().is_sync_replica))
    })
    .unwrap_or(0)
}

/// Register a redacted SQL telemetry observer once on `client` (receives only `SqlOperation`,
/// duration, status flags, and optional row/affected counts — NEVER SQL text or parameters).
///
/// # Safety
/// `client` and `callbacks` must be valid non-null pointers; `callbacks` function pointers and
/// `ctx` must remain thread-safe until `drop_ctx` is invoked on client teardown.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_set_observer(
    client: *const SqlBridgeClient,
    callbacks: *const SqlObserverCallbacks,
) -> i32 {
    catch_ffi(|| {
        if callbacks.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        // SAFETY: validated non-null `callbacks`.
        let cbs = unsafe { *callbacks };
        if cbs.on_completed.is_none() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        if client_ref.inner().effect_env.has_observer() {
            return Ok(SqlStatus::Consumed.as_i32());
        }
        let observer = Arc::new(CallbackSqlObserver::new(cbs));
        let observer_dyn: Arc<dyn effect_sql::SqlObservation> = observer.clone();
        match client_ref.inner().effect_env.set_observer(observer_dyn) {
            Ok(()) => Ok(SqlStatus::Ok.as_i32()),
            Err(st) => {
                observer.disarm();
                Ok(st.as_i32())
            }
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

// ---------------------------------------------------------------------------
// 3. Outer 0%-CPU Mojo Effect Runner over `SharedTokioHandle`
// ---------------------------------------------------------------------------

/// Drive ANY outer Mojo `Effect` driver to settlement on `shared_tokio` at 0% idle CPU.
///
/// # Safety
/// `shared_tokio` and `mojo_driver` must be valid non-null pointers paired with the callbacks.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_run_mojo_effect_blocking(
    shared_tokio: *const SharedTokioHandle,
    mojo_driver: *mut c_void,
    poll_fn: SqlDriverPollFn,
    cancel_fn: SqlDriverCancelFn,
    destroy_fn: SqlDriverDestroyFn,
    install_waker_fn: SqlDriverInstallWakerFn,
) -> i32 {
    catch_ffi(|| {
        if shared_tokio.is_null() || mojo_driver.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `shared_tokio` and `mojo_driver` are valid for this blocking call.
        let handle = unsafe { &*shared_tokio };
        Ok(unsafe {
            run_mojo_effect_blocking(
                handle,
                mojo_driver,
                poll_fn,
                cancel_fn,
                destroy_fn,
                install_waker_fn,
            )
        }
        .as_i32())
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

// ---------------------------------------------------------------------------
// 4. Async Operation Poll / Cancel / Destroy
// ---------------------------------------------------------------------------

/// Poll an async SQL operation. Returns `SqlStatus::Pending` while running, or `SqlStatus::Ok`
/// once settled (populating `out_outcome` with the operation's status and result payload).
///
/// # Safety
/// `op` and `out_outcome` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_op_poll(
    op: *mut SqlAsyncOp,
    out_outcome: *mut SqlOpOutcome,
) -> i32 {
    catch_ffi(|| {
        if out_outcome.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `op` is null or a live regional `SqlAsyncOp`.
        let Some(op_ref) = (unsafe { regional_as_ref::<SqlAsyncOp>(op.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        Ok(op_ref.poll().map_or_else(
            || SqlStatus::Pending.as_i32(),
            |outcome| {
                // SAFETY: caller supplied writable `out_outcome`.
                unsafe { out_outcome.write(outcome) };
                SqlStatus::Ok.as_i32()
            },
        ))
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Cancel an in-flight async SQL operation and disarm its Mojo waker.
///
/// # Safety
/// `op` must be null or a live pointer returned by `effect_sql_*_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_op_cancel(op: *mut SqlAsyncOp) {
    let _ = catch_ffi(|| {
        // SAFETY: caller guarantees exclusive access to the live regional `SqlAsyncOp`.
        if let Some(op_ref) = unsafe { regional_as_mut::<SqlAsyncOp>(op.cast()) } {
            op_ref.cancel();
        }
        Ok(())
    });
}

/// Destroy an async SQL operation handle (cancelling and reclaiming any unconsumed result).
///
/// # Safety
/// `op` must be null or a unique pointer returned by `effect_sql_*_start`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_op_destroy(op: *mut SqlAsyncOp) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `SqlAsyncOp`.
        drop(unsafe { regional_from_raw::<SqlAsyncOp>(op.cast()) });
        Ok(())
    });
}

// ---------------------------------------------------------------------------
// 5. Non-Blocking Async SQL Operations (SharedTokioHandle + MojoWakeSlot)
// ---------------------------------------------------------------------------

/// Start non-blocking `execute` on `client` (or active `session_opt`).
///
/// # Safety
/// `client` and `sql` must be valid non-null pointers; `params` valid for `param_count` entries.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_execute_start(
    client: *const SqlBridgeClient,
    session_opt: *const SqlSessionHandle,
    sql: *const MojoSlice,
    params: *const SqlParam,
    param_count: usize,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(client_ref.inner());
        // SAFETY: validated caller pointers.
        let (sql_str, param_slice) = match unsafe { parse_sql_and_params(sql, params, param_count) }
        {
            Ok(pair) => pair,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let prepared = match inner.prepare_statement(sql_str, param_slice) {
            Ok(p) => p,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        // SAFETY: optional live regional session handle.
        let sess = unsafe { optional_session(session_opt) };
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Execute,
                execute_effect(&inner, sess, prepared),
                count_u64,
            ),
            map: |affected| {
                let mut out = SqlOpOutcome::ok();
                out.u64_val = affected;
                out
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Start non-blocking `scalar_i64` on `client` (or active `session_opt`).
///
/// # Safety
/// `client` and `sql` must be valid non-null pointers; `params` valid for `param_count` entries.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_scalar_i64_start(
    client: *const SqlBridgeClient,
    session_opt: *const SqlSessionHandle,
    sql: *const MojoSlice,
    params: *const SqlParam,
    param_count: usize,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(client_ref.inner());
        // SAFETY: validated caller pointers.
        let (sql_str, param_slice) = match unsafe { parse_sql_and_params(sql, params, param_count) }
        {
            Ok(pair) => pair,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let prepared = match inner.prepare_statement(sql_str, param_slice) {
            Ok(p) => p,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        // SAFETY: optional live regional session handle.
        let sess = unsafe { optional_session(session_opt) };
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Scalar,
                scalar_i64_effect(&inner, sess, prepared),
                count_none,
            ),
            map: |val| {
                let mut out = SqlOpOutcome::ok();
                out.i64_val = val;
                out
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Start non-blocking `scalar_f64` on `client` (or active `session_opt`).
///
/// # Safety
/// `client` and `sql` must be valid non-null pointers; `params` valid for `param_count` entries.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_scalar_f64_start(
    client: *const SqlBridgeClient,
    session_opt: *const SqlSessionHandle,
    sql: *const MojoSlice,
    params: *const SqlParam,
    param_count: usize,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(client_ref.inner());
        // SAFETY: validated caller pointers.
        let (sql_str, param_slice) = match unsafe { parse_sql_and_params(sql, params, param_count) }
        {
            Ok(pair) => pair,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let prepared = match inner.prepare_statement(sql_str, param_slice) {
            Ok(p) => p,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        // SAFETY: optional live regional session handle.
        let sess = unsafe { optional_session(session_opt) };
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Scalar,
                scalar_f64_effect(&inner, sess, prepared),
                count_none,
            ),
            map: |val| {
                let mut out = SqlOpOutcome::ok();
                out.f64_val = val;
                out
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Start non-blocking `first_row` returning `outcome.bool_val == 1` + 1-row `SqlRowSet` handle
/// when present, or `outcome.bool_val == 0` + null handle when absent.
///
/// # Safety
/// `client` and `sql` must be valid non-null pointers; `params` valid for `param_count` entries.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_first_row_start(
    client: *const SqlBridgeClient,
    session_opt: *const SqlSessionHandle,
    sql: *const MojoSlice,
    params: *const SqlParam,
    param_count: usize,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(client_ref.inner());
        // SAFETY: validated caller pointers.
        let (sql_str, param_slice) = match unsafe { parse_sql_and_params(sql, params, param_count) }
        {
            Ok(pair) => pair,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let prepared = match inner.prepare_statement(sql_str, param_slice) {
            Ok(p) => p,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        // SAFETY: optional live regional session handle.
        let sess = unsafe { optional_session(session_opt) };
        let place_inner = Arc::clone(&inner);
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::First,
                first_row_effect(&inner, sess, prepared),
                |opt: &Option<SqlRowSet>| Some(u64::from(opt.is_some())),
            ),
            map: move |row_opt| {
                row_opt.map_or_else(SqlOpOutcome::ok, |row_set| {
                    match place_inner.into_regional(row_set, REGION_SQL_ROWS) {
                        Ok(raw) => {
                            let mut out = SqlOpOutcome::ok();
                            out.bool_val = 1;
                            out.u64_val = 1;
                            out.handle = raw.cast::<c_void>();
                            out
                        }
                        Err(st) => SqlOpOutcome::from_status(st),
                    }
                })
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            Some(drop_row_set),
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Start non-blocking `query_rows` into `PreparedSqlRows<TursoRow>` backed by `PreparedSqlRowLanes`.
///
/// # Safety
/// `client` and `sql` must be valid non-null pointers; `params` valid for `param_count` entries.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_query_rows_start(
    client: *const SqlBridgeClient,
    session_opt: *const SqlSessionHandle,
    sql: *const MojoSlice,
    params: *const SqlParam,
    param_count: usize,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(client_ref.inner());
        // SAFETY: validated caller pointers.
        let (sql_str, param_slice) = match unsafe { parse_sql_and_params(sql, params, param_count) }
        {
            Ok(pair) => pair,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let prepared = match inner.prepare_statement(sql_str, param_slice) {
            Ok(p) => p,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        // SAFETY: optional live regional session handle.
        let sess = unsafe { optional_session(session_opt) };
        let place_inner = Arc::clone(&inner);
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Query,
                query_rows_effect(Arc::clone(&inner), sess, prepared),
                |rows: &SqlRowSet| Some(rows.len() as u64),
            ),
            map: move |row_set| {
                let len = row_set.len() as u64;
                match place_inner.into_regional(row_set, REGION_SQL_ROWS) {
                    Ok(raw) => {
                        let mut out = SqlOpOutcome::ok();
                        out.u64_val = len;
                        out.handle = raw.cast::<c_void>();
                        out
                    }
                    Err(st) => SqlOpOutcome::from_status(st),
                }
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            Some(drop_row_set),
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Start non-blocking atomic `batch` staged through `REGION_SQL_BATCHES` + `REGION_SQL_STATEMENTS`.
///
/// # Safety
/// `client` must be valid; `stmts` must be readable for `stmt_count` entries when `stmt_count > 0`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_batch_start(
    client: *const SqlBridgeClient,
    session_opt: *const SqlSessionHandle,
    stmts: *const SqlBatchStatement,
    stmt_count: usize,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        if stmt_count > 0 && stmts.is_null() {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(client_ref.inner());
        let entries = if stmt_count == 0 {
            &[]
        } else {
            // SAFETY: validated non-null `stmts` with `stmt_count` items.
            unsafe { core::slice::from_raw_parts(stmts, stmt_count) }
        };
        // SAFETY: optional live regional session handle.
        let sess = unsafe { optional_session(session_opt) };
        let batch = match stage_batch_statements(&inner, sess.is_some(), entries) {
            Ok(b) => b,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Batch,
                batch_effect(&inner, sess, batch),
                count_u64,
            ),
            map: |total| {
                let mut out = SqlOpOutcome::ok();
                out.u64_val = total;
                out
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Start non-blocking row-returning `batch_with_results` preserving EVERY statement's affected-row
/// metadata AND every returned `TursoRow` zero-copy in `REGION_SQL_BATCHES` + `REGION_SQL_ROW_LANES`.
///
/// # Safety
/// `client` must be valid; `stmts` must be readable for `stmt_count` entries when `stmt_count > 0`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_batch_results_start(
    client: *const SqlBridgeClient,
    session_opt: *const SqlSessionHandle,
    stmts: *const SqlBatchStatement,
    stmt_count: usize,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        if stmt_count > 0 && stmts.is_null() {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(client_ref.inner());
        let entries = if stmt_count == 0 {
            &[]
        } else {
            // SAFETY: validated non-null `stmts` with `stmt_count` items.
            unsafe { core::slice::from_raw_parts(stmts, stmt_count) }
        };
        // SAFETY: optional live regional session handle.
        let sess = unsafe { optional_session(session_opt) };
        let batch = match stage_batch_statements(&inner, sess.is_some(), entries) {
            Ok(b) => b,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let place_inner = Arc::clone(&inner);
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Batch,
                batch_with_results_effect(Arc::clone(&inner), sess, batch),
                |res: &SqlBatchResultSet| Some(res.len() as u64),
            ),
            map: move |result_set| {
                let len = result_set.len() as u64;
                match place_inner.into_regional(result_set, REGION_SQL_BATCHES) {
                    Ok(raw) => {
                        let mut out = SqlOpOutcome::ok();
                        out.u64_val = len;
                        out.handle = raw.cast::<c_void>();
                        out
                    }
                    Err(st) => SqlOpOutcome::from_status(st),
                }
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            Some(drop_batch_result_set),
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

// ---------------------------------------------------------------------------
// 6. Streaming Incremental Cursor (`PreparedSqlRowLanes` 1-row-at-a-time)
// ---------------------------------------------------------------------------

/// Open a streaming incremental cursor for `fold_rows` / `PullStream`.
///
/// # Safety
/// `client` and `sql` must be valid non-null pointers; `params` valid for `param_count`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_cursor_open_start(
    client: *const SqlBridgeClient,
    session_opt: *const SqlSessionHandle,
    sql: *const MojoSlice,
    params: *const SqlParam,
    param_count: usize,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(client_ref.inner());
        // SAFETY: validated caller pointers.
        let (sql_str, param_slice) = match unsafe { parse_sql_and_params(sql, params, param_count) }
        {
            Ok(pair) => pair,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let prepared = match inner.prepare_statement(sql_str, param_slice) {
            Ok(p) => p,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        // SAFETY: optional live regional session handle.
        let sess = unsafe { optional_session(session_opt) };
        let place_inner = Arc::clone(&inner);
        let program = effect_map! {
            program: cursor_open_effect(Arc::clone(&inner), sess, prepared),
            map: move |cursor| match place_inner.into_regional(cursor, REGION_SQL_ROW_LANES) {
                Ok(raw) => {
                    let mut out = SqlOpOutcome::ok();
                    out.handle = raw.cast::<c_void>();
                    out
                }
                Err(st) => SqlOpOutcome::from_status(st),
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            Some(drop_cursor_handle),
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Advance streaming cursor to next row (`outcome.bool_val == 1` if row available, `0` on EOF).
///
/// # Safety
/// `cursor` must remain alive until the returned `SqlAsyncOp` settles or is cancelled.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_cursor_next_start(
    cursor: *const SqlCursorHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `cursor` stays live while this op is polled.
        let Some(cursor_ref) = (unsafe { regional_as_ref::<SqlCursorHandle>(cursor.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&cursor_ref.client);
        let cursor_addr = cursor as usize;
        // SAFETY: caller guarantees `cursor` stays live while this op is polled.
        let next_program = unsafe { cursor_next_from_raw_effect(cursor_addr) };
        let program = effect_map! {
            program: next_program,
            map: |has_row| {
                let mut out = SqlOpOutcome::ok();
                out.bool_val = u8::from(has_row);
                out
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Close a streaming cursor asynchronously and release its row lane + optional owned session.
///
/// # Safety
/// `cursor` must remain alive until the returned `SqlAsyncOp` settles.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_cursor_close_start(
    cursor: *const SqlCursorHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `cursor` is null or a live regional `SqlCursorHandle`.
        let Some(cursor_ref) = (unsafe { regional_as_ref::<SqlCursorHandle>(cursor.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&cursor_ref.client);
        let cursor_addr = cursor as usize;
        // SAFETY: caller keeps `cursor` alive until close settles, then calls `destroy`.
        let close_program = unsafe { cursor_close_from_raw_effect(cursor_addr) };
        let program = effect_map! {
            program: close_program,
            map: |()| SqlOpOutcome::ok(),
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Destroy a `SqlCursorHandle`.
///
/// # Safety
/// `cursor` must be null or a unique pointer returned from `effect_sql_cursor_open_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_cursor_destroy(cursor: *mut SqlCursorHandle) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `SqlCursorHandle`.
        drop(unsafe { regional_from_raw::<SqlCursorHandle>(cursor.cast()) });
        Ok(())
    });
}

// ---------------------------------------------------------------------------
// 7. Session, Linear Transaction (`BEGIN IMMEDIATE`) & Savepoint Operations
// ---------------------------------------------------------------------------

/// Acquire a pooled `NativeSession` from `PreparedSqlSessionPool` (`REGION_SQL_SESSIONS`).
///
/// # Safety
/// `client` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_session_open_start(
    client: *const SqlBridgeClient,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(client_ref.inner());
        let place_inner = Arc::clone(&inner);
        let program = effect_map! {
            program: session_open_effect(Arc::clone(&inner)),
            map: move |handle| match place_inner.into_regional(handle, REGION_SQL_SESSIONS) {
                Ok(raw) => {
                    let mut out = SqlOpOutcome::ok();
                    out.handle = raw.cast::<c_void>();
                    out
                }
                Err(st) => SqlOpOutcome::from_status(st),
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            Some(drop_session_handle),
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Close a root session asynchronously (rolling back any unsettled frames in `sql.cleanup`).
///
/// # Safety
/// `session` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_session_close_start(
    session: *const SqlSessionHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `session` is null or a live regional `SqlSessionHandle`.
        let Some(s) = (unsafe { regional_as_ref::<SqlSessionHandle>(session.cast()) }) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let (sess_clone, inner) = (s.session.clone(), Arc::clone(&s.client));
        let program = effect_map! {
            program: session_close_effect(sess_clone),
            map: |()| SqlOpOutcome::ok(),
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Destroy a `SqlSessionHandle` (root session, transaction, or savepoint).
///
/// # Safety
/// `session` must be null or a unique pointer returned from session/tx/savepoint open.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_session_destroy(session: *mut SqlSessionHandle) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `SqlSessionHandle`.
        drop(unsafe { regional_from_raw::<SqlSessionHandle>(session.cast()) });
        Ok(())
    });
}

/// Begin a typed Turso transaction (`Deferred`, `Immediate`, `Exclusive`, or native MVCC
/// `Concurrent` / `BEGIN CONCURRENT`) on `session`.
/// Rejects synchronized replicas with `SqlStatus::ReplicaNotAuthoritative`.
///
/// # Safety
/// `session` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_tx_begin_with_mode_start(
    session: *const SqlSessionHandle,
    mode_code: u8,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        let Some(mode) = parse_tx_mode(mode_code) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        // SAFETY: caller guarantees `session` is null or a live regional `SqlSessionHandle`.
        let Some(s) = (unsafe { regional_as_ref::<SqlSessionHandle>(session.cast()) }) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let (sess_clone, inner) = (s.session.clone(), Arc::clone(&s.client));
        let place_inner = Arc::clone(&inner);
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Transaction,
                tx_begin_with_mode_effect(sess_clone, mode, Arc::clone(&inner)),
                count_none,
            ),
            map: move |handle| match place_inner.into_regional(handle, REGION_SQL_SESSIONS) {
                Ok(raw) => {
                    let mut out = SqlOpOutcome::ok();
                    out.handle = raw.cast::<c_void>();
                    out
                }
                Err(st) => SqlOpOutcome::from_status(st),
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            Some(drop_session_handle),
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Begin a `BEGIN IMMEDIATE` transaction on `session` (convenience wrapper over
/// `effect_sql_tx_begin_with_mode_start(..., SQL_TX_IMMEDIATE, ...)`).
///
/// # Safety
/// `session` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_tx_begin_start(
    session: *const SqlSessionHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    // SAFETY: delegates directly to `effect_sql_tx_begin_with_mode_start`.
    unsafe {
        effect_sql_tx_begin_with_mode_start(
            session,
            SQL_TX_IMMEDIATE,
            mojo_wake_ctx,
            mojo_wake_fn,
            out_status,
        )
    }
}

/// Commit a transaction (or release a savepoint). Preserves `CommitOutcomeUnknown` distinctly!
///
/// # Safety
/// `tx` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_tx_commit_start(
    tx: *const SqlSessionHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `tx` is null or a live regional `SqlSessionHandle`.
        let Some(s) = (unsafe { regional_as_ref::<SqlSessionHandle>(tx.cast()) }) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let (sess_clone, inner) = (s.session.clone(), Arc::clone(&s.client));
        let program = effect_map! {
            program: tx_commit_effect(sess_clone),
            map: |()| SqlOpOutcome::ok(),
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Roll back a transaction (or roll back to & release a savepoint).
///
/// # Safety
/// `tx` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_tx_rollback_start(
    tx: *const SqlSessionHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `tx` is null or a live regional `SqlSessionHandle`.
        let Some(s) = (unsafe { regional_as_ref::<SqlSessionHandle>(tx.cast()) }) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let (sess_clone, inner) = (s.session.clone(), Arc::clone(&s.client));
        let program = effect_map! {
            program: tx_rollback_effect(sess_clone),
            map: |()| SqlOpOutcome::ok(),
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Begin a nested savepoint on an active transaction or savepoint.
///
/// # Safety
/// `parent` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_savepoint_begin_start(
    parent: *const SqlSessionHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `parent` is null or a live regional `SqlSessionHandle`.
        let Some(s) = (unsafe { regional_as_ref::<SqlSessionHandle>(parent.cast()) }) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let (sess_clone, parent_depth, inner) = (s.session.clone(), s.depth, Arc::clone(&s.client));
        let place_inner = Arc::clone(&inner);
        let program = effect_map! {
            program: savepoint_begin_effect(sess_clone, parent_depth, Arc::clone(&inner)),
            map: move |handle| match place_inner.into_regional(handle, REGION_SQL_SESSIONS) {
                Ok(raw) => {
                    let mut out = SqlOpOutcome::ok();
                    out.handle = raw.cast::<c_void>();
                    out
                }
                Err(st) => SqlOpOutcome::from_status(st),
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            Some(drop_session_handle),
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Release a nested savepoint (`RELEASE SAVEPOINT`).
///
/// # Safety
/// `sp` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_savepoint_release_start(
    sp: *const SqlSessionHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    // SAFETY: delegates directly to savepoint commit semantics.
    unsafe { effect_sql_tx_commit_start(sp, mojo_wake_ctx, mojo_wake_fn, out_status) }
}

/// Roll back to and release a nested savepoint (`ROLLBACK TO SAVEPOINT`).
///
/// # Safety
/// `sp` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_savepoint_rollback_to_start(
    sp: *const SqlSessionHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    // SAFETY: delegates directly to savepoint rollback semantics.
    unsafe { effect_sql_tx_rollback_start(sp, mojo_wake_ctx, mojo_wake_fn, out_status) }
}

// ---------------------------------------------------------------------------
// 8. Zero-Copy Borrowed Row Accessors (`SqlRowSet` & `SqlCursorHandle`)
// ---------------------------------------------------------------------------

/// Number of rows retained in `rows`.
///
/// # Safety
/// `rows` must be null or a valid live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_rows_len(rows: *const SqlRowSet) -> usize {
    catch_ffi(|| {
        // SAFETY: caller guarantees `rows` is null or a live regional `SqlRowSet`.
        Ok(unsafe { regional_as_ref::<SqlRowSet>(rows.cast()) }.map_or(0, SqlRowSet::len))
    })
    .unwrap_or(0)
}

/// Number of columns in row `row_idx`.
///
/// # Safety
/// `rows` must be null or a valid live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_rows_column_count(
    rows: *const SqlRowSet,
    row_idx: usize,
) -> usize {
    catch_ffi(|| {
        // SAFETY: caller guarantees `rows` is null or a live regional `SqlRowSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlRowSet>(rows.cast()) }) else {
            return Ok(0);
        };
        Ok(set.row(row_idx).map_or(0, row_column_count))
    })
    .unwrap_or(0)
}

/// Borrow zero-copy UTF-8 column name slice from `SqlRowSet`.
///
/// # Safety
/// `rows` and `out_slice` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_rows_column_name(
    rows: *const SqlRowSet,
    row_idx: usize,
    col_idx: usize,
    out_slice: *mut MojoSlice,
) -> i32 {
    catch_ffi(|| {
        if out_slice.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `rows` is null or a live regional `SqlRowSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlRowSet>(rows.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(row) = set.row(row_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        match row_column_name(row, col_idx) {
            Ok(slice) => {
                // SAFETY: caller supplied writable `out_slice`.
                unsafe { out_slice.write(slice) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Look up column ordinal by UTF-8 name without allocation.
///
/// # Safety
/// `rows`, `name`, and `out_col_idx` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_rows_column_index(
    rows: *const SqlRowSet,
    row_idx: usize,
    name: *const MojoSlice,
    out_col_idx: *mut usize,
) -> i32 {
    catch_ffi(|| {
        if name.is_null() || out_col_idx.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `rows` is null or a live regional `SqlRowSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlRowSet>(rows.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        // SAFETY: validated non-null `name`.
        let name_slice = unsafe { *name };
        let Some(row) = set.row(row_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        // SAFETY: caller guarantees `name_slice` bytes are readable.
        let Some(bytes) = (unsafe { name_slice.as_bytes() }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Ok(name_str) = core::str::from_utf8(bytes) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        match row_column_index(row, name_str) {
            Ok(idx) => {
                // SAFETY: caller supplied writable `out_col_idx`.
                unsafe { out_col_idx.write(idx) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Check whether cell `(row_idx, col_idx)` is SQL `NULL`.
///
/// # Safety
/// `rows` and `out_is_null` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_rows_is_null(
    rows: *const SqlRowSet,
    row_idx: usize,
    col_idx: usize,
    out_is_null: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if out_is_null.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `rows` is null or a live regional `SqlRowSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlRowSet>(rows.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(row) = set.row(row_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        match row_is_null(row, col_idx) {
            Ok(is_null) => {
                // SAFETY: caller supplied writable `out_is_null`.
                unsafe { out_is_null.write(u8::from(is_null)) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Read `i64` cell `(row_idx, col_idx)` from `SqlRowSet`.
///
/// # Safety
/// `rows` and `out_val` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_rows_get_i64(
    rows: *const SqlRowSet,
    row_idx: usize,
    col_idx: usize,
    out_val: *mut i64,
) -> i32 {
    catch_ffi(|| {
        if out_val.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `rows` is null or a live regional `SqlRowSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlRowSet>(rows.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(row) = set.row(row_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        match row_get_i64(row, col_idx) {
            Ok(val) => {
                // SAFETY: caller supplied writable `out_val`.
                unsafe { out_val.write(val) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Read `f64` cell `(row_idx, col_idx)` from `SqlRowSet`.
///
/// # Safety
/// `rows` and `out_val` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_rows_get_f64(
    rows: *const SqlRowSet,
    row_idx: usize,
    col_idx: usize,
    out_val: *mut f64,
) -> i32 {
    catch_ffi(|| {
        if out_val.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `rows` is null or a live regional `SqlRowSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlRowSet>(rows.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(row) = set.row(row_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        match row_get_f64(row, col_idx) {
            Ok(val) => {
                // SAFETY: caller supplied writable `out_val`.
                unsafe { out_val.write(val) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Borrow zero-copy UTF-8 `TEXT` slice directly from `SqlRowSet`'s `PreparedTursoRowsPool` slab.
///
/// # Safety
/// `rows` and `out_slice` must be valid non-null pointers; borrowed slice is valid while `rows` is live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_rows_get_text(
    rows: *const SqlRowSet,
    row_idx: usize,
    col_idx: usize,
    out_slice: *mut MojoSlice,
) -> i32 {
    catch_ffi(|| {
        if out_slice.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `rows` is null or a live regional `SqlRowSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlRowSet>(rows.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(row) = set.row(row_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        match row_get_text(row, col_idx) {
            Ok(slice) => {
                // SAFETY: caller supplied writable `out_slice`.
                unsafe { out_slice.write(slice) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Borrow zero-copy `BLOB` slice directly from `SqlRowSet`'s `PreparedTursoRowsPool` slab.
///
/// # Safety
/// `rows` and `out_slice` must be valid non-null pointers; borrowed slice is valid while `rows` is live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_rows_get_blob(
    rows: *const SqlRowSet,
    row_idx: usize,
    col_idx: usize,
    out_slice: *mut MojoSlice,
) -> i32 {
    catch_ffi(|| {
        if out_slice.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `rows` is null or a live regional `SqlRowSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlRowSet>(rows.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(row) = set.row(row_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        match row_get_blob(row, col_idx) {
            Ok(slice) => {
                // SAFETY: caller supplied writable `out_slice`.
                unsafe { out_slice.write(slice) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Destroy a `SqlRowSet`, returning its output slot and every `PreparedTursoRowsPool` cell immediately.
///
/// # Safety
/// `rows` must be null or a unique pointer returned from `query_rows`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_rows_destroy(rows: *mut SqlRowSet) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `SqlRowSet`.
        drop(unsafe { regional_from_raw::<SqlRowSet>(rows.cast()) });
        Ok(())
    });
}

// --- Zero-copy borrowed accessors on `SqlBatchResultSet` (`batch_with_results`) ---

/// Number of items (`QueryResult` or `TursoRow`) retained in `results`.
///
/// # Safety
/// `results` must be null or a valid live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_batch_results_len(results: *const SqlBatchResultSet) -> usize {
    catch_ffi(|| {
        // SAFETY: caller guarantees `results` is null or a live regional `SqlBatchResultSet`.
        Ok(
            unsafe { regional_as_ref::<SqlBatchResultSet>(results.cast()) }
                .map_or(0, SqlBatchResultSet::len),
        )
    })
    .unwrap_or(0)
}

/// Inspect item `item_idx` metadata: statement index, whether it is a row (`1`) or a
/// `QueryResult` (`0`), and its `rows_affected` + `last_insert_rowid` when `is_row == 0`.
///
/// # Safety
/// `results` and all non-null out pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_batch_results_item_info(
    results: *const SqlBatchResultSet,
    item_idx: usize,
    out_statement_idx: *mut usize,
    out_is_row: *mut u8,
    out_rows_affected: *mut u64,
    out_last_insert_rowid: *mut i64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `results` is null or a live regional `SqlBatchResultSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlBatchResultSet>(results.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(entry) = set.item(item_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        if !out_statement_idx.is_null() {
            // SAFETY: caller supplied writable `out_statement_idx`.
            unsafe { out_statement_idx.write(entry.statement_index) };
        }
        match &entry.value {
            effect_sql::sqlx::Either::Left(qr) => {
                if !out_is_row.is_null() {
                    // SAFETY: caller supplied writable `out_is_row`.
                    unsafe { out_is_row.write(0) };
                }
                if !out_rows_affected.is_null() {
                    // SAFETY: caller supplied writable `out_rows_affected`.
                    unsafe { out_rows_affected.write(qr.rows_affected()) };
                }
                if !out_last_insert_rowid.is_null() {
                    // SAFETY: caller supplied writable `out_last_insert_rowid`.
                    unsafe { out_last_insert_rowid.write(qr.last_insert_rowid()) };
                }
            }
            effect_sql::sqlx::Either::Right(_row) => {
                if !out_is_row.is_null() {
                    // SAFETY: caller supplied writable `out_is_row`.
                    unsafe { out_is_row.write(1) };
                }
                if !out_rows_affected.is_null() {
                    // SAFETY: caller supplied writable `out_rows_affected`.
                    unsafe { out_rows_affected.write(0) };
                }
                if !out_last_insert_rowid.is_null() {
                    // SAFETY: caller supplied writable `out_last_insert_rowid`.
                    unsafe { out_last_insert_rowid.write(0) };
                }
            }
        }
        Ok(SqlStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Number of columns on row item `item_idx` in `SqlBatchResultSet` (`0` if absent or non-row).
///
/// # Safety
/// `results` must be null or a valid live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_batch_results_row_column_count(
    results: *const SqlBatchResultSet,
    item_idx: usize,
) -> usize {
    catch_ffi(|| {
        // SAFETY: caller guarantees `results` is null or a live regional `SqlBatchResultSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlBatchResultSet>(results.cast()) }) else {
            return Ok(0);
        };
        Ok(set.row(item_idx).map_or(0, row_column_count))
    })
    .unwrap_or(0)
}

/// Borrow zero-copy UTF-8 column name from row item `item_idx` in `SqlBatchResultSet`.
///
/// # Safety
/// `results` and `out_slice` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_batch_results_row_column_name(
    results: *const SqlBatchResultSet,
    item_idx: usize,
    col_idx: usize,
    out_slice: *mut MojoSlice,
) -> i32 {
    catch_ffi(|| {
        if out_slice.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `results` is null or a live regional `SqlBatchResultSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlBatchResultSet>(results.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(row) = set.row(item_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        match row_column_name(row, col_idx) {
            Ok(slice) => {
                // SAFETY: caller supplied writable `out_slice`.
                unsafe { out_slice.write(slice) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Look up column ordinal by UTF-8 name on row item `item_idx` in `SqlBatchResultSet`.
///
/// # Safety
/// `results`, `name`, and `out_col_idx` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_batch_results_row_column_index(
    results: *const SqlBatchResultSet,
    item_idx: usize,
    name: *const MojoSlice,
    out_col_idx: *mut usize,
) -> i32 {
    catch_ffi(|| {
        if name.is_null() || out_col_idx.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `results` is null or a live regional `SqlBatchResultSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlBatchResultSet>(results.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        // SAFETY: validated non-null `name`.
        let name_slice = unsafe { *name };
        let Some(row) = set.row(item_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        // SAFETY: caller guarantees `name_slice` bytes are readable.
        let Some(bytes) = (unsafe { name_slice.as_bytes() }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Ok(name_str) = core::str::from_utf8(bytes) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        match row_column_index(row, name_str) {
            Ok(idx) => {
                // SAFETY: caller supplied writable `out_col_idx`.
                unsafe { out_col_idx.write(idx) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Check whether cell `(item_idx, col_idx)` is SQL `NULL` on a `SqlBatchResultSet` row item.
///
/// # Safety
/// `results` and `out_is_null` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_batch_results_row_is_null(
    results: *const SqlBatchResultSet,
    item_idx: usize,
    col_idx: usize,
    out_is_null: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if out_is_null.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `results` is null or a live regional `SqlBatchResultSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlBatchResultSet>(results.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(row) = set.row(item_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        match row_is_null(row, col_idx) {
            Ok(v) => {
                // SAFETY: caller supplied writable `out_is_null`.
                unsafe { out_is_null.write(u8::from(v)) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Read `i64` cell `(item_idx, col_idx)` from a `SqlBatchResultSet` row item.
///
/// # Safety
/// `results` and `out_val` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_batch_results_row_get_i64(
    results: *const SqlBatchResultSet,
    item_idx: usize,
    col_idx: usize,
    out_val: *mut i64,
) -> i32 {
    catch_ffi(|| {
        if out_val.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `results` is null or a live regional `SqlBatchResultSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlBatchResultSet>(results.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(row) = set.row(item_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        match row_get_i64(row, col_idx) {
            Ok(v) => {
                // SAFETY: caller supplied writable `out_val`.
                unsafe { out_val.write(v) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Read `f64` cell `(item_idx, col_idx)` from a `SqlBatchResultSet` row item.
///
/// # Safety
/// `results` and `out_val` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_batch_results_row_get_f64(
    results: *const SqlBatchResultSet,
    item_idx: usize,
    col_idx: usize,
    out_val: *mut f64,
) -> i32 {
    catch_ffi(|| {
        if out_val.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `results` is null or a live regional `SqlBatchResultSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlBatchResultSet>(results.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(row) = set.row(item_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        match row_get_f64(row, col_idx) {
            Ok(v) => {
                // SAFETY: caller supplied writable `out_val`.
                unsafe { out_val.write(v) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Borrow zero-copy UTF-8 `TEXT` slice from `(item_idx, col_idx)` in `SqlBatchResultSet`.
///
/// # Safety
/// `results` and `out_slice` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_batch_results_row_get_text(
    results: *const SqlBatchResultSet,
    item_idx: usize,
    col_idx: usize,
    out_slice: *mut MojoSlice,
) -> i32 {
    catch_ffi(|| {
        if out_slice.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `results` is null or a live regional `SqlBatchResultSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlBatchResultSet>(results.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(row) = set.row(item_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        match row_get_text(row, col_idx) {
            Ok(slice) => {
                // SAFETY: caller supplied writable `out_slice`.
                unsafe { out_slice.write(slice) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Borrow zero-copy `BLOB` slice from `(item_idx, col_idx)` in `SqlBatchResultSet`.
///
/// # Safety
/// `results` and `out_slice` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_batch_results_row_get_blob(
    results: *const SqlBatchResultSet,
    item_idx: usize,
    col_idx: usize,
    out_slice: *mut MojoSlice,
) -> i32 {
    catch_ffi(|| {
        if out_slice.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `results` is null or a live regional `SqlBatchResultSet`.
        let Some(set) = (unsafe { regional_as_ref::<SqlBatchResultSet>(results.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(row) = set.row(item_idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        match row_get_blob(row, col_idx) {
            Ok(slice) => {
                // SAFETY: caller supplied writable `out_slice`.
                unsafe { out_slice.write(slice) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Destroy a `SqlBatchResultSet`, returning its regional slot and all row cells immediately.
///
/// # Safety
/// `results` must be null or a unique pointer returned from `batch_results_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_batch_results_destroy(results: *mut SqlBatchResultSet) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `SqlBatchResultSet`.
        drop(unsafe { regional_from_raw::<SqlBatchResultSet>(results.cast()) });
        Ok(())
    });
}

// --- Zero-copy borrowed accessors on `SqlCursorHandle`'s single active row ---

/// Number of columns in the cursor's currently loaded row.
///
/// # Safety
/// `cursor` must be null or a valid live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_cursor_row_column_count(
    cursor: *const SqlCursorHandle,
) -> usize {
    catch_ffi(|| {
        // SAFETY: caller guarantees `cursor` is null or a live regional `SqlCursorHandle`.
        let Some(cursor_ref) = (unsafe { regional_as_ref::<SqlCursorHandle>(cursor.cast()) })
        else {
            return Ok(0);
        };
        Ok(cursor_ref
            .with_current_row(|r| Ok(row_column_count(r)))
            .unwrap_or(0))
    })
    .unwrap_or(0)
}

/// Borrow zero-copy UTF-8 column name from the cursor's currently loaded row.
///
/// # Safety
/// `cursor` and `out_slice` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_cursor_row_column_name(
    cursor: *const SqlCursorHandle,
    col_idx: usize,
    out_slice: *mut MojoSlice,
) -> i32 {
    catch_ffi(|| {
        if out_slice.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `cursor` is null or a live regional `SqlCursorHandle`.
        let Some(cursor_ref) = (unsafe { regional_as_ref::<SqlCursorHandle>(cursor.cast()) })
        else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        match cursor_ref.with_current_row(|r| row_column_name(r, col_idx)) {
            Ok(slice) => {
                // SAFETY: caller supplied writable `out_slice`.
                unsafe { out_slice.write(slice) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Look up column ordinal by UTF-8 name on the cursor's currently loaded row.
///
/// # Safety
/// `cursor`, `name`, and `out_col_idx` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_cursor_row_column_index(
    cursor: *const SqlCursorHandle,
    name: *const MojoSlice,
    out_col_idx: *mut usize,
) -> i32 {
    catch_ffi(|| {
        if name.is_null() || out_col_idx.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `cursor` is null or a live regional `SqlCursorHandle`.
        let Some(cursor_ref) = (unsafe { regional_as_ref::<SqlCursorHandle>(cursor.cast()) })
        else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        // SAFETY: validated non-null `name`.
        let name_slice = unsafe { *name };
        // SAFETY: caller guarantees `name_slice` bytes are readable.
        let Some(bytes) = (unsafe { name_slice.as_bytes() }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Ok(name_str) = core::str::from_utf8(bytes) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        match cursor_ref.with_current_row(|r| row_column_index(r, name_str)) {
            Ok(idx) => {
                // SAFETY: caller supplied writable `out_col_idx`.
                unsafe { out_col_idx.write(idx) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Check whether column `col_idx` is NULL on the cursor's current row.
///
/// # Safety
/// `cursor` and `out_is_null` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_cursor_row_is_null(
    cursor: *const SqlCursorHandle,
    col_idx: usize,
    out_is_null: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if out_is_null.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `cursor` is null or a live regional `SqlCursorHandle`.
        let Some(cursor_ref) = (unsafe { regional_as_ref::<SqlCursorHandle>(cursor.cast()) })
        else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        match cursor_ref.with_current_row(|r| row_is_null(r, col_idx)) {
            Ok(v) => {
                // SAFETY: caller supplied writable `out_is_null`.
                unsafe { out_is_null.write(u8::from(v)) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Read `i64` from column `col_idx` on the cursor's current row.
///
/// # Safety
/// `cursor` and `out_val` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_cursor_row_get_i64(
    cursor: *const SqlCursorHandle,
    col_idx: usize,
    out_val: *mut i64,
) -> i32 {
    catch_ffi(|| {
        if out_val.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `cursor` is null or a live regional `SqlCursorHandle`.
        let Some(cursor_ref) = (unsafe { regional_as_ref::<SqlCursorHandle>(cursor.cast()) })
        else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        match cursor_ref.with_current_row(|r| row_get_i64(r, col_idx)) {
            Ok(v) => {
                // SAFETY: caller supplied writable `out_val`.
                unsafe { out_val.write(v) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Read `f64` from column `col_idx` on the cursor's current row.
///
/// # Safety
/// `cursor` and `out_val` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_cursor_row_get_f64(
    cursor: *const SqlCursorHandle,
    col_idx: usize,
    out_val: *mut f64,
) -> i32 {
    catch_ffi(|| {
        if out_val.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `cursor` is null or a live regional `SqlCursorHandle`.
        let Some(cursor_ref) = (unsafe { regional_as_ref::<SqlCursorHandle>(cursor.cast()) })
        else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        match cursor_ref.with_current_row(|r| row_get_f64(r, col_idx)) {
            Ok(v) => {
                // SAFETY: caller supplied writable `out_val`.
                unsafe { out_val.write(v) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Borrow zero-copy UTF-8 `TEXT` slice from column `col_idx` on the cursor's current row.
///
/// # Safety
/// `cursor` and `out_slice` must be valid non-null pointers; slice valid until next cursor advance/close.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_cursor_row_get_text(
    cursor: *const SqlCursorHandle,
    col_idx: usize,
    out_slice: *mut MojoSlice,
) -> i32 {
    catch_ffi(|| {
        if out_slice.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `cursor` is null or a live regional `SqlCursorHandle`.
        let Some(cursor_ref) = (unsafe { regional_as_ref::<SqlCursorHandle>(cursor.cast()) })
        else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        match cursor_ref.with_current_row(|r| row_get_text(r, col_idx)) {
            Ok(slice) => {
                // SAFETY: caller supplied writable `out_slice`.
                unsafe { out_slice.write(slice) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Borrow zero-copy `BLOB` slice from column `col_idx` on the cursor's current row.
///
/// # Safety
/// `cursor` and `out_slice` must be valid non-null pointers; slice valid until next cursor advance/close.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_cursor_row_get_blob(
    cursor: *const SqlCursorHandle,
    col_idx: usize,
    out_slice: *mut MojoSlice,
) -> i32 {
    catch_ffi(|| {
        if out_slice.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `cursor` is null or a live regional `SqlCursorHandle`.
        let Some(cursor_ref) = (unsafe { regional_as_ref::<SqlCursorHandle>(cursor.cast()) })
        else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        match cursor_ref.with_current_row(|r| row_get_blob(r, col_idx)) {
            Ok(slice) => {
                // SAFETY: caller supplied writable `out_slice`.
                unsafe { out_slice.write(slice) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

// ---------------------------------------------------------------------------
// 9. `SqlMigrator` (`_sqlx_migrations`, checksums, up/down, interactive dirty recovery & verifier)
// ---------------------------------------------------------------------------

/// Create a validated `SqlMigratorHandle` over untouched `MigrationCatalog` + `SqlMigrator`.
///
/// Optionally enables in-process exclusive `MaintenanceProvider` for `no_tx` migrations.
/// Rejects synchronized replicas with `SqlStatus::ReplicaNotAuthoritative`.
///
/// # Safety
/// `client` must be valid; `journal_name` may be null/empty (uses `_sqlx_migrations`);
/// `entries` must be valid for `entry_count` items when `entry_count > 0`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_migrator_create_with_options(
    client: *const SqlBridgeClient,
    journal_name: *const MojoSlice,
    entries: *const SqlMigrationEntry,
    entry_count: usize,
    allow_local_maintenance: u8,
    out_status: *mut i32,
) -> *mut SqlMigratorHandle {
    catch_ffi(|| {
        if entry_count > 0 && entries.is_null() {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(client_ref.inner());
        let journal = if journal_name.is_null() {
            ""
        } else {
            // SAFETY: caller guarantees `journal_name` is readable.
            let slice = unsafe { *journal_name };
            let Some(bytes) = (unsafe { slice.as_bytes() }) else {
                write_status_out(out_status, SqlStatus::Invalid);
                return Ok(core::ptr::null_mut());
            };
            let Ok(s) = core::str::from_utf8(bytes) else {
                write_status_out(out_status, SqlStatus::Invalid);
                return Ok(core::ptr::null_mut());
            };
            s
        };
        let entry_slice = if entry_count == 0 {
            &[]
        } else {
            // SAFETY: caller guarantees `entries` holds `entry_count` valid items.
            unsafe { core::slice::from_raw_parts(entries, entry_count) }
        };
        match SqlMigratorHandle::create(
            Arc::clone(&inner),
            journal,
            entry_slice,
            allow_local_maintenance != 0,
        ) {
            Ok(mig) => match inner.into_regional(mig, REGION_SQL_META) {
                Ok(raw) => {
                    write_status_out(out_status, SqlStatus::Ok);
                    Ok(raw)
                }
                Err(st) => {
                    write_status_out(out_status, st);
                    Ok(core::ptr::null_mut())
                }
            },
            Err(meta) => {
                write_status_out(out_status, meta.status);
                Ok(core::ptr::null_mut())
            }
        }
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Create a validated `SqlMigratorHandle` with `allow_local_maintenance = false`.
///
/// # Safety
/// `client` must be valid; `journal_name` may be null/empty; `entries` valid for `entry_count`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_migrator_create(
    client: *const SqlBridgeClient,
    journal_name: *const MojoSlice,
    entries: *const SqlMigrationEntry,
    entry_count: usize,
    out_status: *mut i32,
) -> *mut SqlMigratorHandle {
    // SAFETY: delegates directly to `effect_sql_migrator_create_with_options`.
    unsafe {
        effect_sql_migrator_create_with_options(
            client,
            journal_name,
            entries,
            entry_count,
            0,
            out_status,
        )
    }
}

/// Start non-blocking `SqlMigrator::initialize_effect()` (idempotently creates migration journal).
///
/// # Safety
/// `migrator` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_migrator_initialize_start(
    migrator: *const SqlMigratorHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `migrator` is null or a live regional `SqlMigratorHandle`.
        let Some(m) = (unsafe { regional_as_ref::<SqlMigratorHandle>(migrator.cast()) }) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&m.client);
        let storage = match inner.construction() {
            Ok(storage) => storage,
            Err(mem) => {
                write_status_out(out_status, SqlStatus::from_memory(mem));
                return Ok(core::ptr::null_mut());
            }
        };
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Migration,
                migrator_initialize_effect(&m.migrator, &storage),
                count_none,
            ),
            map: |()| SqlOpOutcome::ok(),
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Start non-blocking `SqlMigrator::plan_up_effect()`; returns regional `SqlVersionList` handle.
///
/// # Safety
/// `migrator` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_migrator_plan_up_start(
    migrator: *const SqlMigratorHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `migrator` is null or a live regional `SqlMigratorHandle`.
        let Some(m) = (unsafe { regional_as_ref::<SqlMigratorHandle>(migrator.cast()) }) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&m.client);
        let storage = match inner.construction() {
            Ok(storage) => storage,
            Err(mem) => {
                write_status_out(out_status, SqlStatus::from_memory(mem));
                return Ok(core::ptr::null_mut());
            }
        };
        let place_inner = Arc::clone(&inner);
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Migration,
                migrator_plan_up_effect(&m.migrator, &storage),
                |versions: &Vec<i64>| Some(versions.len() as u64),
            ),
            map: move |versions| {
                let len = versions.len() as u64;
                let list = SqlVersionList::new(versions, Arc::clone(&place_inner));
                match place_inner.into_regional(list, REGION_SQL_META) {
                    Ok(raw) => {
                        let mut out = SqlOpOutcome::ok();
                        out.u64_val = len;
                        out.handle = raw.cast::<c_void>();
                        out
                    }
                    Err(st) => SqlOpOutcome::from_status(st),
                }
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            Some(drop_version_list),
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Number of versions in `SqlVersionList`.
///
/// # Safety
/// `list` must be null or a live pointer from `effect_sql_migrator_plan_up_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_version_list_len(list: *const SqlVersionList) -> usize {
    catch_ffi(|| {
        // SAFETY: caller guarantees `list` is null or a live regional `SqlVersionList`.
        Ok(unsafe { regional_as_ref::<SqlVersionList>(list.cast()) }.map_or(0, SqlVersionList::len))
    })
    .unwrap_or(0)
}

/// Read version at ordinal `idx` in `SqlVersionList`.
///
/// # Safety
/// `list` and `out_version` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_version_list_get(
    list: *const SqlVersionList,
    idx: usize,
    out_version: *mut i64,
) -> i32 {
    catch_ffi(|| {
        if out_version.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `list` is null or a live regional `SqlVersionList`.
        let Some(l) = (unsafe { regional_as_ref::<SqlVersionList>(list.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(v) = l.version_at(idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        // SAFETY: caller supplied writable `out_version`.
        unsafe { out_version.write(v) };
        Ok(SqlStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Destroy a `SqlVersionList`.
///
/// # Safety
/// `list` must be null or a unique pointer returned by `effect_sql_migrator_plan_up_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_version_list_destroy(list: *mut SqlVersionList) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `SqlVersionList`.
        drop(unsafe { regional_from_raw::<SqlVersionList>(list.cast()) });
        Ok(())
    });
}

/// Start non-blocking `SqlMigrator::up_effect()` on regional `RunFrames`; returns applied count in `outcome.u64_val`.
///
/// # Safety
/// `migrator` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_migrator_up_start(
    migrator: *const SqlMigratorHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `migrator` is null or a live regional `SqlMigratorHandle`.
        let Some(m) = (unsafe { regional_as_ref::<SqlMigratorHandle>(migrator.cast()) }) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&m.client);
        let storage = match inner.construction() {
            Ok(storage) => storage,
            Err(mem) => {
                write_status_out(out_status, SqlStatus::from_memory(mem));
                return Ok(core::ptr::null_mut());
            }
        };
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Migration,
                migrator_up_effect(&m.migrator, &storage),
                |count: &usize| Some(*count as u64),
            ),
            map: |count| {
                let mut out = SqlOpOutcome::ok();
                out.u64_val = count as u64;
                out
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Start non-blocking `SqlMigrator::plan_down_effect(count)` returning a linear `SqlDownPlanHandle`
/// that callers can inspect before linearly passing it to `effect_sql_migrator_down_plan_start`.
///
/// # Safety
/// `migrator` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_migrator_plan_down_start(
    migrator: *const SqlMigratorHandle,
    count: usize,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `migrator` is null or a live regional `SqlMigratorHandle`.
        let Some(m) = (unsafe { regional_as_ref::<SqlMigratorHandle>(migrator.cast()) }) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&m.client);
        let storage = match inner.construction() {
            Ok(storage) => storage,
            Err(mem) => {
                write_status_out(out_status, SqlStatus::from_memory(mem));
                return Ok(core::ptr::null_mut());
            }
        };
        let place_inner = Arc::clone(&inner);
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Migration,
                migrator_plan_down_effect(&m.migrator, &storage, count),
                |plan: &effect_sql::DownPlan| Some(plan.count() as u64),
            ),
            map: move |plan| {
                let len = plan.count() as u64;
                let handle = SqlDownPlanHandle::new(plan, Arc::clone(&place_inner));
                match place_inner.into_regional(handle, REGION_SQL_META) {
                    Ok(raw) => {
                        let mut out = SqlOpOutcome::ok();
                        out.u64_val = len;
                        out.handle = raw.cast::<c_void>();
                        out
                    }
                    Err(st) => SqlOpOutcome::from_status(st),
                }
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            Some(drop_down_plan),
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Number of rollback steps scheduled inside `SqlDownPlanHandle`.
///
/// # Safety
/// `plan` must be null or a live pointer from `effect_sql_migrator_plan_down_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_down_plan_len(plan: *const SqlDownPlanHandle) -> usize {
    catch_ffi(|| {
        // SAFETY: caller guarantees `plan` is null or a live regional `SqlDownPlanHandle`.
        Ok(
            unsafe { regional_as_ref::<SqlDownPlanHandle>(plan.cast()) }
                .map_or(0, SqlDownPlanHandle::len),
        )
    })
    .unwrap_or(0)
}

/// Read version at rollback ordinal `idx` in `SqlDownPlanHandle`.
///
/// # Safety
/// `plan` and `out_version` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_down_plan_version_at(
    plan: *const SqlDownPlanHandle,
    idx: usize,
    out_version: *mut i64,
) -> i32 {
    catch_ffi(|| {
        if out_version.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `plan` is null or a live regional `SqlDownPlanHandle`.
        let Some(p) = (unsafe { regional_as_ref::<SqlDownPlanHandle>(plan.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let Some(v) = p.version_at(idx) else {
            return Ok(SqlStatus::RowAbsent.as_i32());
        };
        // SAFETY: caller supplied writable `out_version`.
        unsafe { out_version.write(v) };
        Ok(SqlStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Destroy an unexecuted `SqlDownPlanHandle` (reclaiming its regional allocation).
///
/// # Safety
/// `plan` must be null or a unique unconsumed pointer from `effect_sql_migrator_plan_down_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_down_plan_destroy(plan: *mut SqlDownPlanHandle) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `SqlDownPlanHandle`.
        drop(unsafe { regional_from_raw::<SqlDownPlanHandle>(plan.cast()) });
        Ok(())
    });
}

/// Execute a preflighted `SqlDownPlanHandle` linearly (consumes `plan` unconditionally —
/// caller MUST NOT call `effect_sql_down_plan_destroy` after passing `plan` here).
///
/// # Safety
/// `migrator` must be valid; `plan` must be a unique live pointer from `plan_down_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_migrator_down_plan_start(
    migrator: *const SqlMigratorHandle,
    plan: *mut SqlDownPlanHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of `plan` to this consuming call.
        let owned_plan = unsafe { regional_from_raw::<SqlDownPlanHandle>(plan.cast()) };
        let Some(plan_box) = owned_plan else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        // SAFETY: caller guarantees `migrator` is null or a live regional `SqlMigratorHandle`.
        let Some(m) = (unsafe { regional_as_ref::<SqlMigratorHandle>(migrator.cast()) }) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&m.client);
        let storage = match inner.construction() {
            Ok(storage) => storage,
            Err(mem) => {
                write_status_out(out_status, SqlStatus::from_memory(mem));
                return Ok(core::ptr::null_mut());
            }
        };
        let raw_plan = plan_box.into_plan();
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Migration,
                migrator_down_with_plan_effect(&m.migrator, &storage, raw_plan),
                |reverted: &usize| Some(*reverted as u64),
            ),
            map: |reverted| {
                let mut out = SqlOpOutcome::ok();
                out.u64_val = reverted as u64;
                out
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Start non-blocking `SqlMigrator::plan_down_effect(count)` + `down_effect(plan)` on regional `RunFrames`.
///
/// # Safety
/// `migrator` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_migrator_down_start(
    migrator: *const SqlMigratorHandle,
    count: usize,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `migrator` is null or a live regional `SqlMigratorHandle`.
        let Some(m) = (unsafe { regional_as_ref::<SqlMigratorHandle>(migrator.cast()) }) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&m.client);
        let storage = match inner.construction() {
            Ok(storage) => storage,
            Err(mem) => {
                write_status_out(out_status, SqlStatus::from_memory(mem));
                return Ok(core::ptr::null_mut());
            }
        };
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Migration,
                migrator_down_effect(&m.migrator, &storage, count),
                |reverted: &usize| Some(*reverted as u64),
            ),
            map: |reverted| {
                let mut out = SqlOpOutcome::ok();
                out.u64_val = reverted as u64;
                out
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Start non-blocking `SqlMigrator::inspect_dirty_effect()` returning a regional `SqlDirtyMigrationHandle`.
///
/// # Safety
/// `migrator` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_migrator_inspect_dirty_start(
    migrator: *const SqlMigratorHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `migrator` is null or a live regional `SqlMigratorHandle`.
        let Some(m) = (unsafe { regional_as_ref::<SqlMigratorHandle>(migrator.cast()) }) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&m.client);
        let storage = match inner.construction() {
            Ok(storage) => storage,
            Err(mem) => {
                write_status_out(out_status, SqlStatus::from_memory(mem));
                return Ok(core::ptr::null_mut());
            }
        };
        let place_inner = Arc::clone(&inner);
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Migration,
                migrator_inspect_dirty_effect(&m.migrator, &storage),
                count_none,
            ),
            map: move |info| {
                let present = info.present;
                let handle = SqlDirtyMigrationHandle::new(info, Arc::clone(&place_inner));
                match place_inner.into_regional(handle, REGION_SQL_META) {
                    Ok(raw) => {
                        let mut out = SqlOpOutcome::ok();
                        out.bool_val = present;
                        out.handle = raw.cast::<c_void>();
                        out
                    }
                    Err(st) => SqlOpOutcome::from_status(st),
                }
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            Some(drop_dirty_handle),
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Copy `SqlDirtyMigrationInfo` out of a live `SqlDirtyMigrationHandle`.
///
/// # Safety
/// `handle` and `out_info` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_dirty_handle_read(
    handle: *const SqlDirtyMigrationHandle,
    out_info: *mut SqlDirtyMigrationInfo,
) -> i32 {
    catch_ffi(|| {
        if out_info.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `handle` is null or a live regional `SqlDirtyMigrationHandle`.
        let Some(h) = (unsafe { regional_as_ref::<SqlDirtyMigrationHandle>(handle.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        // SAFETY: caller supplied writable `out_info`.
        unsafe { out_info.write(h.info) };
        Ok(SqlStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Destroy a `SqlDirtyMigrationHandle`.
///
/// # Safety
/// `handle` must be null or a unique pointer returned by `effect_sql_migrator_inspect_dirty_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_dirty_handle_destroy(handle: *mut SqlDirtyMigrationHandle) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `SqlDirtyMigrationHandle`.
        drop(unsafe { regional_from_raw::<SqlDirtyMigrationHandle>(handle.cast()) });
        Ok(())
    });
}

/// Inspect dirty migration state synchronously via `SqlMigrator::inspect_dirty_effect()` on `SharedTokioHandle`.
///
/// # Safety
/// `migrator` and `out_info` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_migrator_inspect_dirty_blocking(
    migrator: *const SqlMigratorHandle,
    out_info: *mut SqlDirtyMigrationInfo,
) -> i32 {
    catch_ffi(|| {
        if out_info.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `migrator` is null or a live regional `SqlMigratorHandle`.
        let Some(mig_ref) = (unsafe { regional_as_ref::<SqlMigratorHandle>(migrator.cast()) })
        else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let inner = Arc::clone(&mig_ref.client);
        let storage = match inner.construction() {
            Ok(storage) => storage,
            Err(mem) => return Ok(SqlStatus::from_memory(mem).as_i32()),
        };
        let res = inner
            .run_sql_effect_blocking(migrator_inspect_dirty_effect(&mig_ref.migrator, &storage));
        match res {
            Ok(info) => {
                // SAFETY: caller supplied writable `out_info`.
                unsafe { out_info.write(info) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(err) => Ok(SqlStatus::classify_sql_error(&err).status.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Start non-blocking `SqlMigrator::recover_effect()` with explicit operator decision code.
///
/// # Safety
/// `migrator` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_migrator_recover_start(
    migrator: *const SqlMigratorHandle,
    decision_code: u8,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `migrator` is null or a live regional `SqlMigratorHandle`.
        let Some(m) = (unsafe { regional_as_ref::<SqlMigratorHandle>(migrator.cast()) }) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&m.client);
        let storage = match inner.construction() {
            Ok(storage) => storage,
            Err(mem) => {
                write_status_out(out_status, SqlStatus::from_memory(mem));
                return Ok(core::ptr::null_mut());
            }
        };
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Migration,
                migrator_recover_effect(&m.migrator, &storage, decision_code),
                count_none,
            ),
            map: |()| SqlOpOutcome::ok(),
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Begin an interactive locked-transaction migration recovery session.
///
/// Allows Mojo to inspect `DirtyMigration` and run async SQL queries on the live exclusive
/// recovery `SqlTransaction` before settling with `effect_sql_recovery_settle_start`.
///
/// # Safety
/// `migrator` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_migrator_recover_begin_start(
    migrator: *const SqlMigratorHandle,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `migrator` is null or a live regional `SqlMigratorHandle`.
        let Some(m) = (unsafe { regional_as_ref::<SqlMigratorHandle>(migrator.cast()) }) else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&m.client);
        let mig_clone = m.migrator.clone();
        let begin_inner = Arc::clone(&inner);
        let place_inner = Arc::clone(&inner);
        let begin_eff: Effect<SqlRecoverySessionHandle, SqlError, SqlEffectEnv> =
            effect_try_future! {
                once;
                body: move |_cancel| async move {
                    begin_recovery_session(mig_clone, begin_inner).await
                },
            };
        let program = effect_map! {
            program: begin_eff,
            map: move |session| match place_inner.into_regional(session, REGION_SQL_META) {
                Ok(raw) => {
                    let mut out = SqlOpOutcome::ok();
                    out.bool_val = 1;
                    out.handle = raw.cast::<c_void>();
                    out
                }
                Err(st) => SqlOpOutcome::from_status(st),
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            Some(drop_recovery_session),
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Read the locked `SqlDirtyMigrationInfo` from an active `SqlRecoverySessionHandle`.
///
/// # Safety
/// `session` and `out_info` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_recovery_dirty_info(
    session: *const SqlRecoverySessionHandle,
    out_info: *mut SqlDirtyMigrationInfo,
) -> i32 {
    catch_ffi(|| {
        if out_info.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `session` is null or a live regional `SqlRecoverySessionHandle`.
        let Some(s) = (unsafe { regional_as_ref::<SqlRecoverySessionHandle>(session.cast()) })
        else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        // SAFETY: caller supplied writable `out_info`.
        unsafe { out_info.write(s.dirty) };
        Ok(SqlStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Execute a parameterized query against the locked exclusive migration recovery transaction.
///
/// # Safety
/// `session` and `sql` must be valid non-null pointers; `params` valid for `param_count`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_recovery_query_rows_start(
    session: *const SqlRecoverySessionHandle,
    sql: *const MojoSlice,
    params: *const SqlParam,
    param_count: usize,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `session` is null or a live regional `SqlRecoverySessionHandle`.
        let Some(s) = (unsafe { regional_as_ref::<SqlRecoverySessionHandle>(session.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&s.client);
        // SAFETY: validated caller pointers.
        let (sql_str, param_slice) = match unsafe { parse_sql_and_params(sql, params, param_count) }
        {
            Ok(pair) => pair,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let prepared = match inner.prepare_statement(sql_str, param_slice) {
            Ok(p) => p,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let place_inner = Arc::clone(&inner);
        let program = effect_map! {
            program: s.query_rows_effect(prepared),
            map: move |row_set| {
                let len = row_set.len() as u64;
                match place_inner.into_regional(row_set, REGION_SQL_ROWS) {
                    Ok(raw) => {
                        let mut out = SqlOpOutcome::ok();
                        out.u64_val = len;
                        out.handle = raw.cast::<c_void>();
                        out
                    }
                    Err(st) => SqlOpOutcome::from_status(st),
                }
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            Some(drop_row_set),
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Execute a parameterized `scalar_i64` query against the locked exclusive migration recovery transaction.
///
/// # Safety
/// `session` and `sql` must be valid non-null pointers; `params` valid for `param_count`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_recovery_scalar_i64_start(
    session: *const SqlRecoverySessionHandle,
    sql: *const MojoSlice,
    params: *const SqlParam,
    param_count: usize,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `session` is null or a live regional `SqlRecoverySessionHandle`.
        let Some(s) = (unsafe { regional_as_ref::<SqlRecoverySessionHandle>(session.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&s.client);
        // SAFETY: validated caller pointers.
        let (sql_str, param_slice) = match unsafe { parse_sql_and_params(sql, params, param_count) }
        {
            Ok(pair) => pair,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let prepared = match inner.prepare_statement(sql_str, param_slice) {
            Ok(p) => p,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let program = effect_map! {
            program: s.scalar_i64_effect(prepared),
            map: |val| {
                let mut out = SqlOpOutcome::ok();
                out.i64_val = val;
                out
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Execute a parameterized DML/DDL statement against the locked exclusive migration recovery transaction.
///
/// # Safety
/// `session` and `sql` must be valid non-null pointers; `params` valid for `param_count`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_recovery_execute_start(
    session: *const SqlRecoverySessionHandle,
    sql: *const MojoSlice,
    params: *const SqlParam,
    param_count: usize,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `session` is null or a live regional `SqlRecoverySessionHandle`.
        let Some(s) = (unsafe { regional_as_ref::<SqlRecoverySessionHandle>(session.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&s.client);
        // SAFETY: validated caller pointers.
        let (sql_str, param_slice) = match unsafe { parse_sql_and_params(sql, params, param_count) }
        {
            Ok(pair) => pair,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let prepared = match inner.prepare_statement(sql_str, param_slice) {
            Ok(p) => p,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let program = effect_map! {
            program: s.execute_effect(prepared),
            map: |affected| {
                let mut out = SqlOpOutcome::ok();
                out.u64_val = affected;
                out
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Settle and linearly consume a `SqlRecoverySessionHandle`.
///
/// Accepts `SQL_RECOVERY_STEP_APPLIED`, `SQL_RECOVERY_STEP_NOT_APPLIED`, or `SQL_RECOVERY_ABORT`.
/// Caller MUST NOT call `effect_sql_recovery_destroy` after passing `session` here.
///
/// # Safety
/// `session` must be a unique live pointer from `effect_sql_migrator_recover_begin_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_recovery_settle_start(
    session: *mut SqlRecoverySessionHandle,
    decision_code: u8,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of `session` to this consuming settle call.
        let owned = unsafe { regional_from_raw::<SqlRecoverySessionHandle>(session.cast()) };
        let Some(handle) = owned else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(&handle.client);
        let program = effect_map! {
            program: inner.maybe_observe(
                SqlOperation::Migration,
                handle.settle_effect(decision_code),
                count_none,
            ),
            map: |()| SqlOpOutcome::ok(),
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            None,
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Destroy an unsettled `SqlRecoverySessionHandle` (implicitly rolling back its locked transaction).
///
/// # Safety
/// `session` must be null or a unique unconsumed pointer from `effect_sql_migrator_recover_begin_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_recovery_destroy(session: *mut SqlRecoverySessionHandle) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `SqlRecoverySessionHandle`.
        drop(unsafe { regional_from_raw::<SqlRecoverySessionHandle>(session.cast()) });
        Ok(())
    });
}

/// Start non-blocking runtime `SqlVerifier` against an ephemeral `:memory:` Turso database.
///
/// Verifies migrations (`up` + optional `down` reversibility) and `describe()`-checks every
/// query in `queries`. Returns a regional `SqlVerificationSummary` handle on success.
///
/// # Safety
/// `client` must be valid; `entries` valid for `entry_count`; `queries` valid for `query_count`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_verify_catalog_start(
    client: *const SqlBridgeClient,
    journal_name: *const MojoSlice,
    entries: *const SqlMigrationEntry,
    entry_count: usize,
    queries: *const SqlVerificationQueryEntry,
    query_count: usize,
    verify_reversibility: u8,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        if (entry_count > 0 && entries.is_null()) || (query_count > 0 && queries.is_null()) {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(client_ref.inner());
        let journal = if journal_name.is_null() {
            ""
        } else {
            // SAFETY: caller guarantees `journal_name` is readable.
            let slice = unsafe { *journal_name };
            let Some(bytes) = (unsafe { slice.as_bytes() }) else {
                write_status_out(out_status, SqlStatus::Invalid);
                return Ok(core::ptr::null_mut());
            };
            let Ok(s) = core::str::from_utf8(bytes) else {
                write_status_out(out_status, SqlStatus::Invalid);
                return Ok(core::ptr::null_mut());
            };
            s
        };
        let entry_slice = if entry_count == 0 {
            &[]
        } else {
            // SAFETY: validated non-null `entries` with `entry_count` items.
            unsafe { core::slice::from_raw_parts(entries, entry_count) }
        };
        let query_slice = if query_count == 0 {
            &[]
        } else {
            // SAFETY: validated non-null `queries` with `query_count` items.
            unsafe { core::slice::from_raw_parts(queries, query_count) }
        };
        // SAFETY: entry slices remain valid for `build_migration_catalog`.
        let catalog = match unsafe { build_migration_catalog(journal, entry_slice) } {
            Ok(c) => c,
            Err(meta) => {
                write_status_out(out_status, meta.status);
                return Ok(core::ptr::null_mut());
            }
        };
        // SAFETY: query slices remain valid for `parse_verification_queries`.
        let parsed_queries = match unsafe { parse_verification_queries(query_slice) } {
            Ok(q) => q,
            Err(meta) => {
                write_status_out(out_status, meta.status);
                return Ok(core::ptr::null_mut());
            }
        };
        let storage = match inner.construction() {
            Ok(storage) => storage,
            Err(mem) => {
                write_status_out(out_status, SqlStatus::from_memory(mem));
                return Ok(core::ptr::null_mut());
            }
        };
        let place_inner = Arc::clone(&inner);
        let program = effect_map! {
            program: verifier_catalog_effect(
                &storage,
                catalog,
                parsed_queries,
                verify_reversibility != 0,
            ),
            map: move |summary| {
                let verified_count = summary.queries_verified as u64;
                match place_inner.into_regional(summary, REGION_SQL_META) {
                    Ok(raw) => {
                        let mut out = SqlOpOutcome::ok();
                        out.u64_val = verified_count;
                        out.handle = raw.cast::<c_void>();
                        out
                    }
                    Err(st) => SqlOpOutcome::from_status(st),
                }
            },
        };
        Ok(spawn_regional_effect(
            &inner,
            mojo_wake_ctx,
            mojo_wake_fn,
            Some(drop_verify_summary),
            out_status,
            program,
        ))
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Read `SqlVerificationSummary` from a regional handle returned by `effect_sql_verify_catalog_start`.
///
/// # Safety
/// `summary` and `out_summary` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_verify_summary_read(
    summary: *const SqlVerificationSummary,
    out_summary: *mut SqlVerificationSummary,
) -> i32 {
    catch_ffi(|| {
        if out_summary.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `summary` is null or a live regional `SqlVerificationSummary`.
        let Some(s) = (unsafe { regional_as_ref::<SqlVerificationSummary>(summary.cast()) }) else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        // SAFETY: caller supplied writable `out_summary`.
        unsafe { out_summary.write(*s) };
        Ok(SqlStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Destroy a regional `SqlVerificationSummary` handle.
///
/// # Safety
/// `summary` must be null or a unique pointer returned by `effect_sql_verify_catalog_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_verify_summary_destroy(summary: *mut SqlVerificationSummary) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `SqlVerificationSummary`.
        let _ = unsafe { regional_from_raw::<SqlVerificationSummary>(summary.cast()) };
        Ok(())
    });
}

/// Destroy a `SqlMigratorHandle`.
///
/// # Safety
/// `migrator` must be null or a unique pointer returned by `effect_sql_migrator_create`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_migrator_destroy(migrator: *mut SqlMigratorHandle) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `SqlMigratorHandle`.
        drop(unsafe { regional_from_raw::<SqlMigratorHandle>(migrator.cast()) });
        Ok(())
    });
}

// ---------------------------------------------------------------------------
// 10. Turso `sync` Operations (feature-gated cleanly)
// ---------------------------------------------------------------------------

/// Push local sync changes to remote (requires `sync` feature).
///
/// # Safety
/// `client` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_sync_push_start(
    client: *const SqlBridgeClient,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        #[cfg(feature = "sync")]
        {
            let inner = Arc::clone(client_ref.inner());
            let program = effect_map! {
                program: crate::ops::sync_push_effect(&inner),
                map: |()| SqlOpOutcome::ok(),
            };
            Ok(spawn_regional_effect(
                &inner,
                mojo_wake_ctx,
                mojo_wake_fn,
                None,
                out_status,
                program,
            ))
        }
        #[cfg(not(feature = "sync"))]
        {
            let _ = (client_ref, mojo_wake_ctx, mojo_wake_fn);
            write_status_out(out_status, SqlStatus::UnsupportedFeature);
            Ok(core::ptr::null_mut())
        }
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Pull remote sync changes (requires `sync` feature; `outcome.bool_val == 1` if changes applied).
///
/// # Safety
/// `client` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_sync_pull_start(
    client: *const SqlBridgeClient,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        #[cfg(feature = "sync")]
        {
            let inner = Arc::clone(client_ref.inner());
            let program = effect_map! {
                program: crate::ops::sync_pull_effect(&inner),
                map: |changed| {
                    let mut out = SqlOpOutcome::ok();
                    out.bool_val = u8::from(changed);
                    out
                },
            };
            Ok(spawn_regional_effect(
                &inner,
                mojo_wake_ctx,
                mojo_wake_fn,
                None,
                out_status,
                program,
            ))
        }
        #[cfg(not(feature = "sync"))]
        {
            let _ = (client_ref, mojo_wake_ctx, mojo_wake_fn);
            write_status_out(out_status, SqlStatus::UnsupportedFeature);
            Ok(core::ptr::null_mut())
        }
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Checkpoint synced WAL (requires `sync` feature).
///
/// # Safety
/// `client` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_sync_checkpoint_start(
    client: *const SqlBridgeClient,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: MojoWakeFn,
    out_status: *mut i32,
) -> *mut SqlAsyncOp {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        #[cfg(feature = "sync")]
        {
            let inner = Arc::clone(client_ref.inner());
            let program = effect_map! {
                program: crate::ops::sync_checkpoint_effect(&inner),
                map: |()| SqlOpOutcome::ok(),
            };
            Ok(spawn_regional_effect(
                &inner,
                mojo_wake_ctx,
                mojo_wake_fn,
                None,
                out_status,
                program,
            ))
        }
        #[cfg(not(feature = "sync"))]
        {
            let _ = (client_ref, mojo_wake_ctx, mojo_wake_fn);
            write_status_out(out_status, SqlStatus::UnsupportedFeature);
            Ok(core::ptr::null_mut())
        }
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Read safe native Turso sync statistics synchronously (requires `sync` feature).
///
/// # Safety
/// `client` and `out_stats` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_sync_stats_blocking(
    client: *const SqlBridgeClient,
    out_stats: *mut SqlSyncStats,
) -> i32 {
    catch_ffi(|| {
        if out_stats.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        #[cfg(feature = "sync")]
        {
            let inner = Arc::clone(client_ref.inner());
            let res = inner.run_sql_effect_blocking(crate::ops::sync_stats_effect(&inner));
            match res {
                Ok(stats) => {
                    // SAFETY: caller supplied writable `out_stats`.
                    unsafe { out_stats.write(stats) };
                    Ok(SqlStatus::Ok.as_i32())
                }
                Err(err) => Ok(SqlStatus::classify_sql_error(&err).status.as_i32()),
            }
        }
        #[cfg(not(feature = "sync"))]
        {
            let _ = client_ref;
            Ok(crate::ops::sync_unsupported().status.as_i32())
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

// ---------------------------------------------------------------------------
// 11. Synchronous Blocking Convenience Helpers (for direct testing / sync tools)
// ---------------------------------------------------------------------------

/// Execute a parameterized SQL statement synchronously on the injected `SharedTokioHandle`.
///
/// # Safety
/// `client` and `sql` must be valid non-null pointers; `params` valid for `param_count`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_execute_blocking(
    client: *const SqlBridgeClient,
    session_opt: *const SqlSessionHandle,
    sql: *const MojoSlice,
    params: *const SqlParam,
    param_count: usize,
    out_affected: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let inner = Arc::clone(client_ref.inner());
        // SAFETY: validated caller pointers.
        let (sql_str, param_slice) = match unsafe { parse_sql_and_params(sql, params, param_count) }
        {
            Ok(pair) => pair,
            Err(st) => return Ok(st.as_i32()),
        };
        let prepared = match inner.prepare_statement(sql_str, param_slice) {
            Ok(p) => p,
            Err(st) => return Ok(st.as_i32()),
        };
        // SAFETY: optional live regional session handle.
        let sess = unsafe { optional_session(session_opt) };
        let res = inner.run_sql_effect_blocking(execute_effect(&inner, sess, prepared));
        match res {
            Ok(affected) => {
                if !out_affected.is_null() {
                    // SAFETY: caller supplied writable `out_affected`.
                    unsafe { out_affected.write(affected) };
                }
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(err) => Ok(SqlStatus::classify_sql_error(&err).status.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Read a single `i64` scalar synchronously on the injected `SharedTokioHandle`.
///
/// # Safety
/// `client`, `sql`, and `out_val` must be valid non-null pointers; `params` valid for `param_count`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_scalar_i64_blocking(
    client: *const SqlBridgeClient,
    session_opt: *const SqlSessionHandle,
    sql: *const MojoSlice,
    params: *const SqlParam,
    param_count: usize,
    out_val: *mut i64,
) -> i32 {
    catch_ffi(|| {
        if out_val.is_null() {
            return Ok(SqlStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            return Ok(SqlStatus::Invalid.as_i32());
        };
        let inner = Arc::clone(client_ref.inner());
        // SAFETY: validated caller pointers.
        let (sql_str, param_slice) = match unsafe { parse_sql_and_params(sql, params, param_count) }
        {
            Ok(pair) => pair,
            Err(st) => return Ok(st.as_i32()),
        };
        let prepared = match inner.prepare_statement(sql_str, param_slice) {
            Ok(p) => p,
            Err(st) => return Ok(st.as_i32()),
        };
        // SAFETY: optional live regional session handle.
        let sess = unsafe { optional_session(session_opt) };
        let res = inner.run_sql_effect_blocking(scalar_i64_effect(&inner, sess, prepared));
        match res {
            Ok(val) => {
                // SAFETY: caller supplied writable `out_val`.
                unsafe { out_val.write(val) };
                Ok(SqlStatus::Ok.as_i32())
            }
            Err(err) => Ok(SqlStatus::classify_sql_error(&err).status.as_i32()),
        }
    })
    .unwrap_or_else(|| SqlStatus::Defect.as_i32())
}

/// Execute a parameterized query synchronously into a zero-copy `SqlRowSet`.
///
/// # Safety
/// `client` and `sql` must be valid non-null pointers; `params` valid for `param_count`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_query_rows_blocking(
    client: *const SqlBridgeClient,
    session_opt: *const SqlSessionHandle,
    sql: *const MojoSlice,
    params: *const SqlParam,
    param_count: usize,
    out_status: *mut i32,
) -> *mut SqlRowSet {
    catch_ffi(|| {
        // SAFETY: caller guarantees `client` is null or a live regional `SqlBridgeClient`.
        let Some(client_ref) = (unsafe { regional_as_ref::<SqlBridgeClient>(client.cast()) })
        else {
            write_status_out(out_status, SqlStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(client_ref.inner());
        // SAFETY: validated caller pointers.
        let (sql_str, param_slice) = match unsafe { parse_sql_and_params(sql, params, param_count) }
        {
            Ok(pair) => pair,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        let prepared = match inner.prepare_statement(sql_str, param_slice) {
            Ok(p) => p,
            Err(st) => {
                write_status_out(out_status, st);
                return Ok(core::ptr::null_mut());
            }
        };
        // SAFETY: optional live regional session handle.
        let sess = unsafe { optional_session(session_opt) };
        let res =
            inner.run_sql_effect_blocking(query_rows_effect(Arc::clone(&inner), sess, prepared));
        match res {
            Ok(row_set) => match inner.into_regional(row_set, REGION_SQL_ROWS) {
                Ok(raw) => {
                    write_status_out(out_status, SqlStatus::Ok);
                    Ok(raw)
                }
                Err(st) => {
                    write_status_out(out_status, st);
                    Ok(core::ptr::null_mut())
                }
            },
            Err(err) => {
                write_status_out(out_status, SqlStatus::classify_sql_error(&err).status);
                Ok(core::ptr::null_mut())
            }
        }
    })
    .unwrap_or_else(|| {
        write_status_out(out_status, SqlStatus::Defect);
        core::ptr::null_mut()
    })
}
