//! Host-only Mojo 1.3.0 `--interpreter-libs` compiler plugin (`libmandrill_comptime_v1.{dylib,so}`).
//!
//! NEVER linked into any final shipping native binary. Every exported C-ABI function strictly
//! obeys the Mojo 1.3.0 `--interpreter-libs` calling contract (at most 6 pointer / `u64` / `i64`
//! arguments, returning `i64`, with all panics contained via `native_interop::catch_ffi`):
//!
//! 1. `mandrill_comptime_query_demand_v1` — dispatches to the real `demand::compute_*_demand`
//!    calculators across all 6 workspace Rust bridges (`ASGI`, `TRACING`, `OTEL`, `SQL`,
//!    `IDENTITY`, `WEB`).
//! 2. `mandrill_comptime_turso_verify_v1` — boots and caches an ephemeral `:memory:` Turso
//!    database, runs `effect_sql::SqlMigrator` (`initialize` -> `up` -> optional round-trip
//!    `plan_down` -> `down` -> `up`), and verifies queries via real `sqlx::Executor::describe`.
//! 3. `mandrill_comptime_vite_resolve_url_v1` — resolves logical asset keys against Vite's
//!    `manifest.json` at Mojo `comptime`.
//! 4. `mandrill_comptime_vite_read_asset_v1` — enumerates and reads static assets and logical
//!    manifest aliases deterministically for pure-Mojo `global_constant()` `.rodata` packing.

mod demand;
mod ffi_util;
mod turso_verify;
mod vite;

pub use demand::{
    AsgiComptimeDemandInput, BRIDGE_ASGI, BRIDGE_IDENTITY, BRIDGE_OTEL, BRIDGE_SQL, BRIDGE_TRACING,
    BRIDGE_WEB,
};
pub use turso_verify::{TURSO_FLAG_CHECK_EXPECTED_PARAMS, TURSO_FLAG_VERIFY_REVERSIBILITY};
pub use vite::{
    VITE_ERR_BAD_JSON, VITE_ERR_BUFFER_TOO_SMALL, VITE_ERR_INVALID_ARGS, VITE_ERR_MISSING_FILE,
    VITE_ERR_MISSING_KEY, VITE_KIND_CONTENT_TYPE, VITE_KIND_COUNT, VITE_KIND_IS_IMMUTABLE,
    VITE_KIND_RAW_BYTES, VITE_KIND_TOTAL_MIME_BYTES, VITE_KIND_TOTAL_RAW_BYTES,
    VITE_KIND_TOTAL_URL_BYTES, VITE_KIND_URL_PATH,
};

use ffi_util::{read_raw_bytes, read_utf8_arg, write_bytes_or_len, write_error_diagnostic};
use native_interop::catch_ffi;

/// Evaluate the real workspace Rust bridge demand calculator for `bridge_id` at Mojo `comptime`.
///
/// Writes `out_u64_pair[0] = min_total_bytes` and `out_u64_pair[1] = required_alignment` and
/// returns `0` on success. On failure, writes a UTF-8 diagnostic into `err_ptr..err_cap` and
/// returns the positive byte count written, or `-1` when `err_ptr` is null or `err_cap == 0`.
///
/// # Safety
/// - `cap_ptr` must be readable for `cap_len` bytes when non-null.
/// - `out_u64_pair` must be writable for at least 2 `u64` elements when non-null.
/// - `err_ptr` must be writable for `err_cap` bytes when non-null and `err_cap > 0`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_comptime_query_demand_v1(
    bridge_id: u64,
    cap_ptr: *const u8,
    cap_len: u64,
    out_u64_pair: *mut u64,
    err_ptr: *mut u8,
    err_cap: u64,
) -> i64 {
    catch_ffi(|| {
        if out_u64_pair.is_null() {
            // SAFETY: null and capacity checked inside `write_error_diagnostic`.
            return Ok(unsafe {
                write_error_diagnostic(err_ptr, err_cap, "demand output pointer is null")
            });
        }
        // SAFETY: `cap_ptr` and `cap_len` are validated inside `query_bridge_demand`.
        match unsafe { demand::query_bridge_demand(bridge_id, cap_ptr, cap_len) } {
            Ok((min_bytes, required_align)) => {
                // SAFETY: caller guarantees `out_u64_pair` has room for 2 `u64` slots.
                unsafe {
                    core::ptr::write_unaligned(out_u64_pair, min_bytes);
                    core::ptr::write_unaligned(out_u64_pair.add(1), required_align);
                }
                Ok(0)
            }
            Err(msg) => {
                // SAFETY: null and capacity checked inside `write_error_diagnostic`.
                Ok(unsafe { write_error_diagnostic(err_ptr, err_cap, &msg) })
            }
        }
    })
    .unwrap_or_else(|| {
        // SAFETY: null and capacity checked inside `write_error_diagnostic`.
        unsafe {
            write_error_diagnostic(
                err_ptr,
                err_cap,
                "internal panic in mandrill_comptime_query_demand_v1",
            )
        }
    })
}

