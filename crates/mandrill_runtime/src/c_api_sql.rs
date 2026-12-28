//! Thin C-ABI exports for `crates/effect_sql` + native Turso MVCC:
//! - All 29 backwards-compatible baseline symbols
//! - Phase R13 full config pool open, streaming `NativeCursor`, `SqlMigrator` v2,
//!   `SqlObservation` telemetry snapshot, and `SqlVerifier` catalog verification.

use crate::abi::{
    MANDRILL_EVENT_FLAG_NONE, MANDRILL_EVENT_FLAG_SQL_CURSOR, MANDRILL_EVENT_FLAG_SQL_EXEC_SUMMARY,
    MANDRILL_EVENT_FLAG_SQL_MIGRATION_PLAN, MANDRILL_EVENT_FLAG_SQL_ROWSET,
    MANDRILL_EVENT_FLAG_SQL_TX, MandrillBorrowedSlice, MandrillRuntime, MandrillSqlCell,
    MandrillSqlCursorOpenSpec, MandrillSqlDirtyMigrationInfo, MandrillSqlMigrateRequest,
    MandrillSqlMigrationSpec, MandrillSqlObservationSnapshot, MandrillSqlParam,
    MandrillSqlPoolOpenConfig, MandrillSqlVerificationReport, MandrillSqlVerifyCatalogRequest,
    MandrillStatus, MandrillSubsystem,
};
use crate::ffi::{read_slice_utf8, read_utf8, run_ffi_rt, write_out_scalar, write_out_str};
use crate::sql::{SavepointOp, read_sql_batch_statements, read_sql_params};
use crate::sql_config::parse_and_validate_pool_config;
use crate::sql_migrate::{
    read_migration_specs_v1, read_migration_specs_v2, read_verification_queries,
};

/// Open a Turso MVCC SQL pool backed by `effect_sql::SqlClient` (strictly in `REGION_SQL`).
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

/// Open a Turso SQL pool with full validated `TursoConnectOptions` + `TursoPoolOptions`
/// and optional regional `PreparedSqlSessionPool` / `PreparedSqlRowLanes` in `REGION_SQL`.
///
/// # Safety
/// `runtime`, `config_ptr` (and all slices inside it), and `out_pool_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_pool_open_with_config(
    runtime: *mut MandrillRuntime,
    config_ptr: *const MandrillSqlPoolOpenConfig,
    out_pool_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            if config_ptr.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillSqlPoolOpenConfig"));
            }
            let id = rt
                .sql
                .pool_open_validated(rt, parse_and_validate_pool_config(&*config_ptr)?)?;
            write_out_scalar(out_pool_id, id).map_err(|st| (st, "null out_pool_id"))
        })
    }
}

/// Close an open Turso SQL pool cleanly (fails with `Conflict` if cursors remain open).
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_pool_close(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            rt.sql.pool_close(rt, pool_id)
        })
    }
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
            let specs = read_migration_specs_v1(migrations_ptr, migration_count)
                .map_err(|st| (st, "invalid migration specs"))?;
            let eff = rt.sql.make_migrate_up_effect(pool_id, "", &specs, false)?;
            let _ = rt.sql.run_sql_sync(eff, "SQL migration failed")?;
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
            let specs = read_migration_specs_v1(migrations_ptr, migration_count)
                .map_err(|st| (st, "invalid migration specs"))?;
            let eff = rt.sql.make_migrate_down_effect(
                pool_id,
                "",
                &specs,
                Some(target_version),
                None,
                false,
            )?;
            let _ = rt.sql.run_sql_sync(eff, "SQL migration failed")?;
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
            let specs = read_migration_specs_v1(migrations_ptr, migration_count)
                .map_err(|st| (st, "invalid migration specs"))?;
            let eff = rt.sql.make_migrate_up_effect(pool_id, "", &specs, false)?;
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
            let specs = read_migration_specs_v1(migrations_ptr, migration_count)
                .map_err(|st| (st, "invalid migration specs"))?;
            let eff = rt.sql.make_migrate_down_effect(
                pool_id,
                "",
                &specs,
                None,
                Some(count),
                false,
            )?;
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
            let specs = read_migration_specs_v1(migrations_ptr, migration_count)
                .map_err(|st| (st, "invalid migration specs"))?;
            let eff = rt.sql.make_migrate_plan_effect(pool_id, "", &specs, 0)?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_SQL_MIGRATION_PLAN,
                eff,
                |_, plan_id| (plan_id, 0),
            )
        })
    }
}

