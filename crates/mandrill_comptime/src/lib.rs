//! Host-only compiler plugin (`libmandrill_comptime_v1.{dylib,so}`) for compile-time
//! verification across Mojo `--interpreter-libs` and Common Lisp / Coalton macroexpansion.
//!
//! NEVER linked into any final shipping native binary. All panics are contained via
//! `native_interop::catch_ffi`.
//!
//! Mojo 1.3.0 `--interpreter-libs` entrypoints (`<= 6` args, returning `i64`):
//! 1. `mandrill_comptime_query_demand_v1` — dispatches to the real demand calculators across all
//!    10 workspace Rust bridges and subsystems (`ASGI`, `TRACING`, `OTEL`, `SQL`, `IDENTITY`,
//!    `WEB`, `TOKIO`, `RAYON`, `HTML`, `CMS`).
//! 2. `mandrill_comptime_turso_verify_v1` — boots and caches an ephemeral `:memory:` Turso
//!    database, runs `effect_sql::SqlMigrator` (`initialize` -> `up` -> optional round-trip
//!    `plan_down` -> `down` -> `up`), and verifies queries via real `sqlx::Executor::describe`.
//! 3. `mandrill_comptime_vite_resolve_url_v1` — resolves logical asset keys against Vite's
//!    `manifest.json` at `comptime`.
//! 4. `mandrill_comptime_vite_read_asset_v1` — enumerates and reads static assets and logical
//!    manifest aliases deterministically for `.rodata` packing.
//!
//! Authoritative compile-time validator & resolver C-ABI entrypoints (returning `COMPTIME_*` `i32`):
//! 5. `mandrill_comptime_vite_resolve_full_url_v1` — verifies `manifest.json`, resolves key, and
//!    joins `url_prefix` + relative path with canonical slash normalization & RFC 3986 validation.
//! 6. `mandrill_comptime_parse_route_pattern_v1` — joins `prefix` + `pattern`, validates against
//!    `compile_route_pattern` rules, emits canonical conflict signature, newline-separated params,
//!    and wildcard/traverse flags.
//! 7. `mandrill_comptime_validate_pipeline_stage_v1` — validates Layer-1 pipeline stage phase,
//!    canonical `snake_case`/`kebab-case` stage name, and HTTP header / `body_limit` parameters.
//! 8. `mandrill_comptime_canonicalize_bcp47_v1` — validates via `effect_server_web::CultureId` and
//!    canonicalizes RFC 5646 / `BCP-47` language tags.
//! 9. `mandrill_comptime_validate_html_ident_v1` — validates HTML5/SVG/Datastar tag and attribute
//!    identifiers via `effect_html::security` (including void-tag detection & `on*` rejection).

mod demand;
mod ffi_util;
mod html_ident;
mod json_tlv;
mod locale;
mod pipeline;
mod route;
mod turso_verify;
mod vite;

