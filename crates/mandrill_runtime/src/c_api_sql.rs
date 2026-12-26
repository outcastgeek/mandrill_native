//! Thin C-ABI exports for `crates/effect_sql` + native Turso MVCC matching
//! `cl/mandrill_ffi/sql.lisp` 1-for-1 (all 29 symbols).

use crate::abi::{
    MANDRILL_EVENT_FLAG_NONE, MANDRILL_EVENT_FLAG_SQL_EXEC_SUMMARY,
    MANDRILL_EVENT_FLAG_SQL_MIGRATION_PLAN, MANDRILL_EVENT_FLAG_SQL_ROWSET,
    MANDRILL_EVENT_FLAG_SQL_TX, MandrillRuntime, MandrillSqlCell, MandrillSqlMigrationSpec,
    MandrillSqlParam, MandrillSubsystem,
};
use crate::ffi::{read_utf8, run_ffi_rt, write_out_scalar, write_out_str};
use crate::sql::{SavepointOp, read_migration_specs, read_sql_params};

/// Open a Turso MVCC SQL pool backed by `effect_sql::SqlClient`.
///
/// # Safety
/// `runtime`, `url_ptr`, and `out_pool_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_pool_open(
    runtime: *mut MandrillRuntime,
    url_ptr: *const u8,
    url_len: usize,
    max_connections: u32,
    enable_mvcc: u32,
    out_pool_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let url = read_utf8(url_ptr, url_len).map_err(|st| (st, "invalid SQL URL"))?;
            let id = rt
                .sql
                .pool_open(rt, url, max_connections, enable_mvcc != 0)?;
            write_out_scalar(out_pool_id, id).map_err(|st| (st, "null out_pool_id"))
        })
    }
}

/// Close an open Turso SQL pool cleanly.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_pool_close(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe { run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| rt.sql.pool_close(rt, pool_id)) }
}

/// Apply forward migrations synchronously via framed `effect_sql::SqlMigrator::up`.
///
/// # Safety
/// `runtime` and `migrations_ptr..migration_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_up(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    migrations_ptr: *const MandrillSqlMigrationSpec,
    migration_count: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let specs = read_migration_specs(migrations_ptr, migration_count)
                .map_err(|st| (st, "invalid migration specs"))?;
            let eff = rt.sql.make_migrate_up_effect(pool_id, &specs)?;
            let _ = rt.run_sync_effect(&eff, "SQL migration failed")?;
            Ok(())
        })
    }
}

/// Revert migrations down to `target_version` via framed `effect_sql::SqlMigrator::down`.
///
/// # Safety
/// `runtime` and `migrations_ptr..migration_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_down(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    migrations_ptr: *const MandrillSqlMigrationSpec,
    migration_count: usize,
    target_version: i64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let specs = read_migration_specs(migrations_ptr, migration_count)
                .map_err(|st| (st, "invalid migration specs"))?;
            let eff = rt
                .sql
                .make_migrate_down_effect(pool_id, &specs, Some(target_version), None)?;
            let _ = rt.run_sync_effect(&eff, "SQL migration failed")?;
            Ok(())
        })
    }
}

/// Submit non-blocking forward migration application onto `EventRing`.
///
/// # Safety
/// `runtime` and `migrations_ptr..migration_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_up_async(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    migrations_ptr: *const MandrillSqlMigrationSpec,
    migration_count: usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let specs = read_migration_specs(migrations_ptr, migration_count)
                .map_err(|st| (st, "invalid migration specs"))?;
            let eff = rt.sql.make_migrate_up_effect(pool_id, &specs)?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_NONE,
                eff,
                |_, count| (u64::try_from(count).unwrap_or(0), 0),
            )
        })
    }
}

/// Submit non-blocking reverse migration rollback (`count` steps) onto `EventRing`.
///
/// # Safety
/// `runtime` and `migrations_ptr..migration_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_down_async(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    migrations_ptr: *const MandrillSqlMigrationSpec,
    migration_count: usize,
    count: usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let specs = read_migration_specs(migrations_ptr, migration_count)
                .map_err(|st| (st, "invalid migration specs"))?;
            let eff = rt
                .sql
                .make_migrate_down_effect(pool_id, &specs, None, Some(count))?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_NONE,
                eff,
                |_, n| (u64::try_from(n).unwrap_or(0), 0),
            )
        })
    }
}