/// Submit non-blocking v2 forward migrations (`no_tx`, custom journal, `MaintenanceProvider`).
///
/// # Safety
/// `runtime` and `req_ptr` (with all nested slices/arrays) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_up_v2_async(
    runtime: *mut MandrillRuntime,
    req_ptr: *const MandrillSqlMigrateRequest,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            if req_ptr.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillSqlMigrateRequest"));
            }
            let req = &*req_ptr;
            if req.allow_maintenance > 1 {
                return Err((MandrillStatus::InvalidArg, "allow_maintenance must be 0 or 1"));
            }
            let journal = read_slice_utf8(req.journal)
                .map_err(|st| (st, "invalid SQL migration journal"))?;
            let specs = read_migration_specs_v2(req.migrations_ptr, req.migration_count)
                .map_err(|st| (st, "invalid v2 migration specs"))?;
            let eff = rt.sql.make_migrate_up_effect(
                req.pool_id,
                journal,
                &specs,
                req.allow_maintenance == 1,
            )?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_NONE,
                eff,
                |_, count| (u64::try_from(count).unwrap_or(0), 0),
            )
        })
    }
}

/// Submit non-blocking v2 reverse migrations (`no_tx`, custom journal, `MaintenanceProvider`).
///
/// # Safety
/// `runtime` and `req_ptr` (with all nested slices/arrays) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_down_v2_async(
    runtime: *mut MandrillRuntime,
    req_ptr: *const MandrillSqlMigrateRequest,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            if req_ptr.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillSqlMigrateRequest"));
            }
            let req = &*req_ptr;
            if req.allow_maintenance > 1 {
                return Err((MandrillStatus::InvalidArg, "allow_maintenance must be 0 or 1"));
            }
            let journal = read_slice_utf8(req.journal)
                .map_err(|st| (st, "invalid SQL migration journal"))?;
            let specs = read_migration_specs_v2(req.migrations_ptr, req.migration_count)
                .map_err(|st| (st, "invalid v2 migration specs"))?;
            let eff = rt.sql.make_migrate_down_effect(
                req.pool_id,
                journal,
                &specs,
                None,
                Some(req.count),
                req.allow_maintenance == 1,
            )?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_NONE,
                eff,
                |_, n| (u64::try_from(n).unwrap_or(0), 0),
            )
        })
    }
}

/// Submit non-blocking v2 migration plan inspection (custom journal, full dirty info, `DownPlan`).
///
/// # Safety
/// `runtime` and `req_ptr` (with all nested slices/arrays) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_plan_v2_async(
    runtime: *mut MandrillRuntime,
    req_ptr: *const MandrillSqlMigrateRequest,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            if req_ptr.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillSqlMigrateRequest"));
            }
            let req = &*req_ptr;
            let journal = read_slice_utf8(req.journal)
                .map_err(|st| (st, "invalid SQL migration journal"))?;
            let specs = read_migration_specs_v2(req.migrations_ptr, req.migration_count)
                .map_err(|st| (st, "invalid v2 migration specs"))?;
            let eff = rt
                .sql
                .make_migrate_plan_effect(req.pool_id, journal, &specs, req.count)?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_SQL_MIGRATION_PLAN,
                eff,
                |_, plan_id| (plan_id, 0),
            )
        })
    }
}

