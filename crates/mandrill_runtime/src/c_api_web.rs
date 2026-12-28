//! Thin C-ABI exports for `crates/effect_server_web` (CSP, HSTS, CORS, `PinnedCatalog` i18n,
//! Vite manifests, RFC 9110 static files, and Prometheus exposition) matching
//! `cl/mandrill_ffi/web.lisp` 1-for-1 (all 24 symbols).

use crate::abi::{
    MandrillAvailabilityConfig, MandrillDiagnosticsSnapshot, MandrillHeaderPair,
    MandrillI18nLimitsConfig, MandrillOutputCacheConfig, MandrillOutputCacheStats,
    MandrillPrometheusHostConfig, MandrillRuntime, MandrillStatus, MandrillSubsystem,
    MandrillWebPolicyConfig, MandrillWebSecurityConfig,
};
use crate::ffi::{
    OutBuf, read_bytes, read_slice_utf8, read_utf8, run_ffi, run_ffi_rt, write_out_bytes,
    write_out_scalar, write_out_str, write_two_out_bytes,
};
use crate::http_helpers::{format_headers_text, pack_headers_binary};
use crate::web::{self, WebState};
use crate::web_subsystems::DashboardConfigInput;

const unsafe fn copy_out_buf(buf: &OutBuf<'_>) -> Result<(), MandrillStatus> {
    if buf.src.is_empty() {
        return Ok(());
    }
    if buf.ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: `buf.ptr` has at least `buf.src.len()` writable bytes.
    unsafe { core::ptr::copy_nonoverlapping(buf.src.as_ptr(), buf.ptr, buf.src.len()) };
    Ok(())
}

const unsafe fn write_three_out_bytes(
    first: &OutBuf<'_>,
    second: &OutBuf<'_>,
    third: &OutBuf<'_>,
) -> Result<(), MandrillStatus> {
    if first.len.is_null() || second.len.is_null() || third.len.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: all three length pointers checked non-null and guaranteed writable.
    unsafe {
        first.len.write(first.src.len());
        second.len.write(second.src.len());
        third.len.write(third.src.len());
    }
    if first.cap < first.src.len() || second.cap < second.src.len() || third.cap < third.src.len() {
        return Err(MandrillStatus::MemoryUnderbudget);
    }
    // SAFETY: capacities verified above.
    unsafe {
        if let Err(status) = copy_out_buf(first) {
            return Err(status);
        }
        if let Err(status) = copy_out_buf(second) {
            return Err(status);
        }
        if let Err(status) = copy_out_buf(third) {
            return Err(status);
        }
    }
    Ok(())
}

const unsafe fn read_f64_slice<'a>(
    ptr: *const f64,
    count: usize,
) -> Result<&'a [f64], MandrillStatus> {
    if count == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `ptr..count` is readable for `'a`.
    Ok(unsafe { core::slice::from_raw_parts(ptr, count) })
}

unsafe fn read_pairs<'a>(
    ptr: *const MandrillHeaderPair,
    count: usize,
) -> Result<Vec<(&'a str, &'a str)>, MandrillStatus> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `ptr..count` is readable for `'a`.
    let raw = unsafe { core::slice::from_raw_parts(ptr, count) };
    let mut out = Vec::with_capacity(count);
    for &pair in raw {
        // SAFETY: slice fields valid for `'a`.
        let k = unsafe { read_slice_utf8(pair.name)? };
        // SAFETY: slice fields valid for `'a`.
        let v = unsafe { read_slice_utf8(pair.value)? };
        out.push((k, v));
    }
    Ok(out)
}

/// Configure Layer-1 `effect_server_web::security::Security` on `runtime`.
///
/// # Safety
/// `runtime` and `config` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_configure(
    runtime: *mut MandrillRuntime,
    config: *const MandrillWebSecurityConfig,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            if config.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillWebSecurityConfig"));
            }
            rt.web.configure(rt, &*config)
        })
    }
}

/// Generate a CSPRNG CSP nonce and rendered `Content-Security-Policy` header atomically.
///
/// # Safety
/// `runtime` and output buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_generate_csp_header(
    runtime: *mut MandrillRuntime,
    out_nonce_ptr: *mut u8,
    out_nonce_cap: usize,
    out_nonce_len: *mut usize,
    out_header_ptr: *mut u8,
    out_header_cap: usize,
    out_header_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let (nonce, hdr) = rt.web.generate_csp_header(rt)?;
            write_two_out_bytes(
                &OutBuf {
                    src: nonce.as_bytes(),
                    ptr: out_nonce_ptr,
                    cap: out_nonce_cap,
                    len: out_nonce_len,
                },
                &OutBuf {
                    src: hdr.as_bytes(),
                    ptr: out_header_ptr,
                    cap: out_header_cap,
                    len: out_header_len,
                },
            )
            .map_err(|st| (st, "CSP header output buffer underbudget"))
        })
    }
}

/// Validate `origin` against configured `effect_server_web::security::CorsOrigin` allowlist.
///
/// # Safety
/// `runtime` and `origin_ptr..origin_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_check_cors_origin(
    runtime: *mut MandrillRuntime,
    origin_ptr: *const u8,
    origin_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let origin = read_utf8(origin_ptr, origin_len).map_err(|st| (st, "invalid origin"))?;
            rt.web.check_cors_origin(origin)
        })
    }
}

/// Register and immediately publish a single `effect_server_web::localization` entry.
///
/// # Safety
/// `runtime` and UTF-8 slices must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_register(
    runtime: *mut MandrillRuntime,
    locale_ptr: *const u8,
    locale_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    message_ptr: *const u8,
    message_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let locale = read_utf8(locale_ptr, locale_len).map_err(|st| (st, "invalid locale"))?;
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid key"))?;
            let msg = read_utf8(message_ptr, message_len).map_err(|st| (st, "invalid message"))?;
            rt.web.i18n_register(rt, locale, key, msg)
        })
    }
}

/// Stage an i18n entry without publishing a new catalog generation yet.
///
/// # Safety
/// `runtime` and UTF-8 slices must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_stage(
    runtime: *mut MandrillRuntime,
    locale_ptr: *const u8,
    locale_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    message_ptr: *const u8,
    message_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let locale = read_utf8(locale_ptr, locale_len).map_err(|st| (st, "invalid locale"))?;
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid key"))?;
            let msg = read_utf8(message_ptr, message_len).map_err(|st| (st, "invalid message"))?;
            rt.web.i18n_stage(locale, key, msg)
        })
    }
}