/// Submit non-blocking migration preflight plan inspection onto `EventRing`.
///
/// # Safety
/// `runtime` and `migrations_ptr..migration_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_plan_async(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    migrations_ptr: *const MandrillSqlMigrationSpec,
    migration_count: usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let specs = read_migration_specs(migrations_ptr, migration_count)
                .map_err(|st| (st, "invalid migration specs"))?;
            let eff = rt.sql.make_migrate_plan_effect(pool_id, &specs)?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_SQL_MIGRATION_PLAN,
                eff,
                |_, plan_id| (plan_id, 0),
            )
        })
    }
}

/// Take and remove a retained migration plan snapshot.
///
/// # Safety
/// `runtime` and output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_take_migration_plan(
    runtime: *mut MandrillRuntime,
    plan_id: u64,
    out_pending_count: *mut usize,
    out_has_dirty: *mut u32,
    out_dirty_version: *mut i64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let snap = rt.sql.take_migration_plan(plan_id)?;
            write_out_scalar(out_pending_count, snap.pending_count)
                .map_err(|st| (st, "null out_pending_count"))?;
            write_out_scalar(out_has_dirty, u32::from(snap.has_dirty))
                .map_err(|st| (st, "null out_has_dirty"))?;
            write_out_scalar(out_dirty_version, snap.dirty_version)
                .map_err(|st| (st, "null out_dirty_version"))
        })
    }
}

/// Submit non-blocking dirty migration recovery onto `EventRing`.
///
/// # Safety
/// `runtime` and `migrations_ptr..migration_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_recover_async(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    migrations_ptr: *const MandrillSqlMigrationSpec,
    migration_count: usize,
    step_applied: u32,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let specs = read_migration_specs(migrations_ptr, migration_count)
                .map_err(|st| (st, "invalid migration specs"))?;
            let eff = rt
                .sql
                .make_migrate_recover_effect(pool_id, &specs, step_applied != 0)?;
            rt.sql.spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_NONE, eff, |_, ()| (0, 0))
        })
    }
}

/// Submit a non-blocking direct pool DML/DDL statement onto `EventRing`.
///
/// # Safety
/// `runtime`, `sql_ptr`, and `params_ptr..param_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_pool_exec_async(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    sql_ptr: *const u8,
    sql_len: usize,
    params_ptr: *const MandrillSqlParam,
    param_count: usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let sql_text = read_utf8(sql_ptr, sql_len)
                .map_err(|st| (st, "invalid SQL statement"))?
                .to_owned();
            let params =
                read_sql_params(params_ptr, param_count).map_err(|st| (st, "invalid SQL params"))?;
            let eff = rt.sql.make_pool_exec_effect(pool_id, sql_text, params)?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_SQL_EXEC_SUMMARY,
                eff,
                move |state, summary| {
                    state.store_exec_summary(op_id, summary);
                    (summary.rows_affected, 0)
                },
            )
        })
    }
}

/// Submit a non-blocking direct pool query onto `EventRing`.
///
/// # Safety
/// `runtime`, `sql_ptr`, and `params_ptr..param_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_pool_query_async(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    sql_ptr: *const u8,
    sql_len: usize,
    params_ptr: *const MandrillSqlParam,
    param_count: usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let sql_text = read_utf8(sql_ptr, sql_len)
                .map_err(|st| (st, "invalid SQL query"))?
                .to_owned();
            let params =
                read_sql_params(params_ptr, param_count).map_err(|st| (st, "invalid SQL params"))?;
            let eff = rt.sql.make_pool_query_effect(pool_id, sql_text, params)?;
            rt.sql.spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_SQL_ROWSET, eff, |_, rs_id| (rs_id, 0))
        })
    }
}

/// Take and remove a retained execution summary for `op_id`.
///
/// # Safety
/// `runtime` and output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_take_exec_summary(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    out_rows_affected: *mut u64,
    out_last_insert_rowid: *mut i64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let summary = rt.sql.take_exec_summary(op_id)?;
            write_out_scalar(out_rows_affected, summary.rows_affected)
                .map_err(|st| (st, "null out_rows_affected"))?;
            write_out_scalar(out_last_insert_rowid, summary.last_insert_rowid)
                .map_err(|st| (st, "null out_last_insert_rowid"))
        })
    }
}