/// Submit non-blocking v2 dirty migration recovery (custom journal + `no_tx` catalog).
///
/// # Safety
/// `runtime` and `req_ptr` (with all nested slices/arrays) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_recover_v2_async(
    runtime: *mut MandrillRuntime,
    req_ptr: *const MandrillSqlMigrateRequest,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            if req_ptr.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillSqlMigrateRequest"));
            }
            let req = &*req_ptr;
            if req.step_applied > 1 {
                return Err((MandrillStatus::InvalidArg, "step_applied must be 0 or 1"));
            }
            let journal = read_slice_utf8(req.journal)
                .map_err(|st| (st, "invalid SQL migration journal"))?;
            let specs = read_migration_specs_v2(req.migrations_ptr, req.migration_count)
                .map_err(|st| (st, "invalid v2 migration specs"))?;
            let eff = rt.sql.make_migrate_recover_effect(
                req.pool_id,
                journal,
                &specs,
                req.step_applied == 1,
            )?;
            rt.sql
                .spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_NONE, eff, |_, ()| (0, 0))
        })
    }
}

/// Take and remove a retained migration plan snapshot (v1 summary).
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
            write_out_scalar(out_has_dirty, snap.dirty.has_dirty)
                .map_err(|st| (st, "null out_has_dirty"))?;
            write_out_scalar(out_dirty_version, snap.dirty.version)
                .map_err(|st| (st, "null out_dirty_version"))
        })
    }
}

/// Take a retained migration plan snapshot with full `MandrillSqlDirtyMigrationInfo`
/// and `DownPlan::versions()` (two-phase safe: retains plan on `MemoryUnderbudget`).
///
/// # Safety
/// `runtime` and output pointers/buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_take_migration_plan_detail(
    runtime: *mut MandrillRuntime,
    plan_id: u64,
    out_pending_count: *mut usize,
    out_dirty_info: *mut MandrillSqlDirtyMigrationInfo,
    out_down_versions_ptr: *mut i64,
    out_down_versions_cap: usize,
    out_down_versions_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            if out_pending_count.is_null()
                || out_dirty_info.is_null()
                || out_down_versions_len.is_null()
            {
                return Err((MandrillStatus::InvalidArg, "null migration plan detail output"));
            }
            let (snap, removed) = rt
                .sql
                .take_migration_plan_detail(plan_id, out_down_versions_cap)?;
            write_out_scalar(out_pending_count, snap.pending_count)
                .map_err(|st| (st, "null out_pending_count"))?;
            write_out_scalar(out_dirty_info, snap.dirty)
                .map_err(|st| (st, "null out_dirty_info"))?;
            write_out_scalar(out_down_versions_len, snap.down_versions.len())
                .map_err(|st| (st, "null out_down_versions_len"))?;
            if !removed {
                return Err((
                    MandrillStatus::MemoryUnderbudget,
                    "out_down_versions_cap too small",
                ));
            }
            if !snap.down_versions.is_empty() {
                if out_down_versions_ptr.is_null() {
                    return Err((MandrillStatus::InvalidArg, "null out_down_versions_ptr"));
                }
                core::ptr::copy_nonoverlapping(
                    snap.down_versions.as_ptr(),
                    out_down_versions_ptr,
                    snap.down_versions.len(),
                );
            }
            Ok(())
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
            let specs = read_migration_specs_v1(migrations_ptr, migration_count)
                .map_err(|st| (st, "invalid migration specs"))?;
            let eff = rt
                .sql
                .make_migrate_recover_effect(pool_id, "", &specs, step_applied != 0)?;
            rt.sql
                .spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_NONE, eff, |_, ()| (0, 0))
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
            let params = read_sql_params(params_ptr, param_count)
                .map_err(|st| (st, "invalid SQL params"))?;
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
            let params = read_sql_params(params_ptr, param_count)
                .map_err(|st| (st, "invalid SQL params"))?;
            let eff = rt.sql.make_pool_query_effect(pool_id, sql_text, params)?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_SQL_ROWSET,
                eff,
                |_, rs_id| (rs_id, 0),
            )
        })
    }
}

