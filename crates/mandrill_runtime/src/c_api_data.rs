//! Zero-JSON C-ABI entrypoints for `crates/effect_sql` (`sql`), `crates/effect_server_identity`
//! (`identity`), `crates/effect_cms` (`cms`), and `crates/effect_otel` + `crates/effect_tracing` (`otel`).

use crate::abi::{
    MandrillCmsCapabilityKind, MandrillCmsResourceSpec, MandrillEvent, MandrillEventKind,
    MandrillHeaderPair, MandrillIdentityAuthCtx, MandrillOtelSpanSpec, MandrillRuntime,
    MandrillSqlCell, MandrillSqlMigrationSpec, MandrillSqlParam, MandrillStatus,
};
use crate::c_api_core::{borrow_runtime, read_bytes, read_utf8, write_out_bytes};
use crate::cms::{CmsPageKind, CmsSitemapEntryInput, CmsSubsystemState, OwnedCmsResourceSpec};
use crate::event_ring::EventRing;
use crate::identity::{IdentityAuthorizeRequest, IdentityRuntimeConfig};
use crate::sql::{OwnedMigrationSpec, OwnedSqlParam, SqlExecTarget, tx_mode_from_u32};
use effect_cms::seo::SEOProps;
use native_interop::catch_ffi;
use std::fmt::Write as _;
use std::sync::Arc;

/// Helper to read a slice of [`MandrillSqlParam`] into owned parameters.
///
/// # Safety
/// When `count > 0`, `ptr` must be readable for `count` elements with valid borrowed slices.
unsafe fn read_sql_params(
    ptr: *const MandrillSqlParam,
    count: usize,
) -> Result<Vec<OwnedSqlParam>, MandrillStatus> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: validated non-null above.
    let slice = unsafe { core::slice::from_raw_parts(ptr, count) };
    // SAFETY: caller guarantees valid borrowed slices inside each `MandrillSqlParam`.
    unsafe { OwnedSqlParam::from_abi_slice(slice) }
}

/// Helper to read a slice of [`MandrillSqlMigrationSpec`] into owned migration specs.
///
/// # Safety
/// When `count > 0`, `ptr` must be readable for `count` elements with valid borrowed slices.
unsafe fn read_migrations(
    ptr: *const MandrillSqlMigrationSpec,
    count: usize,
) -> Result<Vec<OwnedMigrationSpec>, MandrillStatus> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: validated non-null above.
    let slice = unsafe { core::slice::from_raw_parts(ptr, count) };
    // SAFETY: caller guarantees valid borrowed slices inside each migration spec.
    unsafe { OwnedMigrationSpec::from_abi_slice(slice) }
}

// ---------------------------------------------------------------------------
// `crates/effect_sql` + `sqlx_turso` MVCC Entrypoints
// ---------------------------------------------------------------------------