/// Atomically publish all staged i18n entries into one new catalog generation.
///
/// # Safety
/// `runtime` and `out_generation_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_publish(
    runtime: *mut MandrillRuntime,
    out_generation_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let gen_id = rt.web.i18n_publish(rt)?;
            write_out_scalar(out_generation_id, gen_id)
                .map_err(|st| (st, "null out_generation_id"))
        })
    }
}

/// Load all `<locale>.json` files from `dir_ptr` and publish ONE atomic catalog generation.
///
/// # Safety
/// `runtime`, `dir_ptr`, and output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_load_dir(
    runtime: *mut MandrillRuntime,
    dir_ptr: *const u8,
    dir_len: usize,
    out_generation_id: *mut u64,
    out_entry_count: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let dir = read_utf8(dir_ptr, dir_len).map_err(|st| (st, "invalid dir path"))?;
            let (gen_id, count) = rt.web.i18n_load_dir(rt, dir)?;
            write_out_scalar(out_generation_id, gen_id)
                .map_err(|st| (st, "null out_generation_id"))?;
            write_out_scalar(out_entry_count, count).map_err(|st| (st, "null out_entry_count"))
        })
    }
}

/// Pin current catalog generation and negotiate the request's winning locale.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_pin_request(
    runtime: *mut MandrillRuntime,
    accept_language_ptr: *const u8,
    accept_language_len: usize,
    explicit_locale_ptr: *const u8,
    explicit_locale_len: usize,
    out_generation_id: *mut u64,
    out_locale_ptr: *mut u8,
    out_locale_cap: usize,
    out_locale_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let accept = read_utf8(accept_language_ptr, accept_language_len)
                .map_err(|st| (st, "invalid Accept-Language"))?;
            let explicit = read_utf8(explicit_locale_ptr, explicit_locale_len)
                .map_err(|st| (st, "invalid explicit locale"))?;
            let (gen_id, locale) = rt.web.i18n_pin_request(accept, explicit)?;
            write_out_scalar(out_generation_id, gen_id)
                .map_err(|st| (st, "null out_generation_id"))?;
            write_out_str(&locale, out_locale_ptr, out_locale_cap, out_locale_len)
                .map_err(|st| (st, "pin_request locale buffer underbudget"))
        })
    }
}

/// Translate `key` against the active catalog generation.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_translate(
    runtime: *mut MandrillRuntime,
    accept_language_ptr: *const u8,
    accept_language_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    out_locale_ptr: *mut u8,
    out_locale_cap: usize,
    out_locale_len: *mut usize,
    out_text_ptr: *mut u8,
    out_text_cap: usize,
    out_text_len: *mut usize,
) -> i32 {
    // SAFETY: forwarded to `mandrill_web_i18n_translate_args` with zero args.
    unsafe {
        mandrill_web_i18n_translate_args(
            runtime,
            0,
            accept_language_ptr,
            accept_language_len,
            key_ptr,
            key_len,
            core::ptr::null(),
            0,
            out_locale_ptr,
            out_locale_cap,
            out_locale_len,
            out_text_ptr,
            out_text_cap,
            out_text_len,
        )
    }
}

/// Format `key` with named `args` against `generation_id` (`0` = active).
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_translate_args(
    runtime: *mut MandrillRuntime,
    generation_id: u64,
    locale_or_accept_ptr: *const u8,
    locale_or_accept_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    args_ptr: *const MandrillHeaderPair,
    args_len: usize,
    out_locale_ptr: *mut u8,
    out_locale_cap: usize,
    out_locale_len: *mut usize,
    out_text_ptr: *mut u8,
    out_text_cap: usize,
    out_text_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let loc = read_utf8(locale_or_accept_ptr, locale_or_accept_len)
                .map_err(|st| (st, "invalid locale/accept"))?;
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid key"))?;
            let args = read_pairs(args_ptr, args_len).map_err(|st| (st, "invalid i18n args"))?;
            let (winner, text) = rt.web.i18n_translate_args(generation_id, loc, key, &args)?;
            write_two_out_bytes(
                &OutBuf {
                    src: winner.as_bytes(),
                    ptr: out_locale_ptr,
                    cap: out_locale_cap,
                    len: out_locale_len,
                },
                &OutBuf {
                    src: text.as_bytes(),
                    ptr: out_text_ptr,
                    cap: out_text_cap,
                    len: out_text_len,
                },
            )
            .map_err(|st| (st, "i18n translate output buffer underbudget"))
        })
    }
}

/// Format `key` directly into an active `effect_html` sink (HTML-escaped).
///
/// # Safety
/// `runtime` and UTF-8 slices must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_write_html_sink(
    runtime: *mut MandrillRuntime,
    accept_language_ptr: *const u8,
    accept_language_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    sink_id: u64,
) -> i32 {
    // SAFETY: forwarded with zero args.
    unsafe {
        mandrill_web_i18n_write_html_sink_args(
            runtime,
            0,
            accept_language_ptr,
            accept_language_len,
            key_ptr,
            key_len,
            core::ptr::null(),
            0,
            sink_id,
        )
    }
}

/// Format `key` with named `args` directly into an active `effect_html` sink (HTML-escaped).
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_write_html_sink_args(
    runtime: *mut MandrillRuntime,
    generation_id: u64,
    locale_or_accept_ptr: *const u8,
    locale_or_accept_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    args_ptr: *const MandrillHeaderPair,
    args_len: usize,
    sink_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let loc = read_utf8(locale_or_accept_ptr, locale_or_accept_len)
                .map_err(|st| (st, "invalid locale/accept"))?;
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid key"))?;
            let args = read_pairs(args_ptr, args_len).map_err(|st| (st, "invalid i18n args"))?;
            rt.web
                .i18n_write_html_sink_args(generation_id, loc, key, &args, sink_id)
        })
    }
}

/// Load a Vite manifest from `dir_ptr`.
///
/// # Safety
/// `runtime`, `dir_ptr`, and `out_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_load_vite_manifest(
    runtime: *mut MandrillRuntime,
    dir_ptr: *const u8,
    dir_len: usize,
    out_count: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let dir = read_utf8(dir_ptr, dir_len).map_err(|st| (st, "invalid Vite dir"))?;
            let count = rt.web.load_vite_manifest(dir)?;
            write_out_scalar(out_count, count).map_err(|st| (st, "null out_count"))
        })
    }
}