/// Submit a non-blocking single-row optional pool query via `SqlClient::first`
/// (`sql! { first; ... }`) onto `EventRing`.
///
/// On row present: `status = Ok`, `resource_id = rowset_id` (1-row rowset), `aux_id = 1`,
/// `flags = MANDRILL_EVENT_FLAG_SQL_ROWSET`.
/// On 0 rows: `status = Ok`, `resource_id = 0`, `aux_id = 0`, `flags = MANDRILL_EVENT_FLAG_NONE`.
///
/// # Safety
/// `runtime`, `sql_ptr`, and `params_ptr..param_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_query_first_async(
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
                .map_err(|st| (st, "invalid SQL first query"))?;
            let params = read_sql_params(params_ptr, param_count)
                .map_err(|st| (st, "invalid SQL params"))?;
            let eff = rt
                .sql
                .make_pool_query_first_effect(pool_id, sql_text, &params)?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_SQL_ROWSET,
                eff,
                |_, opt_rs_id| opt_rs_id.map_or((0, 0), |rs_id| (rs_id, 1)),
            )
        })
    }
}

/// Submit a non-blocking required ordinal-0 scalar pool query via `SqlClient::scalar`
/// (`sql! { scalar; ... }`) onto `EventRing`.
///
/// On row present: `status = Ok`, `resource_id = rowset_id` (1x1 rowset), `aux_id = 0`,
/// `flags = MANDRILL_EVENT_FLAG_SQL_ROWSET`.
/// On 0 rows: `status = NotFound` (`SqlError::RowAbsent`).
///
/// # Safety
/// `runtime`, `sql_ptr`, and `params_ptr..param_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_query_scalar_async(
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
                .map_err(|st| (st, "invalid SQL scalar query"))?;
            let params = read_sql_params(params_ptr, param_count)
                .map_err(|st| (st, "invalid SQL params"))?;
            let eff = rt
                .sql
                .make_pool_query_scalar_effect(pool_id, sql_text, &params)?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_SQL_ROWSET,
                eff,
                |_, rs_id| (rs_id, 0),
            )
        })
    }
}

/// Submit a non-blocking ordered batch of SQL statements via `SqlClient::batch`
/// (`sql! { batch; ... }`) onto `EventRing` using `SqlExecSummary` handoff.
///
/// # Safety
/// `runtime`, `statements_ptr..statement_count`, and (when `param_counts_ptr` is non-null)
/// `param_counts_ptr..statement_count` and `params_ptr..sum(param_counts)` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_exec_batch_async(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    statements_ptr: *const MandrillBorrowedSlice,
    statement_count: usize,
    params_ptr: *const MandrillSqlParam,
    param_counts_ptr: *const usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let statements = read_sql_batch_statements(
                statements_ptr,
                statement_count,
                params_ptr,
                param_counts_ptr,
            )
            .map_err(|st| (st, "invalid SQL batch statements"))?;
            let stmt_count_u64 = u64::try_from(statements.len()).unwrap_or(0);
            let eff = rt.sql.make_pool_exec_batch_effect(pool_id, &statements)?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_SQL_EXEC_SUMMARY,
                eff,
                move |state, summary| {
                    state.store_exec_summary(op_id, summary);
                    (summary.rows_affected, stmt_count_u64)
                },
            )
        })
    }
}