/// Verify Turso migrations (including optional trailing-reversible `plan_down` -> `down` -> `up`)
/// and an optional SQL query via real `sqlx::Executor::describe` against a cached ephemeral
/// `:memory:` Turso database.
///
/// When `out_meta` is non-null and `out_meta_cap >= 3`, writes:
/// - `out_meta[0] = param_count`
/// - `out_meta[1] = col_count`
/// - `out_meta[2] = non_null_mask_lo` (bits `0..64` where `nullable == Some(false)`)
///
/// Returns `0` on success. On failure, writes a UTF-8 diagnostic into `err_ptr..err_cap` and
/// returns the positive byte count written, or `-1` when `err_ptr` is null or `err_cap == 0`.
///
/// # Safety
/// - `req_ptr` must be readable for `req_len` bytes when `req_len > 0`.
/// - `out_meta` must be writable for `out_meta_cap` `u64` elements when non-null.
/// - `err_ptr` must be writable for `err_cap` bytes when non-null and `err_cap > 0`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_comptime_turso_verify_v1(
    req_ptr: *const u8,
    req_len: u64,
    out_meta: *mut u64,
    out_meta_cap: u64,
    err_ptr: *mut u8,
    err_cap: u64,
) -> i64 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `req_ptr` is readable for `req_len` bytes when non-zero.
        let req_bytes = match unsafe { read_raw_bytes(req_ptr, req_len) } {
            Ok(bytes) => bytes,
            Err(reason) => {
                let msg = format!("Turso migration/SQL verification failed: {reason}");
                // SAFETY: null and capacity checked inside `write_error_diagnostic`.
                return Ok(unsafe { write_error_diagnostic(err_ptr, err_cap, &msg) });
            }
        };

        match turso_verify::verify_turso_bytes(req_bytes) {
            Ok(meta) => {
                if !out_meta.is_null() && out_meta_cap >= 3 {
                    // SAFETY: caller guarantees `out_meta` is writable for `out_meta_cap >= 3` `u64`s.
                    unsafe {
                        core::ptr::write_unaligned(out_meta, meta.param_count);
                        core::ptr::write_unaligned(out_meta.add(1), meta.col_count);
                        core::ptr::write_unaligned(out_meta.add(2), meta.non_null_mask_lo);
                    }
                }
                Ok(0)
            }
            Err(msg) => {
                // SAFETY: null and capacity checked inside `write_error_diagnostic`.
                Ok(unsafe { write_error_diagnostic(err_ptr, err_cap, &msg) })
            }
        }
    })
    .unwrap_or_else(|| {
        // SAFETY: null and capacity checked inside `write_error_diagnostic`.
        unsafe {
            write_error_diagnostic(
                err_ptr,
                err_cap,
                "Turso migration/SQL verification failed: internal panic",
            )
        }
    })
}