/// Resolve a Vite logical asset key to its hashed output path.
///
/// # Safety
/// `runtime`, `key_ptr`, and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_resolve_vite_asset(
    runtime: *mut MandrillRuntime,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid Vite key"))?;
            let resolved = rt.web.resolve_vite_asset(key)?;
            write_out_str(&resolved, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "Vite asset buffer underbudget"))
        })
    }
}

/// Read a path-safe static file relative to configured `static_dir`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_read_static_file(
    runtime: *mut MandrillRuntime,
    rel_ptr: *const u8,
    rel_len: usize,
    range_ptr: *const u8,
    range_len: usize,
    inm_ptr: *const u8,
    inm_len: usize,
    out_status: *mut u16,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let rel = read_utf8(rel_ptr, rel_len).map_err(|st| (st, "invalid rel_path"))?;
            let range = read_utf8(range_ptr, range_len).map_err(|st| (st, "invalid range"))?;
            let inm = read_utf8(inm_ptr, inm_len).map_err(|st| (st, "invalid If-None-Match"))?;
            let res = rt.web.read_static_file_full(&crate::web::StaticFileRequest {
                prefix: "",
                root_dir: "",
                req_path: rel,
                range_hdr: range,
                inm_hdr: inm,
                max_age_secs: 0,
                immutable: false,
            })?;
            write_out_scalar(out_status, res.status).map_err(|st| (st, "null out_status"))?;
            write_out_bytes(&res.body, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "static file output buffer underbudget"))
        })
    }
}

/// Read a path-safe static file with text headers (`Name: Value\r\n`) and total size.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_read_static_file_meta(
    runtime: *mut MandrillRuntime,
    rel_ptr: *const u8,
    rel_len: usize,
    range_ptr: *const u8,
    range_len: usize,
    inm_ptr: *const u8,
    inm_len: usize,
    out_status: *mut u16,
    out_total_size: *mut u64,
    out_headers_ptr: *mut u8,
    out_headers_cap: usize,
    out_headers_len: *mut usize,
    out_body_ptr: *mut u8,
    out_body_cap: usize,
    out_body_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let rel = read_utf8(rel_ptr, rel_len).map_err(|st| (st, "invalid rel_path"))?;
            let range = read_utf8(range_ptr, range_len).map_err(|st| (st, "invalid range"))?;
            let inm = read_utf8(inm_ptr, inm_len).map_err(|st| (st, "invalid If-None-Match"))?;
            let res = rt.web.read_static_file_full(&crate::web::StaticFileRequest {
                prefix: "",
                root_dir: "",
                req_path: rel,
                range_hdr: range,
                inm_hdr: inm,
                max_age_secs: 0,
                immutable: false,
            })?;
            write_out_scalar(out_status, res.status).map_err(|st| (st, "null out_status"))?;
            write_out_scalar(out_total_size, res.total_size)
                .map_err(|st| (st, "null out_total_size"))?;
            let hdr_text = format_headers_text(&res.headers);
            write_two_out_bytes(
                &OutBuf {
                    src: hdr_text.as_bytes(),
                    ptr: out_headers_ptr,
                    cap: out_headers_cap,
                    len: out_headers_len,
                },
                &OutBuf {
                    src: &res.body,
                    ptr: out_body_ptr,
                    cap: out_body_cap,
                    len: out_body_len,
                },
            )
            .map_err(|st| (st, "static file meta output underbudget"))
        })
    }
}

/// Read a path-safe static file with binary-packed headers (`ETag`, `Cache-Control`, `Content-Range`).
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_read_static_file_full(
    runtime: *mut MandrillRuntime,
    prefix_ptr: *const u8,
    prefix_len: usize,
    root_dir_ptr: *const u8,
    root_dir_len: usize,
    req_path_ptr: *const u8,
    req_path_len: usize,
    range_ptr: *const u8,
    range_len: usize,
    inm_ptr: *const u8,
    inm_len: usize,
    max_age_secs: u32,
    immutable: u8,
    out_status: *mut u16,
    out_headers_ptr: *mut u8,
    out_headers_cap: usize,
    out_headers_len: *mut usize,
    out_body_ptr: *mut u8,
    out_body_cap: usize,
    out_body_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let prefix = read_utf8(prefix_ptr, prefix_len).map_err(|st| (st, "invalid prefix"))?;
            let root = read_utf8(root_dir_ptr, root_dir_len).map_err(|st| (st, "invalid root"))?;
            let req = read_utf8(req_path_ptr, req_path_len).map_err(|st| (st, "invalid path"))?;
            let range = read_utf8(range_ptr, range_len).map_err(|st| (st, "invalid range"))?;
            let inm = read_utf8(inm_ptr, inm_len).map_err(|st| (st, "invalid If-None-Match"))?;
            let res = rt.web.read_static_file_full(&crate::web::StaticFileRequest {
                prefix,
                root_dir: root,
                req_path: req,
                range_hdr: range,
                inm_hdr: inm,
                max_age_secs,
                immutable: immutable != 0,
            })?;
            write_out_scalar(out_status, res.status).map_err(|st| (st, "null out_status"))?;
            let packed = pack_headers_binary(&res.headers)
                .map_err(|st| (st, "static header packing failed"))?;
            write_two_out_bytes(
                &OutBuf {
                    src: &packed,
                    ptr: out_headers_ptr,
                    cap: out_headers_cap,
                    len: out_headers_len,
                },
                &OutBuf {
                    src: &res.body,
                    ptr: out_body_ptr,
                    cap: out_body_cap,
                    len: out_body_len,
                },
            )
            .map_err(|st| (st, "static file full output underbudget"))
        })
    }
}

/// Increment a Prometheus counter via `effect_server_web::management::prometheus`.
///
/// # Safety
/// `runtime`, `name_ptr`, and `help_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_prometheus_inc_counter(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    help_ptr: *const u8,
    help_len: usize,
    delta: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid metric name"))?;
            let help = read_utf8(help_ptr, help_len).map_err(|st| (st, "invalid metric help"))?;
            rt.web.prometheus_inc_counter(name, help, delta)
        })
    }
}

/// Render Prometheus text exposition via `effect_server_web::management::prometheus`.
///
/// # Safety
/// `runtime` and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_prometheus_scrape(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let text = rt.web.prometheus_scrape()?;
            write_out_str(&text, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "Prometheus scrape output underbudget"))
        })
    }
}

/// Canonicalize a BCP 47 locale tag via `effect_server_web::localization::CultureId`.
///
/// # Safety
/// Input slice and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_canonicalize_locale(
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let raw = read_utf8(raw_ptr, raw_len)?;
            let canonical = web::canonicalize_locale(raw)?;
            write_out_str(&canonical, out_ptr, out_cap, out_len)
        }
    })
}