/// Submit a non-blocking atomic prepared SQL batch onto `EventRing`.
///
/// Executes via `PreparedSqlStatementPool`, `PreparedSqlBatchPool`, and `PreparedSqlRowsPool`
/// (`sql! { prepared_batch; ... }` + `sql! { atomic_batch; ... }`) using `SqlExecSummary`
/// handoff. Requires the pool to be opened with `prepared_sessions > 0` in
/// `MandrillSqlPoolOpenConfig`.
///
/// # Safety
/// `runtime`, `statements_ptr..statement_count`, and (when `param_counts_ptr` is non-null)
/// `param_counts_ptr..statement_count` and `params_ptr..sum(param_counts)` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_exec_batch_atomic_async(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    statements_ptr: *const MandrillBorrowedSlice,
    statement_count: usize,
    params_ptr: *const MandrillSqlParam,
    param_counts_ptr: *const usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let statements = read_sql_batch_statements(
                statements_ptr,
                statement_count,
                params_ptr,
                param_counts_ptr,
            )
            .map_err(|st| (st, "invalid SQL atomic batch statements"))?;
            let stmt_count_u64 = u64::try_from(statements.len()).unwrap_or(0);
            let eff = rt
                .sql
                .make_pool_exec_batch_atomic_effect(pool_id, &statements)?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_SQL_EXEC_SUMMARY,
                eff,
                move |state, summary| {
                    state.store_exec_summary(op_id, summary);
                    (summary.rows_affected, stmt_count_u64)
                },
            )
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
            let tx_id = rt.sql.run_sql_sync(eff, "SQL tx begin failed")?;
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
            rt.sql
                .spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_SQL_TX, eff, |_, tx_id| (tx_id, 0))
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
            let params = read_sql_params(params_ptr, param_count)
                .map_err(|st| (st, "invalid SQL params"))?;
            let eff = rt.sql.make_tx_exec_effect(tx_id, sql_text, params)?;
            let summary = rt.sql.run_sql_sync(eff, "SQL tx exec failed")?;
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
            let params = read_sql_params(params_ptr, param_count)
                .map_err(|st| (st, "invalid SQL params"))?;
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
            let params = read_sql_params(params_ptr, param_count)
                .map_err(|st| (st, "invalid SQL params"))?;
            let eff = rt.sql.make_tx_query_effect(tx_id, sql_text, params)?;
            let rs_id = rt.sql.run_sql_sync(eff, "SQL tx query failed")?;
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
            let params = read_sql_params(params_ptr, param_count)
                .map_err(|st| (st, "invalid SQL params"))?;
            let eff = rt.sql.make_tx_query_effect(tx_id, sql_text, params)?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_SQL_ROWSET,
                eff,
                |_, rs_id| (rs_id, 0),
            )
        })
    }
}

/// Open a streaming `effect_sql::NativeCursor` asynchronously onto `EventRing`.
/// Completion delivers `resource_id = cursor_id` with `MANDRILL_EVENT_FLAG_SQL_CURSOR`.
///
/// # Safety
/// `runtime` and `spec_ptr` (and all nested slices/arrays) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_cursor_open_async(
    runtime: *mut MandrillRuntime,
    spec_ptr: *const MandrillSqlCursorOpenSpec,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            if spec_ptr.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillSqlCursorOpenSpec"));
            }
            let spec = &*spec_ptr;
            let sql_text = read_slice_utf8(spec.sql)
                .map_err(|st| (st, "invalid SQL cursor statement"))?;
            let params = read_sql_params(spec.params_ptr, spec.param_count)
                .map_err(|st| (st, "invalid SQL cursor params"))?;
            let eff = rt.sql.make_cursor_open_effect(
                spec.pool_id,
                spec.tx_id,
                sql_text,
                &params,
                spec.max_rows,
            )?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_SQL_CURSOR,
                eff,
                |_, cursor_id| (cursor_id, 0),
            )
        })
    }
}

/// Pull the next single row from a streaming `NativeCursor` onto `EventRing`.
///
/// On row available: `status = Ok`, `resource_id = rowset_id` (1-row rowset), `aux_id = 1`,
/// `flags = MANDRILL_EVENT_FLAG_SQL_ROWSET`.
/// On EOF: `status = Ok`, `resource_id = 0`, `aux_id = 0`, `flags = MANDRILL_EVENT_FLAG_NONE`.
/// On overflow (`max_rows + 1`): `status = RowLimit (18)`.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_cursor_next_async(
    runtime: *mut MandrillRuntime,
    cursor_id: u64,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            let eff = rt.sql.make_cursor_next_effect(cursor_id)?;
            rt.sql.spawn_sql_effect(
                op_id,
                MANDRILL_EVENT_FLAG_SQL_ROWSET,
                eff,
                |_, opt_rs_id| opt_rs_id.map_or((0, 0), |rs_id| (rs_id, 1)),
            )
        })
    }
}