/// Resolve `logical_key` from `<static_dir>/manifest.json` to its relative hashed asset path.
///
/// - If `out_cap == 0`, returns the required UTF-8 byte length (`>= 0`).
/// - Otherwise copies the path into `out_ptr..out_cap` and returns the byte length, or returns
///   `-4` (`VITE_ERR_BUFFER_TOO_SMALL`) when `out_cap < len`.
/// - Returns `-1` missing file, `-2` bad JSON/unsafe path, `-3` missing key, `-5` invalid args.
///
/// # Safety
/// - `static_dir_ptr` must be readable for `static_dir_len` bytes when non-zero.
/// - `logical_key_ptr` must be readable for `logical_key_len` bytes when non-zero.
/// - `out_ptr` must be writable for `out_cap` bytes when `out_cap > 0` and non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_comptime_vite_resolve_url_v1(
    static_dir_ptr: *const u8,
    static_dir_len: u64,
    logical_key_ptr: *const u8,
    logical_key_len: u64,
    out_ptr: *mut u8,
    out_cap: u64,
) -> i64 {
    catch_ffi(|| {
        // SAFETY: caller guarantees input slices are readable for their declared lengths.
        let Ok(static_dir) = (unsafe { read_utf8_arg(static_dir_ptr, static_dir_len) }) else {
            return Ok(VITE_ERR_INVALID_ARGS);
        };
        // SAFETY: caller guarantees input slices are readable for their declared lengths.
        let Ok(logical_key) = (unsafe { read_utf8_arg(logical_key_ptr, logical_key_len) }) else {
            return Ok(VITE_ERR_INVALID_ARGS);
        };

        let resolved = match vite::resolve_vite_url(static_dir, logical_key) {
            Ok(path) => path,
            Err(code) => return Ok(code),
        };

        // SAFETY: `out_ptr` / `out_cap` validated inside `write_bytes_or_len`.
        Ok(unsafe {
            write_bytes_or_len(
                resolved.as_bytes(),
                out_ptr,
                out_cap,
                VITE_ERR_BUFFER_TOO_SMALL,
                VITE_ERR_INVALID_ARGS,
            )
        })
    })
    .unwrap_or(VITE_ERR_INVALID_ARGS)
}

/// Enumerate and read static assets under `<static_dir>` (excluding `manifest.json`) plus logical
/// manifest source aliases for pure-Mojo `.rodata` packing.
///
/// `kind` selectors:
/// - `0`: total entry count
/// - `1`: relative URL path (without leading `/`)
/// - `2`: MIME `Content-Type` string
/// - `3`: raw file bytes (`out_cap == 0` returns byte length)
/// - `4`: `1` if immutable hashed manifest output file else `0`
/// - `5`: total byte sum of raw file bytes across all entries
/// - `6`: total byte sum of all URL path strings
/// - `7`: total byte sum of all MIME strings
///
/// # Safety
/// - `static_dir_ptr` must be readable for `static_dir_len` bytes when non-zero.
/// - `out_ptr` must be writable for `out_cap` bytes when `out_cap > 0` and non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_comptime_vite_read_asset_v1(
    static_dir_ptr: *const u8,
    static_dir_len: u64,
    index: u64,
    kind: u64,
    out_ptr: *mut u8,
    out_cap: u64,
) -> i64 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `static_dir_ptr` is readable for `static_dir_len` bytes.
        let Ok(static_dir) = (unsafe { read_utf8_arg(static_dir_ptr, static_dir_len) }) else {
            return Ok(VITE_ERR_INVALID_ARGS);
        };
        // SAFETY: `out_ptr` / `out_cap` validated inside `read_vite_asset`.
        Ok(unsafe { vite::read_vite_asset(static_dir, index, kind, out_ptr, out_cap) })
    })
    .unwrap_or(VITE_ERR_INVALID_ARGS)
}