/// Extract lowercase primary language subtag via `effect_server_web::localization::CultureId`.
///
/// # Safety
/// Input slice and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_culture_primary_subtag(
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let raw = read_utf8(raw_ptr, raw_len)?;
            let subtag = web::culture_primary_subtag(raw)?;
            write_out_str(&subtag, out_ptr, out_cap, out_len)
        }
    })
}

/// Negotiate BCP 47 locale via `effect_server_web::localization::negotiate_accept_language`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_negotiate_locale(
    accept_ptr: *const u8,
    accept_len: usize,
    supported_ptr: *const MandrillHeaderPair,
    supported_count: usize,
    default_ptr: *const u8,
    default_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let accept = read_utf8(accept_ptr, accept_len)?;
            let supported = read_pairs(supported_ptr, supported_count)?;
            let default_loc = read_utf8(default_ptr, default_len)?;
            let winner = web::negotiate_locale(accept, &supported, default_loc)?;
            write_out_str(&winner, out_ptr, out_cap, out_len)
        }
    })
}

/// Compute a strong RFC 9110 quoted SHA-256 `ETag` via `effect_server_web::security::compute_strong_etag`.
///
/// # Safety
/// Input slice and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_compute_etag(
    body_ptr: *const u8,
    body_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let body = read_bytes(body_ptr, body_len)?;
            let etag = web::compute_etag_str(body)?;
            write_out_str(&etag, out_ptr, out_cap, out_len)
        }
    })
}

/// Evaluate RFC 9110 §13.1.2 `If-None-Match` via `effect_server::if_none_match_matches`.
///
/// # Safety
/// Input slices and `out_matched` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_if_none_match(
    header_ptr: *const u8,
    header_len: usize,
    etag_ptr: *const u8,
    etag_len: usize,
    out_matched: *mut u8,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let header = read_utf8(header_ptr, header_len)?;
            let etag = read_utf8(etag_ptr, etag_len)?;
            let matched = web::eval_if_none_match(header, etag)?;
            write_out_scalar(out_matched, u8::from(matched))
        }
    })
}

// ===========================================================================
// Phase R12: Full `crates/effect_server_web` C-ABI Exports (20 new symbols)
// ===========================================================================

/// Configure full Layer-1 `effect_server_web::security::Security` policy on `runtime`.
///
/// # Safety
/// `runtime` and `config` (including its borrowed slices) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_configure_policy(
    runtime: *mut MandrillRuntime,
    config: *const MandrillWebPolicyConfig,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            if config.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillWebPolicyConfig"));
            }
            rt.web.configure_policy(rt, &*config)
        })
    }
}

/// Resolve client IP, scheme, and authority via configured `TrustedForwarding::resolve`.
///
/// # Safety
/// All pointers, slice lengths, and output buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_resolve_forwarding(
    runtime: *mut MandrillRuntime,
    peer_addr_ptr: *const u8,
    peer_addr_len: usize,
    headers_ptr: *const MandrillHeaderPair,
    headers_len: usize,
    out_client_ptr: *mut u8,
    out_client_cap: usize,
    out_client_len: *mut usize,
    out_scheme_ptr: *mut u8,
    out_scheme_cap: usize,
    out_scheme_len: *mut usize,
    out_authority_ptr: *mut u8,
    out_authority_cap: usize,
    out_authority_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let peer = read_utf8(peer_addr_ptr, peer_addr_len)
                .map_err(|st| (st, "invalid peer_addr"))?;
            let headers =
                read_pairs(headers_ptr, headers_len).map_err(|st| (st, "invalid headers"))?;
            let (client, scheme, authority) = rt.web.resolve_forwarding(peer, &headers)?;
            write_three_out_bytes(
                &OutBuf {
                    src: client.as_bytes(),
                    ptr: out_client_ptr,
                    cap: out_client_cap,
                    len: out_client_len,
                },
                &OutBuf {
                    src: scheme.as_bytes(),
                    ptr: out_scheme_ptr,
                    cap: out_scheme_cap,
                    len: out_scheme_len,
                },
                &OutBuf {
                    src: authority.as_bytes(),
                    ptr: out_authority_ptr,
                    cap: out_authority_cap,
                    len: out_authority_len,
                },
            )
            .map_err(|st| (st, "resolve_forwarding output buffer underbudget"))
        })
    }
}

/// Evaluate a CORS preflight request via `CorsPolicy::native()` and return packed response headers.
///
/// # Safety
/// All pointers, slice lengths, and output buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_check_cors_preflight(
    runtime: *mut MandrillRuntime,
    origin_ptr: *const u8,
    origin_len: usize,
    req_method_ptr: *const u8,
    req_method_len: usize,
    req_headers_ptr: *const u8,
    req_headers_len: usize,
    out_allowed: *mut u8,
    out_headers_ptr: *mut u8,
    out_headers_cap: usize,
    out_headers_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let origin = read_utf8(origin_ptr, origin_len).map_err(|st| (st, "invalid origin"))?;
            let method =
                read_utf8(req_method_ptr, req_method_len).map_err(|st| (st, "invalid method"))?;
            let req_hdrs = read_utf8(req_headers_ptr, req_headers_len)
                .map_err(|st| (st, "invalid request headers"))?;
            let (allowed, hdrs) = rt.web.check_cors_preflight(origin, method, req_hdrs)?;
            write_out_scalar(out_allowed, u8::from(allowed))
                .map_err(|st| (st, "null out_allowed"))?;
            let packed = pack_headers_binary(&hdrs)
                .map_err(|st| (st, "CORS preflight header packing failed"))?;
            write_out_bytes(&packed, out_headers_ptr, out_headers_cap, out_headers_len)
                .map_err(|st| (st, "CORS preflight headers buffer underbudget"))
        })
    }
}

/// Configure `CatalogLimits`, `MissingMessage`, and `PreparedCatalogGenerations` in `REGION_WEB`.
///
/// # Safety
/// `runtime` and `config` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_configure_limits(
    runtime: *mut MandrillRuntime,
    config: *const MandrillI18nLimitsConfig,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            if config.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillI18nLimitsConfig"));
            }
            rt.web.i18n_configure_limits(rt, &*config)
        })
    }
}