/// Close an open streaming `NativeCursor` synchronously and release its session guard.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_cursor_close(
    runtime: *mut MandrillRuntime,
    cursor_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            rt.sql.cursor_close(rt, cursor_id)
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
            rt.sql.run_sql_sync(eff, "SQL tx settle failed")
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
            rt.sql
                .spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_NONE, eff, |_, ()| (0, 0))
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
            rt.sql.run_sql_sync(eff, "SQL tx settle failed")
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
            rt.sql
                .spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_NONE, eff, |_, ()| (0, 0))
        })
    }
}

/// Submit non-blocking savepoint creation (`Identifier`-validated, `NativeSession::begin_savepoint`).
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
            let name =
                read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid savepoint name"))?;
            let eff = rt
                .sql
                .make_tx_savepoint_effect(tx_id, name, SavepointOp::Create)?;
            rt.sql
                .spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_NONE, eff, |_, ()| (0, 0))
        })
    }
}

/// Submit non-blocking savepoint release (`Identifier`-validated, `NativeSession::commit`).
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
            let name =
                read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid savepoint name"))?;
            let eff = rt
                .sql
                .make_tx_savepoint_effect(tx_id, name, SavepointOp::Release)?;
            rt.sql
                .spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_NONE, eff, |_, ()| (0, 0))
        })
    }
}

/// Submit non-blocking savepoint rollback (`Identifier`-validated, `NativeSession::rollback`).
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
            let name =
                read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid savepoint name"))?;
            let eff = rt
                .sql
                .make_tx_savepoint_effect(tx_id, name, SavepointOp::RollbackTo)?;
            rt.sql
                .spawn_sql_effect(op_id, MANDRILL_EVENT_FLAG_NONE, eff, |_, ()| (0, 0))
        })
    }
}

/// Snapshot redacted `effect_sql::telemetry::SqlObservation` counters atomically.
///
/// # Safety
/// `runtime` and `out_snapshot` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_telemetry_snapshot(
    runtime: *mut MandrillRuntime,
    out_snapshot: *mut MandrillSqlObservationSnapshot,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            write_out_scalar(out_snapshot, rt.sql.telemetry_snapshot())
                .map_err(|st| (st, "null out_snapshot"))
        })
    }
}

/// Verify a migration catalog and SQL query list against an ephemeral `:memory:` Turso DB
/// via real `effect_sql::verifier::SqlVerifier`.
///
/// # Safety
/// `runtime`, `req_ptr` (and all nested slices/arrays), and `out_report` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_verify_catalog(
    runtime: *mut MandrillRuntime,
    req_ptr: *const MandrillSqlVerifyCatalogRequest,
    out_report: *mut MandrillSqlVerificationReport,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Sql, |rt| {
            if req_ptr.is_null() {
                return Err((
                    MandrillStatus::InvalidArg,
                    "null MandrillSqlVerifyCatalogRequest",
                ));
            }
            let req = &*req_ptr;
            if req.verify_reversibility > 1 {
                return Err((MandrillStatus::InvalidArg, "verify_reversibility must be 0 or 1"));
            }
            let journal = read_slice_utf8(req.journal)
                .map_err(|st| (st, "invalid SQL verifier journal"))?;
            let specs = read_migration_specs_v2(req.migrations_ptr, req.migration_count)
                .map_err(|st| (st, "invalid SQL verifier migration specs"))?;
            let queries = read_verification_queries(req.queries_ptr, req.query_count)
                .map_err(|st| (st, "invalid SQL verifier query specs"))?;
            let report = crate::sql::SqlState::verify_catalog(
                rt,
                journal,
                &specs,
                queries,
                req.verify_reversibility == 1,
            )?;
            write_out_scalar(out_report, report).map_err(|st| (st, "null out_report"))
        })
    }
}