pub use demand::{
    AsgiComptimeDemandInput, BRIDGE_ASGI, BRIDGE_CMS, BRIDGE_HTML, BRIDGE_IDENTITY, BRIDGE_OTEL,
    BRIDGE_RAYON, BRIDGE_SQL, BRIDGE_TOKIO, BRIDGE_TRACING, BRIDGE_WEB, CmsComptimeDemandInput,
    HtmlComptimeDemandInput, RayonComptimeDemandInput, TokioComptimeDemandInput,
};
pub use ffi_util::{
    COMPTIME_ERR_BAD_MANIFEST, COMPTIME_ERR_BUFFER_TOO_SMALL, COMPTIME_ERR_CONFLICT,
    COMPTIME_ERR_INTERNAL_PANIC, COMPTIME_ERR_INVALID_ARG, COMPTIME_ERR_MISSING_KEY,
    COMPTIME_ERR_NOT_FOUND, COMPTIME_OK,
};
pub use html_ident::{COMPTIME_HTML_IDENT_ATTR, COMPTIME_HTML_IDENT_TAG};
pub use pipeline::{
    COMPTIME_PIPELINE_PHASE_AFTER, COMPTIME_PIPELINE_PHASE_BEFORE,
    COMPTIME_PIPELINE_PHASE_ON_EXIT, COMPTIME_PIPELINE_PHASE_PRECONDITIONS,
};
pub use route::COMPTIME_ROUTE_FLAG_WILDCARD;
pub use turso_verify::{TURSO_FLAG_CHECK_EXPECTED_PARAMS, TURSO_FLAG_VERIFY_REVERSIBILITY};
pub use vite::{
    VITE_ERR_BAD_JSON, VITE_ERR_BUFFER_TOO_SMALL, VITE_ERR_INVALID_ARGS, VITE_ERR_MISSING_FILE,
    VITE_ERR_MISSING_KEY, VITE_KIND_CONTENT_TYPE, VITE_KIND_COUNT, VITE_KIND_ETAG,
    VITE_KIND_IS_IMMUTABLE, VITE_KIND_RAW_BYTES, VITE_KIND_TOTAL_MIME_BYTES,
    VITE_KIND_TOTAL_RAW_BYTES, VITE_KIND_TOTAL_URL_BYTES, VITE_KIND_URL_PATH,
};

use ffi_util::{
    ErrBuf, OutBuf, clear_err_len, fail_with_error, read_raw_bytes, read_utf8_arg,
    read_utf8_usize, write_bytes_or_len, write_error_diagnostic, write_out_bytes_usize,
};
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

/// Verify `<static_dir>/manifest.json`, resolve `logical_key`, and join `url_prefix` + resolved
/// relative asset path with canonical slash normalization and RFC 3986 path-segment validation.
///
/// Writes the resulting UTF-8 URL into `(out_ptr, out_cap, out_len)` and returns
/// [`COMPTIME_OK`] (`0`). If `out_cap` is smaller than the required length (including `0` for
/// size probing), writes the exact required byte length to `*out_len` and returns
/// [`COMPTIME_ERR_BUFFER_TOO_SMALL`] (`2`). On any failure, writes a UTF-8 diagnostic into
/// `(err_ptr, err_cap, err_len)` and returns a non-zero `COMPTIME_ERR_*` status.
///
/// # Safety
/// - `static_dir_ptr`, `prefix_ptr`, and `key_ptr` must be readable for their respective lengths
///   when those lengths are non-zero.
/// - `out_len` must be writable when non-null.
/// - `out_ptr` must be writable for `out_cap` bytes when non-null and `out_cap > 0`.
/// - `err_ptr` / `err_len` must be writable for their declared capacities when non-null.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn mandrill_comptime_vite_resolve_full_url_v1(
    static_dir_ptr: *const u8,
    static_dir_len: usize,
    prefix_ptr: *const u8,
    prefix_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    err_ptr: *mut u8,
    err_cap: usize,
    err_len: *mut usize,
) -> i32 {
    let err = ErrBuf {
        ptr: err_ptr,
        cap: err_cap,
        len: err_len,
    };
    let out = OutBuf {
        ptr: out_ptr,
        cap: out_cap,
        len: out_len,
    };
    catch_ffi(|| {
        // SAFETY: caller guarantees input slices are readable for their declared lengths.
        let static_dir = match unsafe { read_utf8_usize(static_dir_ptr, static_dir_len) } {
            Ok(s) => s,
            Err(reason) => {
                // SAFETY: caller upholds `err` writability contract.
                return Ok(unsafe {
                    fail_with_error(
                        err,
                        COMPTIME_ERR_INVALID_ARG,
                        &format!("invalid static_dir: {reason}"),
                    )
                });
            }
        };
        // SAFETY: caller guarantees input slices are readable for their declared lengths.
        let prefix = match unsafe { read_utf8_usize(prefix_ptr, prefix_len) } {
            Ok(s) => s,
            Err(reason) => {
                // SAFETY: caller upholds `err` writability contract.
                return Ok(unsafe {
                    fail_with_error(
                        err,
                        COMPTIME_ERR_INVALID_ARG,
                        &format!("invalid url_prefix: {reason}"),
                    )
                });
            }
        };
        // SAFETY: caller guarantees input slices are readable for their declared lengths.
        let key = match unsafe { read_utf8_usize(key_ptr, key_len) } {
            Ok(s) => s,
            Err(reason) => {
                // SAFETY: caller upholds `err` writability contract.
                return Ok(unsafe {
                    fail_with_error(
                        err,
                        COMPTIME_ERR_INVALID_ARG,
                        &format!("invalid logical_key: {reason}"),
                    )
                });
            }
        };

        match vite::resolve_vite_full_url(static_dir, prefix, key) {
            // SAFETY: `out` and `err` pointers are validated inside `write_out_bytes_usize`.
            Ok(full_url) => Ok(unsafe { write_out_bytes_usize(full_url.as_bytes(), out, err) }),
            // SAFETY: caller upholds `err` writability contract.
            Err((status, msg)) => Ok(unsafe { fail_with_error(err, status, &msg) }),
        }
    })
    .unwrap_or_else(|| {
        // SAFETY: caller upholds `err` writability contract.
        unsafe {
            fail_with_error(
                err,
                COMPTIME_ERR_INTERNAL_PANIC,
                "internal panic in mandrill_comptime_vite_resolve_full_url_v1",
            )
        }
    })
}