/// Atomically reload the last loaded i18n directory through `CatalogRuntime::reload`.
///
/// # Safety
/// `runtime`, `out_generation_id`, and `out_entry_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_reload(
    runtime: *mut MandrillRuntime,
    out_generation_id: *mut u64,
    out_entry_count: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let (gen_id, count) = rt.web.i18n_reload(rt)?;
            write_out_scalar(out_generation_id, gen_id)
                .map_err(|st| (st, "null out_generation_id"))?;
            write_out_scalar(out_entry_count, count).map_err(|st| (st, "null out_entry_count"))
        })
    }
}

/// Configure partition-isolated regional `OutputCache` + `DependentReadThrough` in `REGION_WEB`.
///
/// # Safety
/// `runtime` and `config` (including its borrowed slices) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_output_cache_configure(
    runtime: *mut MandrillRuntime,
    config: *const MandrillOutputCacheConfig,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            if config.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillOutputCacheConfig"));
            }
            rt.web.output_cache_configure(rt, &*config)
        })
    }
}

/// Snapshot regional `OutputCache` hits/misses/bypasses/invalidations/entries/generation.
///
/// # Safety
/// `runtime` and `out_stats` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_output_cache_stats(
    runtime: *mut MandrillRuntime,
    out_stats: *mut MandrillOutputCacheStats,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            write_out_scalar(out_stats, rt.web.output_cache_stats())
                .map_err(|st| (st, "null out_stats"))
        })
    }
}

/// Monotonically invalidate a dependency tag via `DependentReadThrough::invalidate_dependency`.
///
/// # Safety
/// `runtime` and `dep_ptr..dep_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_cache_invalidate_dependency(
    runtime: *mut MandrillRuntime,
    dep_ptr: *const u8,
    dep_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let dep = read_utf8(dep_ptr, dep_len).map_err(|st| (st, "invalid dependency key"))?;
            rt.web.cache_invalidate_dependency(dep)
        })
    }
}

/// Initialize process-local `effect_server_web::admission::Maintenance` in `REGION_WEB`.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_maintenance_init(
    runtime: *mut MandrillRuntime,
    initial_mode: u32,
    retry_after_secs: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            rt.web.maintenance_init(rt, initial_mode, retry_after_secs)
        })
    }
}

/// Atomically publish a new `MaintenanceMode` (`0=Open`, `1=ReadOnly`, `2=Draining`).
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_maintenance_set_mode(
    runtime: *mut MandrillRuntime,
    mode: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            rt.web.maintenance_set_mode(mode)
        })
    }
}

/// Read the active `MaintenanceMode` (`0=Open`, `1=ReadOnly`, `2=Draining`).
///
/// # Safety
/// `runtime` and `out_mode` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_maintenance_get_mode(
    runtime: *mut MandrillRuntime,
    out_mode: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            write_out_scalar(out_mode, rt.web.maintenance_get_mode())
                .map_err(|st| (st, "null out_mode"))
        })
    }
}

/// Evaluate `Maintenance::decision(admission_class)` and pack rejection headers on denial.
///
/// # Safety
/// `runtime`, `out_admitted`, and output header buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_maintenance_check(
    runtime: *mut MandrillRuntime,
    admission_class: u32,
    out_admitted: *mut u8,
    out_headers_ptr: *mut u8,
    out_headers_cap: usize,
    out_headers_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let (admitted, hdrs) = rt.web.maintenance_check(admission_class)?;
            write_out_scalar(out_admitted, u8::from(admitted))
                .map_err(|st| (st, "null out_admitted"))?;
            let packed = if admitted {
                Vec::new()
            } else {
                pack_headers_binary(&hdrs)
                    .map_err(|st| (st, "maintenance header packing failed"))?
            };
            write_out_bytes(&packed, out_headers_ptr, out_headers_cap, out_headers_len)
                .map_err(|st| (st, "maintenance headers buffer underbudget"))
        })
    }
}

/// Configure `effect_server_web::availability::Availability` + `PreparedAvailability` in `REGION_WEB`.
///
/// # Safety
/// `runtime` and `config` (including its probes array) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_availability_configure(
    runtime: *mut MandrillRuntime,
    config: *const MandrillAvailabilityConfig,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            if config.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillAvailabilityConfig"));
            }
            rt.web.availability_configure(rt, &*config)
        })
    }
}

/// Execute probes for `role` (`0=Health`, `1=Readiness`, `2=Liveness`) and render official JSON report.
///
/// # Safety
/// `runtime` and all output pointers/buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_availability_report(
    runtime: *mut MandrillRuntime,
    role: u32,
    out_http_status: *mut u16,
    out_accepting_traffic: *mut u8,
    out_degraded: *mut u8,
    out_json_ptr: *mut u8,
    out_json_cap: usize,
    out_json_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let rep = rt.web.availability_report(role)?;
            write_out_scalar(out_http_status, rep.http_status)
                .map_err(|st| (st, "null out_http_status"))?;
            write_out_scalar(out_accepting_traffic, u8::from(rep.accepting_traffic))
                .map_err(|st| (st, "null out_accepting_traffic"))?;
            write_out_scalar(out_degraded, u8::from(rep.degraded))
                .map_err(|st| (st, "null out_degraded"))?;
            write_out_str(&rep.json, out_json_ptr, out_json_cap, out_json_len)
                .map_err(|st| (st, "availability JSON buffer underbudget"))
        })
    }
}

/// Capture a real OS process telemetry snapshot via `effect_server_web::diagnostics::snapshot_process`.
///
/// # Safety
/// `runtime` and `out_snapshot` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_diagnostics_snapshot(
    runtime: *mut MandrillRuntime,
    out_snapshot: *mut MandrillDiagnosticsSnapshot,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let snap = rt.web.diagnostics_snapshot()?;
            write_out_scalar(out_snapshot, snap).map_err(|st| (st, "null out_snapshot"))
        })
    }
}

/// Increment a labeled Prometheus `IntCounterVec` (or unlabeled `IntCounter` when `labels_len == 0`).
///
/// # Safety
/// `runtime`, UTF-8 slices, and `labels_ptr..labels_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_prometheus_inc_counter_labeled(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    help_ptr: *const u8,
    help_len: usize,
    labels_ptr: *const MandrillHeaderPair,
    labels_len: usize,
    delta: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid metric name"))?;
            let help = read_utf8(help_ptr, help_len).map_err(|st| (st, "invalid metric help"))?;
            let labels = read_pairs(labels_ptr, labels_len).map_err(|st| (st, "invalid labels"))?;
            rt.web
                .prometheus_inc_counter_labeled(name, help, &labels, delta)
        })
    }
}