/// Open a scoped Turso transaction (`Deferred`, `Immediate`, `Exclusive`, or MVCC `Concurrent`).
///
/// # Safety
/// `runtime` and `out_tx_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_begin(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    tx_mode: u32,
    out_tx_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let eff = rt.sql.make_tx_begin_effect(pool_id, tx_mode)?;
            let tx_id = rt.run_sync_effect(&eff, "SQL tx begin failed")?;
            write_out_scalar(out_tx_id, tx_id).map_err(|st| (st, "null out_tx_id"))
        })
    }
}

/// Submit non-blocking transaction begin onto `EventRing`.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_begin_async(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    tx_mode: u32,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let eff = rt.sql.make_tx_begin_effect(pool_id, tx_mode)?;
            rt.sql.spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_SQL_TX, eff, |_, tx_id| (tx_id, 0))
        })
    }
}

/// Execute a DML/DDL statement inside an open transaction synchronously.
///
/// # Safety
/// `runtime`, `sql_ptr`, `params_ptr`, and `out_rows_affected` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_exec(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
    sql_ptr: *const u8,
    sql_len: usize,
    params_ptr: *const MandrillSqlParam,
    param_count: usize,
    out_rows_affected: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let sql_text = read_utf8(sql_ptr, sql_len)
                .map_err(|st| (st, "invalid SQL statement"))?
                .to_owned();
            let params =
                read_sql_params(params_ptr, param_count).map_err(|st| (st, "invalid SQL params"))?;
            let eff = rt.sql.make_tx_exec_effect(tx_id, sql_text, params)?;
            let summary = rt.run_sync_effect(&eff, "SQL tx exec failed")?;
            write_out_scalar(out_rows_affected, summary.rows_affected)
                .map_err(|st| (st, "null out_rows_affected"))
        })
    }
}

/// Submit a non-blocking transactional DML/DDL statement onto `EventRing`.
///
/// # Safety
/// `runtime`, `sql_ptr`, and `params_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_exec_async(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
    sql_ptr: *const u8,
    sql_len: usize,
    params_ptr: *const MandrillSqlParam,
    param_count: usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let sql_text = read_utf8(sql_ptr, sql_len)
                .map_err(|st| (st, "invalid SQL statement"))?
                .to_owned();
            let params =
                read_sql_params(params_ptr, param_count).map_err(|st| (st, "invalid SQL params"))?;
            let eff = rt.sql.make_tx_exec_effect(tx_id, sql_text, params)?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_SQL_EXEC_SUMMARY,
                eff,
                move |state, summary| {
                    state.store_exec_summary(op_id, summary);
                    (summary.rows_affected, 0)
                },
            )
        })
    }
}

/// Execute a transactional query synchronously and return a retained `rowset_id`.
///
/// # Safety
/// `runtime`, `sql_ptr`, `params_ptr`, and `out_rowset_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_query(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
    sql_ptr: *const u8,
    sql_len: usize,
    params_ptr: *const MandrillSqlParam,
    param_count: usize,
    out_rowset_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let sql_text = read_utf8(sql_ptr, sql_len)
                .map_err(|st| (st, "invalid SQL query"))?
                .to_owned();
            let params =
                read_sql_params(params_ptr, param_count).map_err(|st| (st, "invalid SQL params"))?;
            let eff = rt.sql.make_tx_query_effect(tx_id, sql_text, params)?;
            let rs_id = rt.run_sync_effect(&eff, "SQL tx query failed")?;
            write_out_scalar(out_rowset_id, rs_id).map_err(|st| (st, "null out_rowset_id"))
        })
    }
}

/// Submit a non-blocking transactional query onto `EventRing`.
///
/// # Safety
/// `runtime`, `sql_ptr`, and `params_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_query_async(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
    sql_ptr: *const u8,
    sql_len: usize,
    params_ptr: *const MandrillSqlParam,
    param_count: usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let sql_text = read_utf8(sql_ptr, sql_len)
                .map_err(|st| (st, "invalid SQL query"))?
                .to_owned();
            let params =
                read_sql_params(params_ptr, param_count).map_err(|st| (st, "invalid SQL params"))?;
            let eff = rt.sql.make_tx_query_effect(tx_id, sql_text, params)?;
            rt.sql.spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_SQL_ROWSET, eff, |_, rs_id| (rs_id, 0))
        })
    }
}