/// Write `ParsedRoutePattern` outputs into `(out_sig, out_params, out_flags)` atomically.
///
/// Always populates both `*out_sig.len` and `*out_params.len` (plus `*out_flags` when non-null)
/// on [`COMPTIME_ERR_BUFFER_TOO_SMALL`] so a single probe call learns both exact sizes.
///
/// # Safety
/// Output pointers must satisfy the C-ABI writability contract when non-null.
unsafe fn write_parsed_route_outputs(
    parsed: &route::ParsedRoutePattern,
    out_sig: OutBuf,
    out_params: OutBuf,
    out_flags: *mut u32,
    err: ErrBuf,
) -> i32 {
    if out_sig.len.is_null() || out_params.len.is_null() {
        // SAFETY: caller upholds `err` writability contract.
        return unsafe {
            fail_with_error(
                err,
                COMPTIME_ERR_INVALID_ARG,
                "out_sig_len and out_params_len must not be null",
            )
        };
    }

    let sig_bytes = parsed.signature.as_bytes();
    let param_bytes = parsed.params_newline_separated.as_bytes();

    if !out_flags.is_null() {
        // SAFETY: caller guarantees `out_flags` is writable for one `u32` when non-null.
        unsafe {
            core::ptr::write_unaligned(out_flags, parsed.flags);
        }
    }

    if sig_bytes.len() > out_sig.cap || param_bytes.len() > out_params.cap {
        // SAFETY: both length pointers validated non-null above.
        unsafe {
            core::ptr::write_unaligned(out_sig.len, sig_bytes.len());
            core::ptr::write_unaligned(out_params.len, param_bytes.len());
        }
        let msg = format!(
            "output buffer too small: sig needs {} bytes (cap {}), params needs {} bytes (cap {})",
            sig_bytes.len(),
            out_sig.cap,
            param_bytes.len(),
            out_params.cap
        );
        // SAFETY: caller upholds `err` writability contract.
        return unsafe { fail_with_error(err, COMPTIME_ERR_BUFFER_TOO_SMALL, &msg) };
    }

    if (!sig_bytes.is_empty() && out_sig.ptr.is_null())
        || (!param_bytes.is_empty() && out_params.ptr.is_null())
    {
        // SAFETY: both length pointers validated non-null above.
        unsafe {
            core::ptr::write_unaligned(out_sig.len, 0);
            core::ptr::write_unaligned(out_params.len, 0);
        }
        // SAFETY: caller upholds `err` writability contract.
        return unsafe {
            fail_with_error(
                err,
                COMPTIME_ERR_INVALID_ARG,
                "output buffer pointer is null for non-empty route output",
            )
        };
    }

    if !sig_bytes.is_empty() {
        // SAFETY: `out_sig.ptr` non-null and `out_sig.cap >= sig_bytes.len()`.
        unsafe {
            core::ptr::copy_nonoverlapping(sig_bytes.as_ptr(), out_sig.ptr, sig_bytes.len());
        }
    }
    if !param_bytes.is_empty() {
        // SAFETY: `out_params.ptr` non-null and `out_params.cap >= param_bytes.len()`.
        unsafe {
            core::ptr::copy_nonoverlapping(param_bytes.as_ptr(), out_params.ptr, param_bytes.len());
        }
    }

    // SAFETY: both length pointers validated non-null above.
    unsafe {
        core::ptr::write_unaligned(out_sig.len, sig_bytes.len());
        core::ptr::write_unaligned(out_params.len, param_bytes.len());
        clear_err_len(err);
    }
    COMPTIME_OK
}