/// Set a Prometheus `Gauge` or labeled `GaugeVec` value.
///
/// # Safety
/// `runtime`, UTF-8 slices, and `labels_ptr..labels_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_prometheus_set_gauge(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    help_ptr: *const u8,
    help_len: usize,
    labels_ptr: *const MandrillHeaderPair,
    labels_len: usize,
    value: f64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid metric name"))?;
            let help = read_utf8(help_ptr, help_len).map_err(|st| (st, "invalid metric help"))?;
            let labels = read_pairs(labels_ptr, labels_len).map_err(|st| (st, "invalid labels"))?;
            rt.web.prometheus_set_gauge(name, help, &labels, value)
        })
    }
}

/// Observe a sample on a Prometheus `Histogram` or labeled `HistogramVec`.
///
/// # Safety
/// `runtime`, UTF-8 slices, `labels_ptr..labels_len`, and `buckets_ptr..buckets_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_prometheus_observe_histogram(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    help_ptr: *const u8,
    help_len: usize,
    labels_ptr: *const MandrillHeaderPair,
    labels_len: usize,
    buckets_ptr: *const f64,
    buckets_len: usize,
    value: f64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid metric name"))?;
            let help = read_utf8(help_ptr, help_len).map_err(|st| (st, "invalid metric help"))?;
            let labels = read_pairs(labels_ptr, labels_len).map_err(|st| (st, "invalid labels"))?;
            let buckets =
                read_f64_slice(buckets_ptr, buckets_len).map_err(|st| (st, "invalid buckets"))?;
            rt.web
                .prometheus_observe_histogram(name, help, &labels, buckets, value)
        })
    }
}

/// Start an isolated loopback Prometheus exporter via `LoopbackExposure::new` + `with_prepared_prometheus_host`.
///
/// # Safety
/// `runtime`, `config` (including borrowed slices), and `out_bound_port` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_prometheus_start_loopback(
    runtime: *mut MandrillRuntime,
    config: *const MandrillPrometheusHostConfig,
    out_bound_port: *mut u16,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            if config.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillPrometheusHostConfig"));
            }
            let port = rt.web.prometheus_start_loopback(rt, &*config)?;
            write_out_scalar(out_bound_port, port).map_err(|st| (st, "null out_bound_port"))
        })
    }
}

/// Deterministically stop the isolated loopback Prometheus exporter host and release `REGION_WEB` handles.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_prometheus_stop_loopback(
    runtime: *mut MandrillRuntime,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            rt.web.prometheus_stop_loopback();
            Ok(())
        })
    }
}

// ===========================================================================
// Feature 3B: Full-Surface `crates/effect_server_web` C-ABI Parity (19 symbols)
// ===========================================================================

/// Initialize a scoped `LocalePreferences` worker backed strictly by `REGION_WEB`.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_preferences_init(
    runtime: *mut MandrillRuntime,
    buffered: u32,
    maximum_offers: u32,
    offer_deadline_ms: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            rt.web
                .i18n_preferences_init(rt, buffered, maximum_offers, offer_deadline_ms)
        })
    }
}

/// Submit an immutable `(user, locale)` update through `LocalePreferences::submit`.
///
/// # Safety
/// `runtime`, UTF-8 slices, and `out_accepted` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_preferences_submit(
    runtime: *mut MandrillRuntime,
    user_ptr: *const u8,
    user_len: usize,
    locale_ptr: *const u8,
    locale_len: usize,
    out_accepted: *mut u8,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let user = read_utf8(user_ptr, user_len).map_err(|st| (st, "invalid user"))?;
            let locale = read_utf8(locale_ptr, locale_len).map_err(|st| (st, "invalid locale"))?;
            let accepted = rt.web.i18n_preferences_submit(user, locale)?;
            write_out_scalar(out_accepted, u8::from(accepted))
                .map_err(|st| (st, "null out_accepted"))
        })
    }
}

/// Read protected `LocalePreferences::status()` (last persisted user/locale and failure flag).
///
/// # Safety
/// `runtime` and all output pointers/buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_preferences_status(
    runtime: *mut MandrillRuntime,
    out_has_persisted: *mut u8,
    out_has_failure: *mut u8,
    out_user_ptr: *mut u8,
    out_user_cap: usize,
    out_user_len: *mut usize,
    out_locale_ptr: *mut u8,
    out_locale_cap: usize,
    out_locale_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let status = rt.web.i18n_preferences_status()?;
            write_out_scalar(out_has_persisted, u8::from(status.has_persisted))
                .map_err(|st| (st, "null out_has_persisted"))?;
            write_out_scalar(out_has_failure, u8::from(status.has_failure))
                .map_err(|st| (st, "null out_has_failure"))?;
            write_two_out_bytes(
                &OutBuf {
                    src: status.user.as_bytes(),
                    ptr: out_user_ptr,
                    cap: out_user_cap,
                    len: out_user_len,
                },
                &OutBuf {
                    src: status.locale.as_bytes(),
                    ptr: out_locale_ptr,
                    cap: out_locale_cap,
                    len: out_locale_len,
                },
            )
            .map_err(|st| (st, "preferences status output buffer underbudget"))
        })
    }
}

/// Resolve effective UI and formatting cultures with precedence:
/// explicit override > persisted `LocalePreferences` > `Accept-Language` > default locale.
///
/// # Safety
/// `runtime`, UTF-8 slices, and output buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_resolve_cultures(
    runtime: *mut MandrillRuntime,
    user_ptr: *const u8,
    user_len: usize,
    accept_language_ptr: *const u8,
    accept_language_len: usize,
    explicit_ui_ptr: *const u8,
    explicit_ui_len: usize,
    explicit_fmt_ptr: *const u8,
    explicit_fmt_len: usize,
    out_ui_ptr: *mut u8,
    out_ui_cap: usize,
    out_ui_len: *mut usize,
    out_fmt_ptr: *mut u8,
    out_fmt_cap: usize,
    out_fmt_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let user = read_utf8(user_ptr, user_len).map_err(|st| (st, "invalid user"))?;
            let accept = read_utf8(accept_language_ptr, accept_language_len)
                .map_err(|st| (st, "invalid Accept-Language"))?;
            let explicit_ui = read_utf8(explicit_ui_ptr, explicit_ui_len)
                .map_err(|st| (st, "invalid explicit UI locale"))?;
            let explicit_fmt = read_utf8(explicit_fmt_ptr, explicit_fmt_len)
                .map_err(|st| (st, "invalid explicit formatting locale"))?;
            let (ui, fmt) = rt
                .web
                .i18n_resolve_cultures(user, accept, explicit_ui, explicit_fmt)?;
            write_two_out_bytes(
                &OutBuf {
                    src: ui.as_bytes(),
                    ptr: out_ui_ptr,
                    cap: out_ui_cap,
                    len: out_ui_len,
                },
                &OutBuf {
                    src: fmt.as_bytes(),
                    ptr: out_fmt_ptr,
                    cap: out_fmt_cap,
                    len: out_fmt_len,
                },
            )
            .map_err(|st| (st, "resolve_cultures output buffer underbudget"))
        })
    }
}