/// Return `(rows, cols)` dimensions for an open `rowset_id`.
///
/// # Safety
/// `runtime`, `out_rows`, and `out_cols` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_rowset_dims(
    runtime: *mut MandrillRuntime,
    rowset_id: u64,
    out_rows: *mut u32,
    out_cols: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let (rows, cols) = rt.sql.rowset_dims(rowset_id)?;
            write_out_scalar(out_rows, rows).map_err(|st| (st, "null out_rows"))?;
            write_out_scalar(out_cols, cols).map_err(|st| (st, "null out_cols"))
        })
    }
}

/// Copy column name at `col_index` for an open `rowset_id`.
///
/// # Safety
/// `runtime` and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_rowset_col_name(
    runtime: *mut MandrillRuntime,
    rowset_id: u64,
    col_index: u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let name = rt.sql.rowset_col_name(rowset_id, col_index)?;
            write_out_str(&name, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "rowset col_name output underbudget"))
        })
    }
}

/// Inspect a typed cell `(row_index, col_index)` inside an open `rowset_id`.
///
/// # Safety
/// `runtime` and `out_cell` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_rowset_cell(
    runtime: *mut MandrillRuntime,
    rowset_id: u64,
    row_index: u32,
    col_index: u32,
    out_cell: *mut MandrillSqlCell,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let cell = rt.sql.rowset_cell(rowset_id, row_index, col_index)?;
            write_out_scalar(out_cell, cell).map_err(|st| (st, "null out_cell"))
        })
    }
}

/// Release a retained `rowset_id`.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_rowset_release(
    runtime: *mut MandrillRuntime,
    rowset_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            rt.sql.rowset_release(rowset_id)
        })
    }
}

/// Commit an open transaction synchronously (preserving `CommitOutcomeUnknown`).
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_commit(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let eff = rt.sql.make_tx_settle_effect(tx_id, true)?;
            rt.run_sync_effect(&eff, "SQL tx settle failed")
        })
    }
}

/// Submit non-blocking transaction commit onto `EventRing` (preserving `CommitOutcomeUnknown`).
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_commit_async(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let eff = rt.sql.make_tx_settle_effect(tx_id, true)?;
            rt.sql.spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_NONE, eff, |_, ()| (0, 0))
        })
    }
}

/// Roll back an open transaction synchronously.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_rollback(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let eff = rt.sql.make_tx_settle_effect(tx_id, false)?;
            rt.run_sync_effect(&eff, "SQL tx settle failed")
        })
    }
}

/// Submit non-blocking transaction rollback onto `EventRing`.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_rollback_async(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let eff = rt.sql.make_tx_settle_effect(tx_id, false)?;
            rt.sql.spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_NONE, eff, |_, ()| (0, 0))
        })
    }
}

/// Submit non-blocking savepoint creation (`Identifier`-validated) onto `EventRing`.
///
/// # Safety
/// `runtime` and `name_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_savepoint_async(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
    name_ptr: *const u8,
    name_len: usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid savepoint name"))?;
            let eff = rt
                .sql
                .make_tx_savepoint_effect(tx_id, name, SavepointOp::Create)?;
            rt.sql.spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_NONE, eff, |_, ()| (0, 0))
        })
    }
}

/// Submit non-blocking savepoint release (`Identifier`-validated) onto `EventRing`.
///
/// # Safety
/// `runtime` and `name_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_release_savepoint_async(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
    name_ptr: *const u8,
    name_len: usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid savepoint name"))?;
            let eff = rt
                .sql
                .make_tx_savepoint_effect(tx_id, name, SavepointOp::Release)?;
            rt.sql.spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_NONE, eff, |_, ()| (0, 0))
        })
    }
}

/// Submit non-blocking savepoint rollback (`Identifier`-validated) onto `EventRing`.
///
/// # Safety
/// `runtime` and `name_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_rollback_to_savepoint_async(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
    name_ptr: *const u8,
    name_len: usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid savepoint name"))?;
            let eff = rt
                .sql
                .make_tx_savepoint_effect(tx_id, name, SavepointOp::RollbackTo)?;
            rt.sql.spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_NONE, eff, |_, ()| (0, 0))
        })
    }
}