/// Join `prefix` + `pattern`, validate strictly against `compile_route_pattern` rules, and write:
/// - `out_sig`: canonical conflict-detection signature (`{param}` -> `{}`, `*rest`/`{*rest}` -> `{*}`)
/// - `out_params`: newline-separated (`'\n'`, `0x0A`) ordered capture parameter names (empty when 0 captures)
/// - `*out_flags`: bit `0` (`COMPTIME_ROUTE_FLAG_WILDCARD = 1`) set when a wildcard/traverse segment is present
///
/// # Safety
/// - `prefix_ptr` and `pattern_ptr` must be readable for their respective lengths when non-zero.
/// - `out_sig_len` and `out_params_len` must be writable when non-null.
/// - `out_sig_ptr`, `out_params_ptr`, `out_flags`, `err_ptr`, and `err_len` must be writable for
///   their respective capacities when non-null.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn mandrill_comptime_parse_route_pattern_v1(
    prefix_ptr: *const u8,
    prefix_len: usize,
    pattern_ptr: *const u8,
    pattern_len: usize,
    out_sig_ptr: *mut u8,
    out_sig_cap: usize,
    out_sig_len: *mut usize,
    out_params_ptr: *mut u8,
    out_params_cap: usize,
    out_params_len: *mut usize,
    out_flags: *mut u32,
    err_ptr: *mut u8,
    err_cap: usize,
    err_len: *mut usize,
) -> i32 {
    let err = ErrBuf {
        ptr: err_ptr,
        cap: err_cap,
        len: err_len,
    };
    let out_sig = OutBuf {
        ptr: out_sig_ptr,
        cap: out_sig_cap,
        len: out_sig_len,
    };
    let out_params = OutBuf {
        ptr: out_params_ptr,
        cap: out_params_cap,
        len: out_params_len,
    };
    catch_ffi(|| {
        // SAFETY: caller guarantees input slices are readable for their declared lengths.
        let prefix = match unsafe { read_utf8_usize(prefix_ptr, prefix_len) } {
            Ok(s) => s,
            Err(reason) => {
                // SAFETY: caller upholds `err` writability contract.
                return Ok(unsafe {
                    fail_with_error(
                        err,
                        COMPTIME_ERR_INVALID_ARG,
                        &format!("invalid route prefix: {reason}"),
                    )
                });
            }
        };
        // SAFETY: caller guarantees input slices are readable for their declared lengths.
        let pattern = match unsafe { read_utf8_usize(pattern_ptr, pattern_len) } {
            Ok(s) => s,
            Err(reason) => {
                // SAFETY: caller upholds `err` writability contract.
                return Ok(unsafe {
                    fail_with_error(
                        err,
                        COMPTIME_ERR_INVALID_ARG,
                        &format!("invalid route pattern: {reason}"),
                    )
                });
            }
        };

        match route::parse_route_pattern(prefix, pattern) {
            Ok(parsed) => {
                // SAFETY: output buffers validated inside `write_parsed_route_outputs`.
                Ok(unsafe {
                    write_parsed_route_outputs(&parsed, out_sig, out_params, out_flags, err)
                })
            }
            // SAFETY: caller upholds `err` writability contract.
            Err(msg) => Ok(unsafe { fail_with_error(err, COMPTIME_ERR_INVALID_ARG, &msg) }),
        }
    })
    .unwrap_or_else(|| {
        // SAFETY: caller upholds `err` writability contract.
        unsafe {
            fail_with_error(
                err,
                COMPTIME_ERR_INTERNAL_PANIC,
                "internal panic in mandrill_comptime_parse_route_pattern_v1",
            )
        }
    })
}