/// Initialize bounded `effect_server_web::admission::SessionAdmission` in `REGION_WEB`.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_session_admission_init(
    runtime: *mut MandrillRuntime,
    maximum: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            rt.web.session_admission_init(rt, maximum)
        })
    }
}

/// Acquire one scoped `SessionAdmission` permit, returning its handle ID.
///
/// # Safety
/// `runtime` and `out_session_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_session_acquire(
    runtime: *mut MandrillRuntime,
    out_session_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let sid = rt.web.session_acquire()?;
            write_out_scalar(out_session_id, sid).map_err(|st| (st, "null out_session_id"))
        })
    }
}

/// Release a previously acquired `SessionAdmission` permit handle deterministically.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_session_release(
    runtime: *mut MandrillRuntime,
    session_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            rt.web.session_release(session_id)
        })
    }
}

/// Read the active live session permit count from `SessionAdmission::active`.
///
/// # Safety
/// `runtime` and `out_active` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_session_active(
    runtime: *mut MandrillRuntime,
    out_active: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let active = rt.web.session_active()?;
            write_out_scalar(out_active, active).map_err(|st| (st, "null out_active"))
        })
    }
}

/// Close new session admission and drain active reservations via `SessionAdmission::shutdown`.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_session_admission_shutdown(
    runtime: *mut MandrillRuntime,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            rt.web.session_admission_shutdown()
        })
    }
}

/// Initialize a `REGION_WEB`-framed rate limiter for `effect_server_web::admission::enforce_rate`.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_rate_limit_init(
    runtime: *mut MandrillRuntime,
    capacity: u64,
    period_ms: u64,
    max_partitions: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            rt.web.rate_limit_init(rt, capacity, period_ms, max_partitions)
        })
    }
}

/// Evaluate `effect_server_web::admission::enforce_rate` for `(partition, cost, now_utc_ms)`.
///
/// # Safety
/// `runtime`, UTF-8 partition slice, and all output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_rate_limit_enforce(
    runtime: *mut MandrillRuntime,
    partition_ptr: *const u8,
    partition_len: usize,
    cost: u64,
    now_utc_ms: i64,
    out_allowed: *mut u8,
    out_decision_code: *mut u32,
    out_remaining: *mut u64,
    out_retry_after_ms: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let partition = read_utf8(partition_ptr, partition_len)
                .map_err(|st| (st, "invalid rate limit partition"))?;
            let dec = rt.web.rate_limit_enforce(partition, cost, now_utc_ms)?;
            write_out_scalar(out_allowed, u8::from(dec.allowed))
                .map_err(|st| (st, "null out_allowed"))?;
            write_out_scalar(out_decision_code, dec.decision_code)
                .map_err(|st| (st, "null out_decision_code"))?;
            write_out_scalar(out_remaining, dec.remaining)
                .map_err(|st| (st, "null out_remaining"))?;
            write_out_scalar(out_retry_after_ms, dec.retry_after_ms)
                .map_err(|st| (st, "null out_retry_after_ms"))
        })
    }
}

/// Assemble an inert `PreparedWeb` descriptor via `web!` and report compiler-derived hook frame demands.
///
/// # Safety
/// `runtime`, `listen_addr_ptr`, and all output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_application_describe(
    runtime: *mut MandrillRuntime,
    listen_addr_ptr: *const u8,
    listen_addr_len: usize,
    protocols: u32,
    out_startup_frames: *mut usize,
    out_per_request_frames: *mut usize,
    out_recipe_bytes: *mut usize,
    out_work_bytes: *mut usize,
    out_has_static_assets: *mut u8,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let listen = read_utf8(listen_addr_ptr, listen_addr_len)
                .map_err(|st| (st, "invalid listen_addr"))?;
            let summary = rt.web.application_describe(listen, protocols)?;
            write_out_scalar(out_startup_frames, summary.startup_recipe_frames)
                .map_err(|st| (st, "null out_startup_frames"))?;
            write_out_scalar(out_per_request_frames, summary.per_request_recipe_frames)
                .map_err(|st| (st, "null out_per_request_frames"))?;
            write_out_scalar(out_recipe_bytes, summary.recipe_frame_bytes)
                .map_err(|st| (st, "null out_recipe_bytes"))?;
            write_out_scalar(out_work_bytes, summary.work_frame_bytes)
                .map_err(|st| (st, "null out_work_bytes"))?;
            write_out_scalar(out_has_static_assets, u8::from(summary.has_static_assets))
                .map_err(|st| (st, "null out_has_static_assets"))
        })
    }
}

/// Configure `effect_server_web::observability::Observability` policy in `REGION_WEB`.
///
/// # Safety
/// `runtime` and `span_name_ptr..span_name_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_observability_configure(
    runtime: *mut MandrillRuntime,
    enabled: u8,
    span_name_ptr: *const u8,
    span_name_len: usize,
    max_concurrent_spans: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let span_name =
                read_utf8(span_name_ptr, span_name_len).map_err(|st| (st, "invalid span_name"))?;
            rt.web
                .observability_configure(rt, enabled != 0, span_name, max_concurrent_spans)
        })
    }
}

/// Inspect active `effect_server_web::observability::Observability` policy status.
///
/// # Safety
/// `runtime` and all output pointers/buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_observability_status(
    runtime: *mut MandrillRuntime,
    out_enabled: *mut u8,
    out_max_spans: *mut u32,
    out_span_name_ptr: *mut u8,
    out_span_name_cap: usize,
    out_span_name_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let (enabled, max_spans, span_name) = rt.web.observability_status();
            write_out_scalar(out_enabled, u8::from(enabled))
                .map_err(|st| (st, "null out_enabled"))?;
            write_out_scalar(out_max_spans, max_spans)
                .map_err(|st| (st, "null out_max_spans"))?;
            write_out_str(
                &span_name,
                out_span_name_ptr,
                out_span_name_cap,
                out_span_name_len,
            )
            .map_err(|st| (st, "observability span_name buffer underbudget"))
        })
    }
}