/// Open a Turso MVCC connection pool (`enable_mvcc != 0` enables `journal_mode = 'mvcc'`).
///
/// # Safety
/// `runtime`, `url_ptr`, and `out_pool_id` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_pool_open(
    runtime: *mut MandrillRuntime,
    url_ptr: *const u8,
    url_len: usize,
    max_connections: u32,
    enable_mvcc: u32,
    out_pool_id: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_pool_id.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Ok(url) = (unsafe { read_utf8(url_ptr, url_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        match inner
            .sql
            .open_pool(rt, url, max_connections, enable_mvcc != 0)
        {
            Ok(id) => {
                // SAFETY: `out_pool_id` checked non-null.
                unsafe {
                    out_pool_id.write(id);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err((status, _)) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Close an open Turso SQL pool cleanly.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_pool_close(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let sql = Arc::clone(&inner.sql);
        Ok(rt.block_on(async move { sql.close_pool_async(pool_id).await }).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Apply all pending forward migrations via `effect_sql::SqlMigrator`.
///
/// # Safety
/// `runtime` and `migrations_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_up(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    migrations_ptr: *const MandrillSqlMigrationSpec,
    migration_count: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(specs) = (unsafe { read_migrations(migrations_ptr, migration_count) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let sql = Arc::clone(&inner.sql);
        Ok(match rt.block_on(async move { sql.migrate_up_now(pool_id, &specs).await }) {
            Ok(_) => MandrillStatus::Ok.as_i32(),
            Err(status) => status.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Revert trailing reversible migrations down to `target_version` via `effect_sql::SqlMigrator`.
///
/// # Safety
/// `runtime` and `migrations_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_down(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    migrations_ptr: *const MandrillSqlMigrationSpec,
    migration_count: usize,
    target_version: i64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(specs) = (unsafe { read_migrations(migrations_ptr, migration_count) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let sql = Arc::clone(&inner.sql);
        Ok(match rt.block_on(async move {
            sql.migrate_down_to_version_now(pool_id, &specs, target_version)
                .await
        }) {
            Ok(_) => MandrillStatus::Ok.as_i32(),
            Err(status) => status.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Begin a Turso transaction in typed `tx_mode` (`BEGIN CONCURRENT` / `DEFERRED` / `IMMEDIATE` / `EXCLUSIVE`).
///
/// # Safety
/// `runtime` and `out_tx_id` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_begin(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    tx_mode: u32,
    out_tx_id: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_tx_id.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Ok(mode) = tx_mode_from_u32(tx_mode) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let sql = Arc::clone(&inner.sql);
        match rt.block_on(async move { sql.tx_begin_now(pool_id, mode).await }) {
            Ok(id) => {
                // SAFETY: `out_tx_id` checked non-null.
                unsafe {
                    out_tx_id.write(id);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit a non-blocking async Turso transaction begin onto `EventRing` (`SqlOpComplete`).
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_begin_async(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    tx_mode: u32,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(mode) = tx_mode_from_u32(tx_mode) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner.sql.tx_begin_async(env, rt, pool_id, mode, op_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Execute parameterized DML/DDL on an active Turso transaction `tx_id`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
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
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(query_text) = (unsafe { read_utf8(sql_ptr, sql_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(params) = (unsafe { read_sql_params(params_ptr, param_count) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let sql = Arc::clone(&inner.sql);
        let owned_sql = query_text.to_owned();
        match rt.block_on(async move { sql.tx_exec_now(tx_id, owned_sql, &params).await }) {
            Ok(affected) => {
                if !out_rows_affected.is_null() {
                    // SAFETY: checked non-null.
                    unsafe {
                        out_rows_affected.write(affected);
                    }
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Execute a parameterized SQL query on `tx_id`, returning an owned `rowset_id`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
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
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_rowset_id.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Ok(query_text) = (unsafe { read_utf8(sql_ptr, sql_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(params) = (unsafe { read_sql_params(params_ptr, param_count) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let sql = Arc::clone(&inner.sql);
        let owned_sql = query_text.to_owned();
        match rt.block_on(async move { sql.tx_query_now(tx_id, owned_sql, &params).await }) {
            Ok(rowset_id) => {
                // SAFETY: `out_rowset_id` checked non-null.
                unsafe {
                    out_rowset_id.write(rowset_id);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Query `(row_count, col_count)` for an open `rowset_id`.
///
/// # Safety
/// `runtime`, `out_rows`, and `out_cols` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_rowset_dims(
    runtime: *mut MandrillRuntime,
    rowset_id: u64,
    out_rows: *mut u32,
    out_cols: *mut u32,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_rows.is_null() || out_cols.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        match inner.sql.rowset(rowset_id) {
            Ok(rs) => {
                let rows = u32::try_from(rs.row_count()).unwrap_or(u32::MAX);
                let cols = u32::try_from(rs.col_count()).unwrap_or(u32::MAX);
                // SAFETY: pointers validated non-null.
                unsafe {
                    out_rows.write(rows);
                    out_cols.write(cols);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Read zero-JSON [`MandrillSqlCell`] at `(row_index, col_index)` inside `rowset_id`.
///
/// # Safety
/// `runtime` and `out_cell` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_rowset_cell(
    runtime: *mut MandrillRuntime,
    rowset_id: u64,
    row_index: u32,
    col_index: u32,
    out_cell: *mut MandrillSqlCell,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_cell.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let rs = match inner.sql.rowset(rowset_id) {
            Ok(r) => r,
            Err(status) => return Ok(status.as_i32()),
        };
        let r = usize::try_from(row_index).unwrap_or(usize::MAX);
        let c = usize::try_from(col_index).unwrap_or(usize::MAX);
        rs.cell(r, c).map_or_else(
            || Ok(MandrillStatus::NotFound.as_i32()),
            |cell| {
                // SAFETY: `out_cell` validated non-null.
                unsafe {
                    out_cell.write(cell);
                }
                Ok(MandrillStatus::Ok.as_i32())
            },
        )
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Release an owned `SqlRowSet` handle.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_rowset_release(
    runtime: *mut MandrillRuntime,
    rowset_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(inner.sql.rowset_release(rowset_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Commit an active Turso transaction (preserving `CommitOutcomeUnknown` & MVCC `Conflict`).
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_commit(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let sql = Arc::clone(&inner.sql);
        Ok(rt.block_on(async move { sql.tx_commit_now(tx_id).await }).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Roll back an active Turso transaction asynchronously and release its connection.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_rollback(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let sql = Arc::clone(&inner.sql);
        Ok(rt.block_on(async move { sql.tx_rollback_now(tx_id).await }).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// `crates/effect_server_identity` + `identity_rs` Entrypoints
// ---------------------------------------------------------------------------

/// Initialize `identity_rs` Turso stores, signing key, and session/antiforgery tables.
///
/// # Safety
/// `runtime` and `cookie_key_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_init(
    runtime: *mut MandrillRuntime,
    sql_pool_id: u64,
    cookie_key_ptr: *const u8,
    cookie_key_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(key_bytes) = (unsafe { read_bytes(cookie_key_ptr, cookie_key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let pool = match inner.sql.get_pool(sql_pool_id) {
            Ok(p) => p,
            Err(st) => return Ok(st.as_i32()),
        };
        // Explicit PBKDF2 / concurrency / TTL policy derived from NIST SP 800-132 & OWASP baselines.
        let password_concurrency = core::num::NonZeroUsize::MIN.saturating_add(15);
        let challenge_capacity = core::num::NonZeroUsize::MIN.saturating_add(63);
        let cfg = IdentityRuntimeConfig {
            signing_key: key_bytes.to_vec(),
            pbkdf2_iterations: 10_000,
            password_concurrency,
            challenge_capacity,
            session_ttl_secs: 86_400,
            recent_auth_window_secs: 900,
            auth_cookie_name: String::from("mandrill_auth"),
            session_cookie_name: String::from("mandrill_session"),
            cookie_secure: false,
            lockout_on_failure: false,
            allow_cli_seed: true,
        };
        let id_state = Arc::clone(&inner.identity);
        Ok(match rt.block_on(async move { id_state.initialize_async(pool, cfg).await }) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Register a new unprivileged user account via `identity_rs` (never self-mints admin roles).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_signup(
    runtime: *mut MandrillRuntime,
    email_ptr: *const u8,
    email_len: usize,
    password_ptr: *const u8,
    password_len: usize,
    out_user_id_ptr: *mut u8,
    out_user_id_cap: usize,
    out_user_id_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(email) = (unsafe { read_utf8(email_ptr, email_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(password) = (unsafe { read_utf8(password_ptr, password_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let username_owned = email.to_owned();
        let email_opt = email.contains('@').then(|| email.to_owned());
        let pass_owned = password.to_owned();
        match rt.block_on(async move {
            id_state
                .signup_async(&username_owned, email_opt.as_deref(), &pass_owned)
                .await
        }) {
            Ok(outcome) => Ok(unsafe {
                write_out_bytes(
                    outcome.user_id.as_bytes(),
                    out_user_id_ptr,
                    out_user_id_cap,
                    out_user_id_len,
                )
            }
            .as_i32()),
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Authenticate credentials via `identity_rs` and issue an authenticated/encrypted session cookie.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_login(
    runtime: *mut MandrillRuntime,
    email_ptr: *const u8,
    email_len: usize,
    password_ptr: *const u8,
    password_len: usize,
    out_cookie_ptr: *mut u8,
    out_cookie_cap: usize,
    out_cookie_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(email) = (unsafe { read_utf8(email_ptr, email_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(password) = (unsafe { read_utf8(password_ptr, password_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let email_owned = email.to_owned();
        let pass_owned = password.to_owned();
        match rt.block_on(async move { id_state.login_async(&email_owned, &pass_owned, false).await }) {
            Ok(outcome) => {
                let cookie_str = outcome.set_cookie.as_deref().unwrap_or("");
                Ok(unsafe {
                    write_out_bytes(
                        cookie_str.as_bytes(),
                        out_cookie_ptr,
                        out_cookie_cap,
                        out_cookie_len,
                    )
                }
                .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Verify an authenticated cookie against live DB session & `effect_identity_role_claims`.
///
/// # Safety
/// `runtime`, `cookie_ptr`, and `out_ctx` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_authenticate_cookie(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    out_ctx: *mut MandrillIdentityAuthCtx,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_ctx.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Ok(cookie) = (unsafe { read_utf8(cookie_ptr, cookie_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let cookie_owned = cookie.to_owned();
        match rt.block_on(async move {
            id_state
                .authenticate_request_async(&cookie_owned, "GET", "/")
                .await
        }) {
            Ok(outcome) => {
                // Retain outcome inside `IdentitySubsystemState` so borrowed slices in `out_ctx`
                // stay valid until runtime teardown (0-leak cleared on `identity.clear_all()`).
                let stored_ctx = {
                    let uid = inner.event_payloads.insert(outcome.user_id.into_bytes());
                    let stamp = inner
                        .event_payloads
                        .insert(outcome.concurrency_stamp.into_bytes());
                    let csrf = inner.event_payloads.insert(outcome.csrf_token.into_bytes());
                    MandrillIdentityAuthCtx {
                        is_authenticated: u32::from(outcome.is_authenticated),
                        grant_mask: outcome.grant_mask,
                        policy_revision: outcome.policy_revision,
                        user_id: native_interop::BorrowedSlice {
                            data: uid.1,
                            length: usize::try_from(uid.2).unwrap_or(0),
                        },
                        concurrency_stamp: native_interop::BorrowedSlice {
                            data: stamp.1,
                            length: usize::try_from(stamp.2).unwrap_or(0),
                        },
                        csrf_token: native_interop::BorrowedSlice {
                            data: csrf.1,
                            length: usize::try_from(csrf.2).unwrap_or(0),
                        },
                    }
                };
                // SAFETY: `out_ctx` validated non-null.
                unsafe {
                    out_ctx.write(stored_ctx);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Grant a role and permission claim in `effect_identity_role_claims` and assign it to `user_id`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_grant_role_claim(
    runtime: *mut MandrillRuntime,
    user_id_ptr: *const u8,
    user_id_len: usize,
    role_ptr: *const u8,
    role_len: usize,
    permission_ptr: *const u8,
    permission_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(user_id) = (unsafe { read_utf8(user_id_ptr, user_id_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(role) = (unsafe { read_utf8(role_ptr, role_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(perm) = (unsafe { read_utf8(permission_ptr, permission_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let (u, r, p) = (user_id.to_owned(), role.to_owned(), perm.to_owned());
        Ok(rt
            .block_on(async move {
                if let Err(st) = id_state.seed_role_and_claims_async(&r, &[p]).await {
                    return st;
                }
                match id_state.ensure_user_in_role_async(&u, &r).await {
                    Ok(()) => MandrillStatus::Ok,
                    Err(st) => st,
                }
            })
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Revoke `role` from `user_id` in DB, bumping `policy_revision` for live TOCTOU enforcement.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_revoke_role_claim(
    runtime: *mut MandrillRuntime,
    user_id_ptr: *const u8,
    user_id_len: usize,
    role_ptr: *const u8,
    role_len: usize,
    permission_ptr: *const u8,
    permission_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(user_id) = (unsafe { read_utf8(user_id_ptr, user_id_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(role) = (unsafe { read_utf8(role_ptr, role_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(_perm) = (unsafe { read_utf8(permission_ptr, permission_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let (u, r) = (user_id.to_owned(), role.to_owned());
        Ok(rt
            .block_on(async move {
                let stamp = match id_state.user_concurrency_stamp_async(&u).await {
                    Ok(s) => s,
                    Err(st) => return st,
                };
                match id_state.revoke_user_role_async(&u, &stamp, &r).await {
                    Ok(_) => MandrillStatus::Ok,
                    Err(st) => st,
                }
            })
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Perform live DB TOCTOU `policy_revision` + `effect_identity_role_claims` permission check.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_check_permission(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    permission_ptr: *const u8,
    permission_len: usize,
    expected_min_revision: u64,
    out_live_revision: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(cookie) = (unsafe { read_utf8(cookie_ptr, cookie_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(perm) = (unsafe { read_utf8(permission_ptr, permission_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let (c_owned, p_owned) = (cookie.to_owned(), perm.to_owned());
        let (status, live_rev) = rt.block_on(async move {
            let auth = match id_state
                .authenticate_request_async(&c_owned, "GET", "/")
                .await
            {
                Ok(a) => a,
                Err(st) => return (st, 0_u64),
            };
            let live_rev = auth.policy_revision;
            let expected_rev = if expected_min_revision == 0 {
                live_rev
            } else {
                expected_min_revision
            };
            let req = IdentityAuthorizeRequest {
                user_id: auth.user_id,
                expected_revision: expected_rev,
                required_permission: Some(p_owned),
                required_role: None,
                require_recent_auth: false,
                method: String::from("GET"),
                uri: String::from("/"),
                session_id: Some(auth.session_id),
                csrf_token: None,
            };
            match id_state.authorize_live_async(&req).await {
                Ok(rev) => (MandrillStatus::Ok, rev),
                Err(st) => (st, live_rev),
            }
        });
        if !out_live_revision.is_null() {
            // SAFETY: checked non-null above.
            unsafe {
                out_live_revision.write(live_rev);
            }
        }
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Mint a method+URI-bound `ProtectedRequestGrant` CSRF token for the authenticated session.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_mint_csrf(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    method_ptr: *const u8,
    method_len: usize,
    uri_ptr: *const u8,
    uri_len: usize,
    out_token_ptr: *mut u8,
    out_token_cap: usize,
    out_token_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(cookie) = (unsafe { read_utf8(cookie_ptr, cookie_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(method) = (unsafe { read_utf8(method_ptr, method_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(uri) = (unsafe { read_utf8(uri_ptr, uri_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let (c, m, u) = (cookie.to_owned(), method.to_owned(), uri.to_owned());
        match rt.block_on(async move {
            let auth = id_state.authenticate_request_async(&c, &m, &u).await?;
            id_state
                .issue_csrf_token_async(&auth.session_id, &auth.user_id, &m, &u)
                .await
        }) {
            Ok(token) => Ok(unsafe {
                write_out_bytes(
                    token.as_bytes(),
                    out_token_ptr,
                    out_token_cap,
                    out_token_len,
                )
            }
            .as_i32()),
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Verify a method+URI-bound `ProtectedRequestGrant` CSRF token against the authenticated session.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_verify_csrf(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    method_ptr: *const u8,
    method_len: usize,
    uri_ptr: *const u8,
    uri_len: usize,
    token_ptr: *const u8,
    token_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(cookie) = (unsafe { read_utf8(cookie_ptr, cookie_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(method) = (unsafe { read_utf8(method_ptr, method_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(uri) = (unsafe { read_utf8(uri_ptr, uri_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(token) = (unsafe { read_utf8(token_ptr, token_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let (cookie_owned, method_owned, uri_owned, token_owned) = (
            cookie.to_owned(),
            method.to_owned(),
            uri.to_owned(),
            token.to_owned(),
        );
        Ok(rt
            .block_on(async move {
                let auth = match id_state
                    .authenticate_request_async(&cookie_owned, &method_owned, &uri_owned)
                    .await
                {
                    Ok(auth_ctx) => auth_ctx,
                    Err(st) => return st,
                };
                let req = IdentityAuthorizeRequest {
                    user_id: auth.user_id,
                    expected_revision: auth.policy_revision,
                    required_permission: None,
                    required_role: None,
                    require_recent_auth: false,
                    method: method_owned,
                    uri: uri_owned,
                    session_id: Some(auth.session_id),
                    csrf_token: Some(token_owned),
                };
                match id_state.authorize_live_async(&req).await {
                    Ok(_) => MandrillStatus::Ok,
                    Err(st) => st,
                }
            })
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// `crates/effect_cms` (`maud`-free on `effect_html` + `@ui-sdk/web`) Entrypoints
// ---------------------------------------------------------------------------

/// Register a CMS resource definition and its synced `identity_rs` permission prefix.
///
/// # Safety
/// `runtime` and `spec` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_register_resource(
    runtime: *mut MandrillRuntime,
    spec: *const MandrillCmsResourceSpec,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if spec.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: `spec` non-null; caller guarantees valid borrowed slices during call.
        let Ok(owned) = (unsafe { OwnedCmsResourceSpec::from_abi(&*spec) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(match inner.cms.register_resource(owned) {
            Ok(_) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Request a CMS list page render asynchronously on Tokio.
///
/// Dispatches reverse `CmsCapabilityCall(QueryList)` onto `EventRing` (ZERO Tokio -> SBCL
/// callbacks), awaits SBCL completion, renders the canonical `effect_cms` `@ui-sdk/web` page
/// (or registered `SharedHtml` override), and emits `CmsReplyComplete`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_request_list_page(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    kind_ptr: *const u8,
    kind_len: usize,
    locale_ptr: *const u8,
    locale_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if !inner.cms.is_enabled() {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        }
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(locale) = (unsafe { read_utf8(locale_ptr, locale_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(queue) = env.event_ring.try_clone_queue() else {
            return Ok(MandrillStatus::NoSlot.as_i32());
        };
        let cms = Arc::clone(&inner.cms);
        let env_clone = Arc::clone(env);
        let payloads = Arc::clone(&inner.event_payloads);
        let kind_owned = kind.to_owned();
        let locale_owned = locale.to_owned();
        let spawn_st = env.spawn_tracked(rt, async move {
            let cap_res = cms
                .dispatch_capability_call(
                    &env_clone.event_ring,
                    MandrillCmsCapabilityKind::QueryList,
                    &kind_owned,
                    locale_owned.into_bytes(),
                )
                .await;
            let event = match cap_res {
                Ok(_consumer_rows) => {
                    match cms.render_registered_canonical_page(
                        &kind_owned,
                        CmsPageKind::List,
                        "",
                        "csrf_token",
                        "_csrf",
                    ) {
                        Ok(rendered_html) => {
                            let (res_id, ptr, len) = payloads.insert(rendered_html.into_bytes());
                            MandrillEvent {
                                kind: MandrillEventKind::CmsReplyComplete as u32,
                                status: MandrillStatus::Ok.as_i32(),
                                op_id,
                                resource_id: res_id,
                                aux_id: 0,
                                flags: 0,
                                payload_len: len,
                                payload_ptr: ptr,
                                trace_id_hi: 0,
                                trace_id_lo: 0,
                            }
                        }
                        Err(st) => MandrillEvent {
                            kind: MandrillEventKind::CmsReplyComplete as u32,
                            status: st.as_i32(),
                            op_id,
                            resource_id: 0,
                            aux_id: 0,
                            flags: 0,
                            payload_len: 0,
                            payload_ptr: core::ptr::null(),
                            trace_id_hi: 0,
                            trace_id_lo: 0,
                        },
                    }
                }
                Err(st) => MandrillEvent {
                    kind: MandrillEventKind::CmsReplyComplete as u32,
                    status: st.as_i32(),
                    op_id,
                    resource_id: 0,
                    aux_id: 0,
                    flags: 0,
                    payload_len: 0,
                    payload_ptr: core::ptr::null(),
                    trace_id_hi: 0,
                    trace_id_lo: 0,
                },
            };
            let _ = EventRing::push_async(queue, event).await;
        });
        Ok(spawn_st.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Complete a pending reverse `CmsCapabilityCall` from an SBCL `sb-thread` worker.
///
/// # Safety
/// `runtime` and `payload_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_complete_capability_call(
    runtime: *mut MandrillRuntime,
    call_id: u64,
    status: i32,
    payload_ptr: *const u8,
    payload_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(bytes) = (unsafe { read_bytes(payload_ptr, payload_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let mapped_status = if status == MandrillStatus::Ok.as_i32() {
            MandrillStatus::Ok
        } else {
            MandrillStatus::ProtocolError
        };
        Ok(inner
            .cms
            .complete_capability_call(call_id, mapped_status, bytes.to_vec())
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Freeze `sink_id` into a `crates/effect_html::SharedHtml` override for CMS list page `kind`
/// (consuming & releasing `sink_id`).
///
/// # Safety
/// `runtime` and `kind_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_set_page_override(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    sink_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if let Err(st) = html.sink_close_pending_open_tag(sink_id) {
            return Ok(st.as_i32());
        }
        let shared_id = match html.sink_freeze_shared(sink_id) {
            Ok(id) => id,
            Err(st) => return Ok(st.as_i32()),
        };
        let Some(shared) = html.shared_html_get(shared_id) else {
            return Ok(MandrillStatus::NotFound.as_i32());
        };
        let _ = html.shared_html_release(shared_id);
        let _ = html.sink_release(sink_id);
        Ok(inner
            .cms
            .set_page_override(kind, CmsPageKind::List, shared)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// `crates/effect_otel` + `crates/effect_tracing` Entrypoints
// ---------------------------------------------------------------------------

/// Start a W3C `TraceContext` span (parsing optional parent `traceparent` or minting fresh CSPRNG IDs).
///
/// # Safety
/// All pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_span_start(
    runtime: *mut MandrillRuntime,
    spec: *const MandrillOtelSpanSpec,
    out_span_handle: *mut u64,
    out_trace_id_hi: *mut u64,
    out_trace_id_lo: *mut u64,
    out_span_id: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if spec.is_null() || out_span_handle.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: `spec` non-null; caller guarantees valid borrowed slices during call.
        match unsafe { inner.otel.span_start(&*spec) } {
            Ok(started) => {
                // SAFETY: pointers checked non-null before write.
                unsafe {
                    out_span_handle.write(started.handle);
                    if !out_trace_id_hi.is_null() {
                        out_trace_id_hi.write(started.trace_id_hi);
                    }
                    if !out_trace_id_lo.is_null() {
                        out_trace_id_lo.write(started.trace_id_lo);
                    }
                    if !out_span_id.is_null() {
                        out_span_id.write(started.span_id);
                    }
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Attach a key/value attribute to a live `OTel` span handle.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_span_set_attr(
    runtime: *mut MandrillRuntime,
    span_handle: u64,
    key_ptr: *const u8,
    key_len: usize,
    val_ptr: *const u8,
    val_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(val) = (unsafe { read_utf8(val_ptr, val_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(inner.otel.span_set_attr(span_handle, key, val).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Format W3C `traceparent` header (`00-<trace>-<span>-<flags>`) for a live span handle.
///
/// # Safety
/// All output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_span_traceparent(
    runtime: *mut MandrillRuntime,
    span_handle: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.otel.span_traceparent(span_handle) {
            Ok(tp) => {
                Ok(unsafe { write_out_bytes(tp.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Finish a live `OTel` span handle with `status_code`.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_span_end(
    runtime: *mut MandrillRuntime,
    span_handle: u64,
    status_code: i32,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let otel_code: u32 = if status_code == MandrillStatus::Ok.as_i32() {
            1
        } else {
            2
        };
        Ok(inner.otel.span_end(span_handle, otel_code).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit an async `OTel` flush emitting `MandrillEventKind::OtelFlushComplete` onto `EventRing`.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_submit_flush(
    runtime: *mut MandrillRuntime,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner.otel.flush_async(env, rt, op_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// Extended Async SQL, Identity Session/Logout, CMS Utility & OTel Event Exports
// ---------------------------------------------------------------------------

/// Submit an async Turso savepoint creation (`SAVEPOINT <name>`) onto `EventRing`.
///
/// # Safety
/// `runtime` and `name_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_savepoint_async(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
    name_ptr: *const u8,
    name_len: usize,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner
            .sql
            .tx_savepoint_async(env, rt, tx_id, name.to_owned(), op_id)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit an async Turso savepoint release (`RELEASE SAVEPOINT <name>`) onto `EventRing`.
///
/// # Safety
/// `runtime` and `name_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_release_savepoint_async(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
    name_ptr: *const u8,
    name_len: usize,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner
            .sql
            .tx_release_savepoint_async(env, rt, tx_id, name.to_owned(), op_id)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit an async Turso savepoint rollback (`ROLLBACK TO SAVEPOINT <name>`) onto `EventRing`.
///
/// # Safety
/// `runtime` and `name_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_rollback_to_savepoint_async(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
    name_ptr: *const u8,
    name_len: usize,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner
            .sql
            .tx_rollback_to_savepoint_async(env, rt, tx_id, name.to_owned(), op_id)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit a non-blocking async SQL DML/DDL statement on `tx_id` onto `EventRing`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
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
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(query_text) = (unsafe { read_utf8(sql_ptr, sql_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(params) = (unsafe { read_sql_params(params_ptr, param_count) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner
            .sql
            .exec_async(
                env,
                rt,
                SqlExecTarget::Transaction(tx_id),
                query_text.to_owned(),
                params,
                op_id,
            )
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit a non-blocking async SQL query on `tx_id` onto `EventRing`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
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
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(query_text) = (unsafe { read_utf8(sql_ptr, sql_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(params) = (unsafe { read_sql_params(params_ptr, param_count) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner
            .sql
            .query_async(
                env,
                rt,
                SqlExecTarget::Transaction(tx_id),
                query_text.to_owned(),
                params,
                op_id,
            )
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit a non-blocking async Turso transaction commit onto `EventRing`.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_commit_async(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointer.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner.sql.tx_commit_async(env, rt, tx_id, op_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit a non-blocking async Turso transaction rollback onto `EventRing`.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_tx_rollback_async(
    runtime: *mut MandrillRuntime,
    tx_id: u64,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointer.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner.sql.tx_rollback_async(env, rt, tx_id, op_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit an async migration plan inspection (`SqlMigrator::plan_up` / `inspect_dirty`).
///
/// # Safety
/// `runtime` and `migrations_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_plan_async(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    migrations_ptr: *const MandrillSqlMigrationSpec,
    migration_count: usize,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(specs) = (unsafe { read_migrations(migrations_ptr, migration_count) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner
            .sql
            .migrate_plan_async(env, rt, pool_id, specs, op_id)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit an async dirty migration recovery (`SqlMigrator::recover`) with explicit operator decision.
///
/// # Safety
/// `runtime` and `migrations_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_recover_async(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    migrations_ptr: *const MandrillSqlMigrationSpec,
    migration_count: usize,
    step_applied: u32,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(specs) = (unsafe { read_migrations(migrations_ptr, migration_count) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner
            .sql
            .migrate_recover_async(env, rt, pool_id, specs, step_applied != 0, op_id)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Revoke an active `identity_rs` session and emit a clearing `Set-Cookie` header.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_logout(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    out_cookie_ptr: *mut u8,
    out_cookie_cap: usize,
    out_cookie_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(cookie) = (unsafe { read_utf8(cookie_ptr, cookie_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let owned = cookie.to_owned();
        match rt.block_on(async move { id_state.logout_async(&owned).await }) {
            Ok(clear_hdr) => Ok(unsafe {
                write_out_bytes(
                    clear_hdr.as_bytes(),
                    out_cookie_ptr,
                    out_cookie_cap,
                    out_cookie_len,
                )
            }
            .as_i32()),
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Push a flash message onto the Encrypt-then-MAC session cookie and return the new `Set-Cookie`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_session_flash_push(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    msg_ptr: *const u8,
    msg_len: usize,
    out_cookie_ptr: *mut u8,
    out_cookie_cap: usize,
    out_cookie_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(cookie) = (unsafe { read_utf8(cookie_ptr, cookie_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(msg) = (unsafe { read_utf8(msg_ptr, msg_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let raw_opt = (!cookie.is_empty()).then_some(cookie);
        match inner.identity.session_flash_push(raw_opt, msg) {
            Ok(set_cookie) => Ok(unsafe {
                write_out_bytes(
                    set_cookie.as_bytes(),
                    out_cookie_ptr,
                    out_cookie_cap,
                    out_cookie_len,
                )
            }
            .as_i32()),
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Pop the oldest flash message (FIFO) from the Encrypt-then-MAC session cookie.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_session_flash_pop(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    out_msg_ptr: *mut u8,
    out_msg_cap: usize,
    out_msg_len: *mut usize,
    out_cookie_ptr: *mut u8,
    out_cookie_cap: usize,
    out_cookie_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(cookie) = (unsafe { read_utf8(cookie_ptr, cookie_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.identity.session_flash_pop(cookie) {
            Ok((popped, set_cookie)) => {
                let msg_bytes = popped.as_deref().unwrap_or("").as_bytes();
                let st_m =
                    unsafe { write_out_bytes(msg_bytes, out_msg_ptr, out_msg_cap, out_msg_len) };
                if st_m != MandrillStatus::Ok {
                    return Ok(st_m.as_i32());
                }
                Ok(unsafe {
                    write_out_bytes(
                        set_cookie.as_bytes(),
                        out_cookie_ptr,
                        out_cookie_cap,
                        out_cookie_len,
                    )
                }
                .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Peek the oldest flash message (FIFO) from the Encrypt-then-MAC session cookie WITHOUT
/// re-encrypting or modifying the cookie (`NotFound` if empty or invalid).
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_session_flash_peek(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    out_msg_ptr: *mut u8,
    out_msg_cap: usize,
    out_msg_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(cookie) = (unsafe { read_utf8(cookie_ptr, cookie_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.identity.session_flash_peek(cookie) {
            Ok(msg) => {
                // SAFETY: caller guarantees output buffer validity.
                Ok(unsafe { write_out_bytes(msg.as_bytes(), out_msg_ptr, out_msg_cap, out_msg_len) }
                    .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Sanitize untrusted HTML via `crates/effect_cms::content::sanitize_html` (`html5ever`).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_sanitize_html(
    runtime: *mut MandrillRuntime,
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(raw) = (unsafe { read_utf8(raw_ptr, raw_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.sanitize_html(raw) {
            Ok(clean) => {
                Ok(unsafe { write_out_bytes(clean.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Validate an IANA time-zone identifier via `crates/effect_cms::temporal` (`chrono-tz`).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_validate_timezone(
    runtime: *mut MandrillRuntime,
    tz_ptr: *const u8,
    tz_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(tz) = (unsafe { read_utf8(tz_ptr, tz_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.validate_timezone(tz) {
            Ok(canon) => {
                Ok(unsafe { write_out_bytes(canon.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Render a canonical `maud`-free `effect_cms` `@ui-sdk/web` page (`0=List,1=Detail,2=Form,3=Dashboard`).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_render_canonical_page(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    page_kind: u32,
    title_ptr: *const u8,
    title_len: usize,
    csrf_ptr: *const u8,
    csrf_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(title) = (unsafe { read_utf8(title_ptr, title_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(csrf) = (unsafe { read_utf8(csrf_ptr, csrf_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let pk = match page_kind {
            0 => CmsPageKind::List,
            1 => CmsPageKind::Detail,
            2 => CmsPageKind::Form,
            3 => CmsPageKind::Dashboard,
            _ => return Ok(MandrillStatus::InvalidArg.as_i32()),
        };
        match inner
            .cms
            .render_registered_canonical_page(kind, pk, title, csrf, "_csrf")
        {
            Ok(html_str) => {
                Ok(unsafe { write_out_bytes(html_str.as_bytes(), out_ptr, out_cap, out_len) }
                    .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Record a named event on a live `OTel` span handle.
///
/// # Safety
/// `runtime` and `name_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_span_add_event(
    runtime: *mut MandrillRuntime,
    span_handle: u64,
    name_ptr: *const u8,
    name_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(inner.otel.span_add_event(span_handle, name).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Emit a trace-correlated bounded structured log record through `tracing` & `effect_otel`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_log_emit(
    runtime: *mut MandrillRuntime,
    level: u32,
    target_ptr: *const u8,
    target_len: usize,
    msg_ptr: *const u8,
    msg_len: usize,
    trace_id_hi: u64,
    trace_id_lo: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(target) = (unsafe { read_utf8(target_ptr, target_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(msg) = (unsafe { read_utf8(msg_ptr, msg_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(inner
            .otel
            .log_emit(level, target, msg, trace_id_hi, trace_id_lo)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// Complete SQL Pool/RowSet/Migration Async C-ABI Entrypoints
// ---------------------------------------------------------------------------

/// Copy column name at `col_index` for an open `rowset_id` into `out_ptr`.
///
/// # Safety
/// All pointers must be valid for their declared capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_rowset_col_name(
    runtime: *mut MandrillRuntime,
    rowset_id: u64,
    col_index: u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let rs = match inner.sql.rowset(rowset_id) {
            Ok(r) => r,
            Err(status) => return Ok(status.as_i32()),
        };
        let c = usize::try_from(col_index).unwrap_or(usize::MAX);
        rs.col_name(c).map_or_else(
            || Ok(MandrillStatus::NotFound.as_i32()),
            |name| {
                Ok(unsafe { write_out_bytes(name.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            },
        )
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit a non-blocking async SQL DML/DDL statement directly on `pool_id` onto `EventRing`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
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
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(query_text) = (unsafe { read_utf8(sql_ptr, sql_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(params) = (unsafe { read_sql_params(params_ptr, param_count) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner
            .sql
            .exec_async(
                env,
                rt,
                SqlExecTarget::Pool(pool_id),
                query_text.to_owned(),
                params,
                op_id,
            )
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit a non-blocking async SQL query directly on `pool_id` onto `EventRing`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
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
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(query_text) = (unsafe { read_utf8(sql_ptr, sql_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(params) = (unsafe { read_sql_params(params_ptr, param_count) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner
            .sql
            .query_async(
                env,
                rt,
                SqlExecTarget::Pool(pool_id),
                query_text.to_owned(),
                params,
                op_id,
            )
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Take and remove the retained execution summary `(rows_affected, last_insert_rowid)` for `op_id`.
///
/// # Safety
/// `runtime`, `out_rows_affected`, and `out_last_insert_rowid` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_take_exec_summary(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    out_rows_affected: *mut u64,
    out_last_insert_rowid: *mut i64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.sql.take_exec_summary(op_id) {
            Ok(summary) => {
                if !out_rows_affected.is_null() {
                    // SAFETY: checked non-null.
                    unsafe {
                        out_rows_affected.write(summary.rows_affected);
                    }
                }
                if !out_last_insert_rowid.is_null() {
                    // SAFETY: checked non-null.
                    unsafe {
                        out_last_insert_rowid.write(summary.last_insert_rowid);
                    }
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit non-blocking forward migration application (`SqlMigrator::up`) onto `EventRing`.
///
/// # Safety
/// `runtime` and `migrations_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_up_async(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    migrations_ptr: *const MandrillSqlMigrationSpec,
    migration_count: usize,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(specs) = (unsafe { read_migrations(migrations_ptr, migration_count) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner
            .sql
            .migrate_up_async(env, rt, pool_id, specs, op_id)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit non-blocking reverse migration rollback (`SqlMigrator::down`) onto `EventRing`.
///
/// # Safety
/// `runtime` and `migrations_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_migrate_down_async(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    migrations_ptr: *const MandrillSqlMigrationSpec,
    migration_count: usize,
    count: usize,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(specs) = (unsafe { read_migrations(migrations_ptr, migration_count) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner
            .sql
            .migrate_down_async(env, rt, pool_id, specs, count, op_id)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Take and remove a retained migration plan snapshot (`pending_count`, `has_dirty`, `dirty_version`).
///
/// # Safety
/// `runtime` and non-null output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_sql_take_migration_plan(
    runtime: *mut MandrillRuntime,
    plan_id: u64,
    out_pending_count: *mut usize,
    out_has_dirty: *mut u32,
    out_dirty_version: *mut i64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.sql.take_migration_plan(plan_id) {
            Ok(plan) => {
                if !out_pending_count.is_null() {
                    // SAFETY: checked non-null.
                    unsafe {
                        out_pending_count.write(plan.pending_versions.len());
                    }
                }
                if !out_has_dirty.is_null() {
                    // SAFETY: checked non-null.
                    unsafe {
                        out_has_dirty.write(u32::from(plan.dirty_version.is_some()));
                    }
                }
                if !out_dirty_version.is_null() {
                    // SAFETY: checked non-null.
                    unsafe {
                        out_dirty_version.write(plan.dirty_version.unwrap_or(0));
                    }
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// Complete Identity Role CRUD & Non-Blocking EventRing C-ABI Entrypoints
// ---------------------------------------------------------------------------

/// Create a role via `identity_rs::RoleManager::create`, returning `role_id` and `concurrency_stamp`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_create_role(
    runtime: *mut MandrillRuntime,
    role_ptr: *const u8,
    role_len: usize,
    out_role_id_ptr: *mut u8,
    out_role_id_cap: usize,
    out_role_id_len: *mut usize,
    out_stamp_ptr: *mut u8,
    out_stamp_cap: usize,
    out_stamp_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(role_name) = (unsafe { read_utf8(role_ptr, role_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let owned = role_name.to_owned();
        match rt.block_on(async move { id_state.create_role_async(&owned).await }) {
            Ok(outcome) => {
                let st_id = unsafe {
                    write_out_bytes(
                        outcome.role_id.as_bytes(),
                        out_role_id_ptr,
                        out_role_id_cap,
                        out_role_id_len,
                    )
                };
                if st_id != MandrillStatus::Ok {
                    return Ok(st_id.as_i32());
                }
                Ok(unsafe {
                    write_out_bytes(
                        outcome.concurrency_stamp.as_bytes(),
                        out_stamp_ptr,
                        out_stamp_cap,
                        out_stamp_len,
                    )
                }
                .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Add a claim to an existing role with `ConcurrencyStamp` optimistic locking.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_add_role_claim(
    runtime: *mut MandrillRuntime,
    role_id_ptr: *const u8,
    role_id_len: usize,
    expected_stamp_ptr: *const u8,
    expected_stamp_len: usize,
    claim_type_ptr: *const u8,
    claim_type_len: usize,
    claim_value_ptr: *const u8,
    claim_value_len: usize,
    out_stamp_ptr: *mut u8,
    out_stamp_cap: usize,
    out_stamp_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(role_id) = (unsafe { read_utf8(role_id_ptr, role_id_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(expected_stamp) = (unsafe { read_utf8(expected_stamp_ptr, expected_stamp_len) })
        else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(claim_type) = (unsafe { read_utf8(claim_type_ptr, claim_type_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(claim_value) = (unsafe { read_utf8(claim_value_ptr, claim_value_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let (r, s, ct, cv) = (
            role_id.to_owned(),
            expected_stamp.to_owned(),
            claim_type.to_owned(),
            claim_value.to_owned(),
        );
        match rt.block_on(async move { id_state.add_role_claim_async(&r, &s, &ct, &cv).await }) {
            Ok(outcome) => Ok(unsafe {
                write_out_bytes(
                    outcome.concurrency_stamp.as_bytes(),
                    out_stamp_ptr,
                    out_stamp_cap,
                    out_stamp_len,
                )
            }
            .as_i32()),
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit non-blocking user signup onto `EventRing` (`IdentityOpComplete` with `outcome_id`).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_signup_async(
    runtime: *mut MandrillRuntime,
    email_ptr: *const u8,
    email_len: usize,
    password_ptr: *const u8,
    password_len: usize,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(email) = (unsafe { read_utf8(email_ptr, email_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(password) = (unsafe { read_utf8(password_ptr, password_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let email_opt = email.contains('@').then(|| email.to_owned());
        Ok(inner
            .identity
            .signup_submitted(
                env,
                rt,
                email.to_owned(),
                email_opt,
                password.to_owned(),
                op_id,
            )
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit non-blocking credential login onto `EventRing` (`IdentityOpComplete` with `outcome_id`).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_login_async(
    runtime: *mut MandrillRuntime,
    email_ptr: *const u8,
    email_len: usize,
    password_ptr: *const u8,
    password_len: usize,
    persistent: u32,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(email) = (unsafe { read_utf8(email_ptr, email_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(password) = (unsafe { read_utf8(password_ptr, password_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner
            .identity
            .login_submitted(
                env,
                rt,
                email.to_owned(),
                password.to_owned(),
                persistent != 0,
                op_id,
            )
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit non-blocking cookie/bearer authentication onto `EventRing` (`IdentityOpComplete`).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_authenticate_async(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    method_ptr: *const u8,
    method_len: usize,
    uri_ptr: *const u8,
    uri_len: usize,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(cookie) = (unsafe { read_utf8(cookie_ptr, cookie_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(method) = (unsafe { read_utf8(method_ptr, method_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(uri) = (unsafe { read_utf8(uri_ptr, uri_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner
            .identity
            .authenticate_request_submitted(
                env,
                rt,
                cookie.to_owned(),
                method.to_owned(),
                uri.to_owned(),
                op_id,
            )
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit non-blocking live DB TOCTOU + RBAC + CSRF authorization onto `EventRing`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_authorize_live_async(
    runtime: *mut MandrillRuntime,
    user_id_ptr: *const u8,
    user_id_len: usize,
    expected_revision: u64,
    perm_ptr: *const u8,
    perm_len: usize,
    role_ptr: *const u8,
    role_len: usize,
    require_recent_auth: u32,
    method_ptr: *const u8,
    method_len: usize,
    uri_ptr: *const u8,
    uri_len: usize,
    session_id_ptr: *const u8,
    session_id_len: usize,
    csrf_ptr: *const u8,
    csrf_len: usize,
    op_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(user_id) = (unsafe { read_utf8(user_id_ptr, user_id_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(perm) = (unsafe { read_utf8(perm_ptr, perm_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(role) = (unsafe { read_utf8(role_ptr, role_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(method) = (unsafe { read_utf8(method_ptr, method_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(uri) = (unsafe { read_utf8(uri_ptr, uri_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(session_id) = (unsafe { read_utf8(session_id_ptr, session_id_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(csrf) = (unsafe { read_utf8(csrf_ptr, csrf_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let req = IdentityAuthorizeRequest {
            user_id: user_id.to_owned(),
            expected_revision,
            required_permission: (!perm.is_empty()).then(|| perm.to_owned()),
            required_role: (!role.is_empty()).then(|| role.to_owned()),
            require_recent_auth: require_recent_auth != 0,
            method: method.to_owned(),
            uri: uri.to_owned(),
            session_id: (!session_id.is_empty()).then(|| session_id.to_owned()),
            csrf_token: (!csrf.is_empty()).then(|| csrf.to_owned()),
        };
        Ok(inner
            .identity
            .authorize_live_submitted(env, rt, req, op_id)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Borrow zero-JSON [`MandrillIdentityAuthCtx`] for a retained async `outcome_id`.
///
/// Embedded slices stay valid until [`mandrill_identity_auth_outcome_release`] or runtime teardown.
///
/// # Safety
/// `runtime` and `out_ctx` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_auth_outcome_ctx(
    runtime: *mut MandrillRuntime,
    outcome_id: u64,
    out_ctx: *mut MandrillIdentityAuthCtx,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_ctx.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        match inner.identity.auth_outcome(outcome_id) {
            Ok(outcome) => {
                // SAFETY: `out_ctx` validated non-null; backing `Arc` remains retained in `auth_outcomes`.
                unsafe {
                    out_ctx.write(outcome.as_abi_ctx());
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Copy `username`, newline-joined `roles`, and newline-joined `permissions` from `outcome_id`.
///
/// # Safety
/// All pointers must be valid for their declared capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_auth_outcome_details(
    runtime: *mut MandrillRuntime,
    outcome_id: u64,
    out_username_ptr: *mut u8,
    out_username_cap: usize,
    out_username_len: *mut usize,
    out_roles_ptr: *mut u8,
    out_roles_cap: usize,
    out_roles_len: *mut usize,
    out_perms_ptr: *mut u8,
    out_perms_cap: usize,
    out_perms_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let outcome = match inner.identity.auth_outcome(outcome_id) {
            Ok(o) => o,
            Err(st) => return Ok(st.as_i32()),
        };
        let st_u = unsafe {
            write_out_bytes(
                outcome.username.as_bytes(),
                out_username_ptr,
                out_username_cap,
                out_username_len,
            )
        };
        if st_u != MandrillStatus::Ok {
            return Ok(st_u.as_i32());
        }
        let roles_joined = outcome.roles.join("\n");
        let st_r = unsafe {
            write_out_bytes(
                roles_joined.as_bytes(),
                out_roles_ptr,
                out_roles_cap,
                out_roles_len,
            )
        };
        if st_r != MandrillStatus::Ok {
            return Ok(st_r.as_i32());
        }
        let perms_joined = outcome.permissions.join("\n");
        Ok(unsafe {
            write_out_bytes(
                perms_joined.as_bytes(),
                out_perms_ptr,
                out_perms_cap,
                out_perms_len,
            )
        }
        .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Release a retained async `IdentityAuthOutcome` handle.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_auth_outcome_release(
    runtime: *mut MandrillRuntime,
    outcome_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(inner.identity.auth_outcome_release(outcome_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// Complete CMS Temporal, SEO, Sitemap, Layout, Override & Capability C-ABI Entrypoints
// ---------------------------------------------------------------------------

/// List all synced RBAC permissions (`<prefix>:{view,create,edit,delete}`) newline-delimited.
///
/// # Safety
/// All pointers must be valid for their declared capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_list_synced_permissions(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.all_synced_permissions() {
            Ok(perms) => {
                let joined = perms.join("\n");
                Ok(
                    unsafe { write_out_bytes(joined.as_bytes(), out_ptr, out_cap, out_len) }
                        .as_i32(),
                )
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Normalize form date/time + IANA zone into `(utc_rfc3339, canonical_iana_zone)`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_normalize_datetime(
    runtime: *mut MandrillRuntime,
    dt_ptr: *const u8,
    dt_len: usize,
    tz_ptr: *const u8,
    tz_len: usize,
    out_utc_ptr: *mut u8,
    out_utc_cap: usize,
    out_utc_len: *mut usize,
    out_tz_ptr: *mut u8,
    out_tz_cap: usize,
    out_tz_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(dt) = (unsafe { read_utf8(dt_ptr, dt_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(tz) = (unsafe { read_utf8(tz_ptr, tz_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.normalize_datetime(dt, tz) {
            Ok((utc_str, canon_tz)) => {
                let st_u = unsafe {
                    write_out_bytes(utc_str.as_bytes(), out_utc_ptr, out_utc_cap, out_utc_len)
                };
                if st_u != MandrillStatus::Ok {
                    return Ok(st_u.as_i32());
                }
                Ok(unsafe {
                    write_out_bytes(canon_tz.as_bytes(), out_tz_ptr, out_tz_cap, out_tz_len)
                }
                .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Format a UNIX timestamp (seconds) in an explicit IANA time zone via `effect_cms::temporal`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_format_unix_timestamp(
    runtime: *mut MandrillRuntime,
    unix_secs: i64,
    tz_ptr: *const u8,
    tz_len: usize,
    include_time: u32,
    iso_date: u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(tz) = (unsafe { read_utf8(tz_ptr, tz_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner
            .cms
            .format_unix_timestamp(unix_secs, tz, include_time != 0, iso_date != 0)
        {
            Ok(text) => {
                Ok(unsafe { write_out_bytes(text.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Format a stored date/time string localized for `iana_zone` via `effect_cms::temporal`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_format_localized_datetime(
    runtime: *mut MandrillRuntime,
    dt_ptr: *const u8,
    dt_len: usize,
    tz_ptr: *const u8,
    tz_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(dt) = (unsafe { read_utf8(dt_ptr, dt_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(tz) = (unsafe { read_utf8(tz_ptr, tz_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.format_localized_datetime(dt, tz) {
            Ok(text) => {
                Ok(unsafe { write_out_bytes(text.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Build an RFC 3986 percent-encoded canonical URL from `origin`, `path`, and query pairs.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_build_canonical_url(
    runtime: *mut MandrillRuntime,
    origin_ptr: *const u8,
    origin_len: usize,
    path_ptr: *const u8,
    path_len: usize,
    query_ptr: *const MandrillHeaderPair,
    query_count: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(origin) = (unsafe { read_utf8(origin_ptr, origin_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(path) = (unsafe { read_utf8(path_ptr, path_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let mut pairs = Vec::with_capacity(query_count);
        if query_count > 0 {
            if query_ptr.is_null() {
                return Ok(MandrillStatus::InvalidArg.as_i32());
            }
            // SAFETY: caller guarantees `query_ptr` readable for `query_count` entries.
            let slice = unsafe { core::slice::from_raw_parts(query_ptr, query_count) };
            for pair in slice {
                // SAFETY: caller guarantees valid borrowed slices.
                let Ok(kb) = (unsafe { pair.name.as_slice() }) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                let Ok(vb) = (unsafe { pair.value.as_slice() }) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                let (Ok(k), Ok(v)) = (core::str::from_utf8(kb), core::str::from_utf8(vb)) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                pairs.push((k.to_owned(), v.to_owned()));
            }
        }
        match inner.cms.build_canonical_url(origin, path, &pairs) {
            Ok(url) => {
                Ok(unsafe { write_out_bytes(url.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Render `effect_cms::seo::seo_head` HTML tags with optional comma-separated `hreflang` locales.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_render_seo_head(
    runtime: *mut MandrillRuntime,
    title_ptr: *const u8,
    title_len: usize,
    desc_ptr: *const u8,
    desc_len: usize,
    origin_ptr: *const u8,
    origin_len: usize,
    locales_csv_ptr: *const u8,
    locales_csv_len: usize,
    default_locale_ptr: *const u8,
    default_locale_len: usize,
    path_suffix_ptr: *const u8,
    path_suffix_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(title) = (unsafe { read_utf8(title_ptr, title_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(desc) = (unsafe { read_utf8(desc_ptr, desc_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(origin) = (unsafe { read_utf8(origin_ptr, origin_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(locales_csv) = (unsafe { read_utf8(locales_csv_ptr, locales_csv_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(default_locale) = (unsafe { read_utf8(default_locale_ptr, default_locale_len) })
        else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(path_suffix) = (unsafe { read_utf8(path_suffix_ptr, path_suffix_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let canonical = match inner.cms.build_canonical_url(origin, path_suffix, &[]) {
            Ok(u) => u,
            Err(st) => return Ok(st.as_i32()),
        };
        let hreflangs = if locales_csv.trim().is_empty() {
            Vec::new()
        } else {
            let locales: Vec<String> = locales_csv
                .split(',')
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty())
                .collect();
            match inner
                .cms
                .build_hreflangs(origin, &locales, default_locale, path_suffix)
            {
                Ok(h) => h,
                Err(st) => return Ok(st.as_i32()),
            }
        };
        let props = SEOProps {
            title: title.to_owned(),
            description: desc.to_owned(),
            url: canonical,
            locale: default_locale.to_owned(),
            hreflangs,
            ..SEOProps::default()
        };
        match inner.cms.render_seo_head_html(&props) {
            Ok(html_str) => {
                Ok(unsafe { write_out_bytes(html_str.as_bytes(), out_ptr, out_cap, out_len) }
                    .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Build an XML-escaped Sitemap 0.9 document for comma-separated paths under `origin`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_build_sitemap_xml(
    runtime: *mut MandrillRuntime,
    origin_ptr: *const u8,
    origin_len: usize,
    paths_csv_ptr: *const u8,
    paths_csv_len: usize,
    lastmod_ptr: *const u8,
    lastmod_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(origin) = (unsafe { read_utf8(origin_ptr, origin_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(paths_csv) = (unsafe { read_utf8(paths_csv_ptr, paths_csv_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(lastmod_raw) = (unsafe { read_utf8(lastmod_ptr, lastmod_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let lastmod_opt = (!lastmod_raw.trim().is_empty()).then(|| lastmod_raw.to_owned());
        let mut entries = Vec::new();
        for raw_path in paths_csv.split(',') {
            let trimmed = raw_path.trim();
            if trimmed.is_empty() {
                continue;
            }
            let loc = match inner.cms.build_canonical_url(origin, trimmed, &[]) {
                Ok(u) => u,
                Err(st) => return Ok(st.as_i32()),
            };
            entries.push(CmsSitemapEntryInput {
                loc,
                lastmod: lastmod_opt.clone(),
                changefreq: None,
                priority: None,
                alternates: Vec::new(),
            });
        }
        match inner.cms.build_sitemap_xml(&entries) {
            Ok(xml) => {
                Ok(unsafe { write_out_bytes(xml.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Install or clear an outer HTML5 document layout around `effect_cms` pages (empty `lang` clears).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_set_document_layout(
    runtime: *mut MandrillRuntime,
    lang_ptr: *const u8,
    lang_len: usize,
    site_name_ptr: *const u8,
    site_name_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(lang) = (unsafe { read_utf8(lang_ptr, lang_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(site_name) = (unsafe { read_utf8(site_name_ptr, site_name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let layout = if lang.trim().is_empty() {
            None
        } else {
            Some(CmsSubsystemState::build_document_layout(
                lang.to_owned(),
                site_name.to_owned(),
            ))
        };
        Ok(inner.cms.set_layout_override(layout).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Clear a previously registered per-page `SharedHtml` override (`0=List,1=Detail,2=Form,3=Dashboard`).
///
/// # Safety
/// `runtime` and `kind_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_clear_page_override(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    page_kind: u32,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let pk = match page_kind {
            0 => CmsPageKind::List,
            1 => CmsPageKind::Detail,
            2 => CmsPageKind::Form,
            3 => CmsPageKind::Dashboard,
            _ => return Ok(MandrillStatus::InvalidArg.as_i32()),
        };
        Ok(inner.cms.clear_page_override(kind, pk).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Inspect a pending reverse `CmsCapabilityCall`'s `(call_kind, resource_kind, raw_payload)`.
///
/// # Safety
/// All pointers must be valid for their declared capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_pending_capability_details(
    runtime: *mut MandrillRuntime,
    call_id: u64,
    out_call_kind: *mut u32,
    out_kind_ptr: *mut u8,
    out_kind_cap: usize,
    out_kind_len: *mut usize,
    out_payload_ptr: *mut u8,
    out_payload_cap: usize,
    out_payload_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.pending_capability_details(call_id) {
            Ok((call_kind, resource_kind, raw_payload)) => {
                if !out_call_kind.is_null() {
                    // SAFETY: checked non-null.
                    unsafe {
                        out_call_kind.write(call_kind as u32);
                    }
                }
                let st_k = unsafe {
                    write_out_bytes(
                        resource_kind.as_bytes(),
                        out_kind_ptr,
                        out_kind_cap,
                        out_kind_len,
                    )
                };
                if st_k != MandrillStatus::Ok {
                    return Ok(st_k.as_i32());
                }
                Ok(unsafe {
                    write_out_bytes(
                        &raw_payload,
                        out_payload_ptr,
                        out_payload_cap,
                        out_payload_len,
                    )
                }
                .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// Complete OTel Counter, Latency Histogram & Recent Logs C-ABI Entrypoints
// ---------------------------------------------------------------------------

/// Increment a named monotonic `OTel` counter by `delta`.
///
/// # Safety
/// `runtime` and `name_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_record_counter(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    delta: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(inner.otel.record_counter(name, delta).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Observe a latency sample in milliseconds on a named `OTel` explicit-bucket histogram.
///
/// # Safety
/// `runtime` and `name_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_record_latency_ms(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    duration_ms: f64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(inner.otel.record_latency_ms(name, duration_ms).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Read recent correlated diagnostic logs retained in `OtelSubsystemState`'s bounded log ring.
///
/// # Safety
/// All pointers must be valid for their declared capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_read_recent_logs(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let logs = inner.otel.recent_logs();
        let mut formatted = String::new();
        for rec in &logs {
            let _ = writeln!(
                formatted,
                "{}\t{}\t{:016x}{:016x}\t{}",
                rec.level, rec.target, rec.trace_id_hi, rec.trace_id_lo, rec.message
            );
        }
        Ok(
            unsafe { write_out_bytes(formatted.as_bytes(), out_ptr, out_cap, out_len) }.as_i32(),
        )
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Strictly validate a W3C Trace Context Level 1 `traceparent` header using Rust's canonical parser.
///
/// Writes the canonical trimmed 55-byte `traceparent` string when `out_len` is non-null.
///
/// # Safety
/// `raw_ptr` must be valid for `raw_len`; output pointers may be null or valid for `out_cap`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_validate_traceparent(
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(raw) = (unsafe { read_utf8(raw_ptr, raw_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let parsed = match crate::otel::parse_traceparent(raw) {
            Ok(p) => p,
            Err(st) => return Ok(st.as_i32()),
        };
        if out_len.is_null() {
            return Ok(MandrillStatus::Ok.as_i32());
        }
        let canonical = parsed.format();
        Ok(
            unsafe { write_out_bytes(canonical.as_bytes(), out_ptr, out_cap, out_len) }.as_i32(),
        )
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// Hardened `identity_rs` RBAC Admin & Step-Up Re-Auth C-ABI Entrypoints
// ---------------------------------------------------------------------------

/// Append a little-endian `u32` length prefix followed by `bytes`.
fn append_u32_len_bytes(out: &mut Vec<u8>, bytes: &[u8]) -> Result<(), MandrillStatus> {
    let len = u32::try_from(bytes.len()).map_err(|_| MandrillStatus::InternalDefect)?;
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(bytes);
    Ok(())
}

/// Pack `(id, name, concurrency_stamp)` role tuples into binary format:
/// `[count:u32_le]([id_len:u32_le][id][name_len:u32_le][name][stamp_len:u32_le][stamp])...`.
fn pack_identity_roles(roles: &[(String, String, String)]) -> Result<Vec<u8>, MandrillStatus> {
    let count = u32::try_from(roles.len()).map_err(|_| MandrillStatus::InternalDefect)?;
    let mut total = core::mem::size_of::<u32>();
    for (id, name, stamp) in roles {
        total = total
            .checked_add(3 * core::mem::size_of::<u32>())
            .and_then(|n| n.checked_add(id.len()))
            .and_then(|n| n.checked_add(name.len()))
            .and_then(|n| n.checked_add(stamp.len()))
            .ok_or(MandrillStatus::MemoryUnderbudget)?;
    }
    let mut out = Vec::new();
    out.try_reserve_exact(total)
        .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    out.extend_from_slice(&count.to_le_bytes());
    for (id, name, stamp) in roles {
        append_u32_len_bytes(&mut out, id.as_bytes())?;
        append_u32_len_bytes(&mut out, name.as_bytes())?;
        append_u32_len_bytes(&mut out, stamp.as_bytes())?;
    }
    Ok(out)
}

/// Pack `(id, username, locked_out, concurrency_stamp)` user tuples into binary format:
/// `[count:u32_le]([id_len:u32_le][id][uname_len:u32_le][uname][locked:u8][stamp_len:u32_le][stamp])...`.
fn pack_identity_users(
    users: &[(String, String, bool, String)],
) -> Result<Vec<u8>, MandrillStatus> {
    let count = u32::try_from(users.len()).map_err(|_| MandrillStatus::InternalDefect)?;
    let mut total = core::mem::size_of::<u32>();
    for (id, uname, _, stamp) in users {
        total = total
            .checked_add(3 * core::mem::size_of::<u32>() + 1)
            .and_then(|n| n.checked_add(id.len()))
            .and_then(|n| n.checked_add(uname.len()))
            .and_then(|n| n.checked_add(stamp.len()))
            .ok_or(MandrillStatus::MemoryUnderbudget)?;
    }
    let mut out = Vec::new();
    out.try_reserve_exact(total)
        .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    out.extend_from_slice(&count.to_le_bytes());
    for (id, uname, locked_out, stamp) in users {
        append_u32_len_bytes(&mut out, id.as_bytes())?;
        append_u32_len_bytes(&mut out, uname.as_bytes())?;
        out.push(u8::from(*locked_out));
        append_u32_len_bytes(&mut out, stamp.as_bytes())?;
    }
    Ok(out)
}

/// List all `identity_rs` roles ordered by `normalized_name ASC` in binary-packed format.
///
/// Layout: `[count:u32_le]([id_len:u32][id][name_len:u32][name][stamp_len:u32][stamp])...`
/// with two-phase buffer sizing.
///
/// # Safety
/// `runtime` must be live; `out_len` must be non-null; `out_ptr` must be writable for `out_cap`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_list_roles(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_len.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let roles = match rt.block_on(async move { id_state.list_roles_async().await }) {
            Ok(list) => list,
            Err(st) => return Ok(st.as_i32()),
        };
        match pack_identity_roles(&roles) {
            Ok(packed) => {
                // SAFETY: caller guarantees output buffer validity for `out_cap`.
                Ok(unsafe { write_out_bytes(&packed, out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// List all `identity_rs` users ordered by `normalized_user_name ASC` in binary-packed format.
///
/// Layout: `[count:u32_le]([id_len:u32][id][uname_len:u32][uname][locked:u8][stamp_len:u32][stamp])...`
/// with two-phase buffer sizing.
///
/// # Safety
/// `runtime` must be live; `out_len` must be non-null; `out_ptr` must be writable for `out_cap`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_list_users(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_len.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let users = match rt.block_on(async move { id_state.list_users_async().await }) {
            Ok(list) => list,
            Err(st) => return Ok(st.as_i32()),
        };
        match pack_identity_users(&users) {
            Ok(packed) => {
                // SAFETY: caller guarantees output buffer validity for `out_cap`.
                Ok(unsafe { write_out_bytes(&packed, out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Rename an existing `identity_rs` role with `ConcurrencyStamp` optimistic locking and rotation.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_rename_role(
    runtime: *mut MandrillRuntime,
    role_id_ptr: *const u8,
    role_id_len: usize,
    stamp_ptr: *const u8,
    stamp_len: usize,
    new_name_ptr: *const u8,
    new_name_len: usize,
    out_stamp_ptr: *mut u8,
    out_stamp_cap: usize,
    out_stamp_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_stamp_len.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Ok(role_id) = (unsafe { read_utf8(role_id_ptr, role_id_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(expected_stamp) = (unsafe { read_utf8(stamp_ptr, stamp_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(new_name) = (unsafe { read_utf8(new_name_ptr, new_name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let (r, s, n) = (role_id.to_owned(), expected_stamp.to_owned(), new_name.to_owned());
        match rt.block_on(async move { id_state.rename_role_async(&r, &s, &n).await }) {
            Ok(outcome) => Ok(unsafe {
                write_out_bytes(
                    outcome.concurrency_stamp.as_bytes(),
                    out_stamp_ptr,
                    out_stamp_cap,
                    out_stamp_len,
                )
            }
            .as_i32()),
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Delete an existing `identity_rs` role with `ConcurrencyStamp` optimistic-lock verification.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_delete_role(
    runtime: *mut MandrillRuntime,
    role_id_ptr: *const u8,
    role_id_len: usize,
    stamp_ptr: *const u8,
    stamp_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(role_id) = (unsafe { read_utf8(role_id_ptr, role_id_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(expected_stamp) = (unsafe { read_utf8(stamp_ptr, stamp_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let (r, s) = (role_id.to_owned(), expected_stamp.to_owned());
        Ok(match rt.block_on(async move { id_state.delete_role_async(&r, &s).await }) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Remove a claim from an existing `identity_rs` role with `ConcurrencyStamp` optimistic locking.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_remove_role_claim(
    runtime: *mut MandrillRuntime,
    role_id_ptr: *const u8,
    role_id_len: usize,
    stamp_ptr: *const u8,
    stamp_len: usize,
    claim_type_ptr: *const u8,
    claim_type_len: usize,
    claim_val_ptr: *const u8,
    claim_val_len: usize,
    out_stamp_ptr: *mut u8,
    out_stamp_cap: usize,
    out_stamp_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_stamp_len.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Ok(role_id) = (unsafe { read_utf8(role_id_ptr, role_id_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(expected_stamp) = (unsafe { read_utf8(stamp_ptr, stamp_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(claim_type) = (unsafe { read_utf8(claim_type_ptr, claim_type_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(claim_val) = (unsafe { read_utf8(claim_val_ptr, claim_val_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let (r, s, ct, cv) = (
            role_id.to_owned(),
            expected_stamp.to_owned(),
            claim_type.to_owned(),
            claim_val.to_owned(),
        );
        match rt.block_on(async move { id_state.remove_role_claim_async(&r, &s, &ct, &cv).await }) {
            Ok(outcome) => Ok(unsafe {
                write_out_bytes(
                    outcome.concurrency_stamp.as_bytes(),
                    out_stamp_ptr,
                    out_stamp_cap,
                    out_stamp_len,
                )
            }
            .as_i32()),
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Assign an existing `identity_rs` role to `user_id` (`NotFound` if role does not exist).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_assign_user_role(
    runtime: *mut MandrillRuntime,
    user_id_ptr: *const u8,
    user_id_len: usize,
    role_ptr: *const u8,
    role_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(user_id) = (unsafe { read_utf8(user_id_ptr, user_id_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(role) = (unsafe { read_utf8(role_ptr, role_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let (u, r) = (user_id.to_owned(), role.to_owned());
        Ok(match rt.block_on(async move { id_state.assign_existing_user_role_async(&u, &r).await })
        {
            Ok(_) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Add a direct user claim in `effect_identity_user_claims` via `UserManager::add_claim`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_add_user_claim(
    runtime: *mut MandrillRuntime,
    user_id_ptr: *const u8,
    user_id_len: usize,
    claim_type_ptr: *const u8,
    claim_type_len: usize,
    claim_val_ptr: *const u8,
    claim_val_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(user_id) = (unsafe { read_utf8(user_id_ptr, user_id_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(claim_type) = (unsafe { read_utf8(claim_type_ptr, claim_type_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(claim_val) = (unsafe { read_utf8(claim_val_ptr, claim_val_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let (u, ct, cv) = (
            user_id.to_owned(),
            claim_type.to_owned(),
            claim_val.to_owned(),
        );
        Ok(match rt.block_on(async move { id_state.add_user_claim_async(&u, &ct, &cv).await }) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Remove a direct user claim from `effect_identity_user_claims` via `UserManager::remove_claim`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_remove_user_claim(
    runtime: *mut MandrillRuntime,
    user_id_ptr: *const u8,
    user_id_len: usize,
    claim_type_ptr: *const u8,
    claim_type_len: usize,
    claim_val_ptr: *const u8,
    claim_val_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(user_id) = (unsafe { read_utf8(user_id_ptr, user_id_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(claim_type) = (unsafe { read_utf8(claim_type_ptr, claim_type_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(claim_val) = (unsafe { read_utf8(claim_val_ptr, claim_val_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let (u, ct, cv) = (
            user_id.to_owned(),
            claim_type.to_owned(),
            claim_val.to_owned(),
        );
        Ok(
            match rt.block_on(async move { id_state.remove_user_claim_async(&u, &ct, &cv).await }) {
                Ok(()) => MandrillStatus::Ok.as_i32(),
                Err(st) => st.as_i32(),
            },
        )
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Verify username + password via `SignInManager::password_sign_in_session_by_name` without
/// mutating cookies (for real step-up `RecentSelfGrant` re-authentication).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_verify_password(
    runtime: *mut MandrillRuntime,
    username_ptr: *const u8,
    username_len: usize,
    password_ptr: *const u8,
    password_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(username) = (unsafe { read_utf8(username_ptr, username_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(password) = (unsafe { read_utf8(password_ptr, password_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(rt) = inner.tokio_owner.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let id_state = Arc::clone(&inner.identity);
        let (u, p) = (username.to_owned(), password.to_owned());
        Ok(match rt.block_on(async move { id_state.verify_password_async(&u, &p).await }) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}