/// Validate a Layer-1 `Pipeline` stage's phase (`0=before`, `1=preconditions`, `2=after`,
/// `3=on_exit`), stage name (`snake_case` and `kebab-case` aliases matching `http.rs`), and
/// key/value parameter constraints.
///
/// Returns [`COMPTIME_OK`] (`0`) on success, [`COMPTIME_ERR_CONFLICT`] (`5`) on incompatible
/// phase placement, or [`COMPTIME_ERR_INVALID_ARG`] (`1`) on invalid phase/name/parameters.
///
/// # Safety
/// - `name_ptr`, `key_ptr`, and `val_ptr` must be readable for their respective lengths when non-zero.
/// - `err_ptr` and `err_len` must be writable for their declared capacities when non-null.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn mandrill_comptime_validate_pipeline_stage_v1(
    phase_code: u32,
    name_ptr: *const u8,
    name_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    val_ptr: *const u8,
    val_len: usize,
    err_ptr: *mut u8,
    err_cap: usize,
    err_len: *mut usize,
) -> i32 {
    let err = ErrBuf {
        ptr: err_ptr,
        cap: err_cap,
        len: err_len,
    };
    catch_ffi(|| {
        // SAFETY: caller guarantees input slices are readable for their declared lengths.
        let name = match unsafe { read_utf8_usize(name_ptr, name_len) } {
            Ok(s) => s,
            Err(reason) => {
                // SAFETY: caller upholds `err` writability contract.
                return Ok(unsafe {
                    fail_with_error(
                        err,
                        COMPTIME_ERR_INVALID_ARG,
                        &format!("Invalid pipeline stage name: {reason}"),
                    )
                });
            }
        };
        // SAFETY: caller guarantees input slices are readable for their declared lengths.
        let key = match unsafe { read_utf8_usize(key_ptr, key_len) } {
            Ok(s) => s,
            Err(reason) => {
                // SAFETY: caller upholds `err` writability contract.
                return Ok(unsafe {
                    fail_with_error(
                        err,
                        COMPTIME_ERR_INVALID_ARG,
                        &format!("Invalid pipeline stage key: {reason}"),
                    )
                });
            }
        };
        // SAFETY: caller guarantees input slices are readable for their declared lengths.
        let val = match unsafe { read_utf8_usize(val_ptr, val_len) } {
            Ok(s) => s,
            Err(reason) => {
                // SAFETY: caller upholds `err` writability contract.
                return Ok(unsafe {
                    fail_with_error(
                        err,
                        COMPTIME_ERR_INVALID_ARG,
                        &format!("Invalid pipeline stage value: {reason}"),
                    )
                });
            }
        };

        match pipeline::validate_pipeline_stage(phase_code, name, key, val) {
            Ok(()) => {
                // SAFETY: caller upholds `err` writability contract.
                unsafe {
                    clear_err_len(err);
                }
                Ok(COMPTIME_OK)
            }
            // SAFETY: caller upholds `err` writability contract.
            Err((status, msg)) => Ok(unsafe { fail_with_error(err, status, &msg) }),
        }
    })
    .unwrap_or_else(|| {
        // SAFETY: caller upholds `err` writability contract.
        unsafe {
            fail_with_error(
                err,
                COMPTIME_ERR_INTERNAL_PANIC,
                "internal panic in mandrill_comptime_validate_pipeline_stage_v1",
            )
        }
    })
}