/// Configure `ProtectedDashboard` + `OperatorAccess` + `PreparedDashboardOutput` in `REGION_WEB`.
///
/// # Safety
/// `runtime` and all UTF-8 path/role slices must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_dashboard_configure(
    runtime: *mut MandrillRuntime,
    page_path_ptr: *const u8,
    page_path_len: usize,
    live_path_ptr: *const u8,
    live_path_len: usize,
    compat_path_ptr: *const u8,
    compat_path_len: usize,
    html_bytes: u64,
    sse_frame_bytes: u64,
    max_sessions: u32,
    required_role_ptr: *const u8,
    required_role_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let page_path =
                read_utf8(page_path_ptr, page_path_len).map_err(|st| (st, "invalid page_path"))?;
            let live_path =
                read_utf8(live_path_ptr, live_path_len).map_err(|st| (st, "invalid live_path"))?;
            let compat_path = read_utf8(compat_path_ptr, compat_path_len)
                .map_err(|st| (st, "invalid compat_path"))?;
            let required_role = read_utf8(required_role_ptr, required_role_len)
                .map_err(|st| (st, "invalid required_role"))?;
            rt.web.dashboard_configure(
                rt,
                &DashboardConfigInput {
                    page_path,
                    live_path,
                    compat_path,
                    html_bytes,
                    sse_frame_bytes,
                    max_sessions,
                    required_role,
                },
            )
        })
    }
}

/// Evaluate `OperatorAccess` role check and capture current `ProtectedDashboard` snapshot + `FRAGMENT_TARGET`.
///
/// # Safety
/// `runtime`, `role_ptr..role_len`, and all output pointers/buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_dashboard_check_access(
    runtime: *mut MandrillRuntime,
    role_ptr: *const u8,
    role_len: usize,
    out_allowed: *mut u8,
    out_fragment_target_ptr: *mut u8,
    out_fragment_target_cap: usize,
    out_fragment_target_len: *mut usize,
    out_snapshot: *mut MandrillDiagnosticsSnapshot,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let role = read_utf8(role_ptr, role_len).map_err(|st| (st, "invalid operator role"))?;
            let (allowed, target, snap) = rt.web.dashboard_check_access_and_snapshot(role)?;
            write_out_scalar(out_allowed, u8::from(allowed))
                .map_err(|st| (st, "null out_allowed"))?;
            write_out_scalar(out_snapshot, snap).map_err(|st| (st, "null out_snapshot"))?;
            write_out_str(
                &target,
                out_fragment_target_ptr,
                out_fragment_target_cap,
                out_fragment_target_len,
            )
            .map_err(|st| (st, "dashboard fragment_target buffer underbudget"))
        })
    }
}

/// Evaluate `effect_server_web::database::{readiness, readiness_prepared, sync_panel}` in `REGION_WEB`.
///
/// # Safety
/// `runtime` and all output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_database_status(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    prepared_readiness: u8,
    out_ready: *mut u8,
    out_sync_available: *mut u8,
    out_cdc_ops: *mut i64,
    out_main_wal_bytes: *mut u64,
    out_revert_wal_bytes: *mut u64,
    out_net_sent_bytes: *mut usize,
    out_net_recv_bytes: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let status = WebState::database_status(rt, pool_id, prepared_readiness != 0)?;
            write_out_scalar(out_ready, u8::from(status.ready))
                .map_err(|st| (st, "null out_ready"))?;
            write_out_scalar(out_sync_available, u8::from(status.sync_available))
                .map_err(|st| (st, "null out_sync_available"))?;
            write_out_scalar(out_cdc_ops, status.cdc_operations)
                .map_err(|st| (st, "null out_cdc_ops"))?;
            write_out_scalar(out_main_wal_bytes, status.main_wal_bytes)
                .map_err(|st| (st, "null out_main_wal_bytes"))?;
            write_out_scalar(out_revert_wal_bytes, status.revert_wal_bytes)
                .map_err(|st| (st, "null out_revert_wal_bytes"))?;
            write_out_scalar(out_net_sent_bytes, status.network_sent_bytes)
                .map_err(|st| (st, "null out_net_sent_bytes"))?;
            write_out_scalar(out_net_recv_bytes, status.network_received_bytes)
                .map_err(|st| (st, "null out_net_recv_bytes"))
        })
    }
}

/// Evaluate `effect_server_web::identity::{admitted_stage, verified_bearer, prepared_verified_bearer,
/// verified_cookie, prepared_verified_cookie}` in `REGION_WEB`.
///
/// # Safety
/// `runtime`, `header_value_ptr..header_value_len`, and `out_admitted` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_identity_stage_check(
    runtime: *mut MandrillRuntime,
    stage_kind: u32,
    max_concurrent: u32,
    header_bytes: usize,
    header_value_ptr: *const u8,
    header_value_len: usize,
    out_admitted: *mut u8,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let header_val = read_utf8(header_value_ptr, header_value_len)
                .map_err(|st| (st, "invalid identity stage header"))?;
            let admitted = WebState::identity_stage_check(
                rt,
                stage_kind,
                max_concurrent,
                header_bytes,
                header_val,
            )?;
            write_out_scalar(out_admitted, u8::from(admitted))
                .map_err(|st| (st, "null out_admitted"))
        })
    }
}

/// Render escaped HTML (`PreparedHtmlWriter::write_text` + optional trusted prefix/suffix)
/// strictly into a regional `Buffer<'static>` in `REGION_WEB`.
///
/// # Safety
/// `runtime`, UTF-8 input slices, and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_render_escaped_html(
    runtime: *mut MandrillRuntime,
    prefix_markup_ptr: *const u8,
    prefix_markup_len: usize,
    text_ptr: *const u8,
    text_len: usize,
    suffix_markup_ptr: *const u8,
    suffix_markup_len: usize,
    buffer_bytes: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Web, |rt| {
            let prefix = read_utf8(prefix_markup_ptr, prefix_markup_len)
                .map_err(|st| (st, "invalid prefix_markup"))?;
            let text = read_utf8(text_ptr, text_len).map_err(|st| (st, "invalid text"))?;
            let suffix = read_utf8(suffix_markup_ptr, suffix_markup_len)
                .map_err(|st| (st, "invalid suffix_markup"))?;
            let rendered =
                WebState::render_escaped_html(rt, prefix, text, suffix, buffer_bytes)?;
            write_out_str(&rendered, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "escaped HTML output buffer underbudget"))
        })
    }
}