/// Validate and canonicalize an RFC 5646 / `BCP-47` language tag.
///
/// Validates via `effect_server_web::localization::CultureId` and applies RFC 5646 §2.1.1 casing
/// (accepting `'-'` or `'_'`, producing canonical tags such as `en-US`, `fr-FR`, `zh-Hant-TW`,
/// and `es-419`).
///
/// # Safety
/// - `raw_ptr` must be readable for `raw_len` bytes when non-zero.
/// - `out_len` must be writable when non-null; `out_ptr` must be writable for `out_cap` bytes when
///   non-null and `out_cap > 0`.
/// - `err_ptr` and `err_len` must be writable for their declared capacities when non-null.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn mandrill_comptime_canonicalize_bcp47_v1(
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    err_ptr: *mut u8,
    err_cap: usize,
    err_len: *mut usize,
) -> i32 {
    let err = ErrBuf {
        ptr: err_ptr,
        cap: err_cap,
        len: err_len,
    };
    let out = OutBuf {
        ptr: out_ptr,
        cap: out_cap,
        len: out_len,
    };
    catch_ffi(|| {
        // SAFETY: caller guarantees `raw_ptr` is readable for `raw_len` bytes when non-zero.
        let raw = match unsafe { read_utf8_usize(raw_ptr, raw_len) } {
            Ok(s) => s,
            Err(reason) => {
                // SAFETY: caller upholds `err` writability contract.
                return Ok(unsafe {
                    fail_with_error(
                        err,
                        COMPTIME_ERR_INVALID_ARG,
                        &format!("invalid BCP-47 tag: {reason}"),
                    )
                });
            }
        };

        match locale::canonicalize_bcp47(raw) {
            // SAFETY: `out` and `err` pointers are validated inside `write_out_bytes_usize`.
            Ok(canonical) => Ok(unsafe { write_out_bytes_usize(canonical.as_bytes(), out, err) }),
            // SAFETY: caller upholds `err` writability contract.
            Err(msg) => Ok(unsafe { fail_with_error(err, COMPTIME_ERR_INVALID_ARG, &msg) }),
        }
    })
    .unwrap_or_else(|| {
        // SAFETY: caller upholds `err` writability contract.
        unsafe {
            fail_with_error(
                err,
                COMPTIME_ERR_INTERNAL_PANIC,
                "internal panic in mandrill_comptime_canonicalize_bcp47_v1",
            )
        }
    })
}

/// Validate an HTML5/SVG/Datastar tag (`kind == 0`) or attribute (`kind == 1`) identifier using
/// `effect_html::security` rules.
///
/// - When `kind == 0`: validates tag syntax (`^[A-Za-z][A-Za-z0-9-]*$`) and writes `1` into
///   `*out_is_void` (if non-null) for `HTML5` void elements (`area`, `base`, `br`, `col`, `embed`,
///   `hr`, `img`, `input`, `link`, `meta`, `param`, `source`, `track`, `wbr`), else `0`.
/// - When `kind == 1`: validates attribute syntax, rejects inline `on*` event handlers, and
///   writes `0` into `*out_is_void` (if non-null).
///
/// # Safety
/// - `ident_ptr` must be readable for `ident_len` bytes when non-zero.
/// - `out_is_void`, `err_ptr`, and `err_len` must be writable when non-null.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn mandrill_comptime_validate_html_ident_v1(
    kind: u32,
    ident_ptr: *const u8,
    ident_len: usize,
    out_is_void: *mut u8,
    err_ptr: *mut u8,
    err_cap: usize,
    err_len: *mut usize,
) -> i32 {
    let err = ErrBuf {
        ptr: err_ptr,
        cap: err_cap,
        len: err_len,
    };
    catch_ffi(|| {
        // SAFETY: caller guarantees `ident_ptr` is readable for `ident_len` bytes when non-zero.
        let ident = match unsafe { read_utf8_usize(ident_ptr, ident_len) } {
            Ok(s) => s,
            Err(reason) => {
                // SAFETY: caller upholds `err` writability contract.
                return Ok(unsafe {
                    fail_with_error(
                        err,
                        COMPTIME_ERR_INVALID_ARG,
                        &format!("invalid HTML identifier: {reason}"),
                    )
                });
            }
        };

        match html_ident::validate_html_ident(kind, ident) {
            Ok(is_void) => {
                if !out_is_void.is_null() {
                    // SAFETY: caller guarantees `out_is_void` is writable for one `u8` when non-null.
                    unsafe {
                        core::ptr::write_unaligned(out_is_void, u8::from(is_void));
                    }
                }
                // SAFETY: caller upholds `err` writability contract.
                unsafe {
                    clear_err_len(err);
                }
                Ok(COMPTIME_OK)
            }
            // SAFETY: caller upholds `err` writability contract.
            Err(msg) => Ok(unsafe { fail_with_error(err, COMPTIME_ERR_INVALID_ARG, &msg) }),
        }
    })
    .unwrap_or_else(|| {
        // SAFETY: caller upholds `err` writability contract.
        unsafe {
            fail_with_error(
                err,
                COMPTIME_ERR_INTERNAL_PANIC,
                "internal panic in mandrill_comptime_validate_html_ident_v1",
            )
        }
    })
}

/// Strictly parse RFC 8259 UTF-8 JSON bytes at compile time into the compact binary TLV AST
/// format (two-phase sizing via `out_ptr`/`out_cap`/`out_len`).
///
/// # Safety
/// - `json_ptr` must be readable for `json_len` bytes when `json_len > 0`.
/// - `out_len` must be writable when non-null; `out_ptr` must be writable for `out_cap` bytes
///   when non-null and `out_cap > 0`.
/// - `err_ptr` and `err_len` must be writable for their declared capacities when non-null.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn mandrill_comptime_parse_json_tlv_v1(
    json_ptr: *const u8,
    json_len: usize,
    max_depth: u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    err_ptr: *mut u8,
    err_cap: usize,
    err_len: *mut usize,
) -> i32 {
    let err = ErrBuf {
        ptr: err_ptr,
        cap: err_cap,
        len: err_len,
    };
    let out = OutBuf {
        ptr: out_ptr,
        cap: out_cap,
        len: out_len,
    };
    catch_ffi(|| {
        // SAFETY: caller guarantees `json_ptr` is readable for `json_len` bytes when non-zero.
        let json_bytes = match unsafe { read_raw_bytes(json_ptr, json_len as u64) } {
            Ok(b) => b,
            Err(reason) => {
                // SAFETY: caller upholds `err` writability contract.
                return Ok(unsafe {
                    fail_with_error(
                        err,
                        COMPTIME_ERR_INVALID_ARG,
                        &format!("invalid JSON input slice: {reason}"),
                    )
                });
            }
        };

        match json_tlv::parse_json_to_tlv(json_bytes, max_depth) {
            // SAFETY: `out` and `err` pointers are validated inside `write_out_bytes_usize`.
            Ok(encoded) => Ok(unsafe { write_out_bytes_usize(&encoded, out, err) }),
            // SAFETY: caller upholds `err` writability contract.
            Err(msg) => Ok(unsafe { fail_with_error(err, COMPTIME_ERR_INVALID_ARG, &msg) }),
        }
    })
    .unwrap_or_else(|| {
        // SAFETY: caller upholds `err` writability contract.
        unsafe {
            fail_with_error(
                err,
                COMPTIME_ERR_INTERNAL_PANIC,
                "internal panic in mandrill_comptime_parse_json_tlv_v1",
            )
        }
    })
}
