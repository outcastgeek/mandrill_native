//! Thin C-ABI exports for `crates/effect_server_web` (CSP, HSTS, CORS, `PinnedCatalog` i18n,
//! Vite manifests, RFC 9110 static files, and Prometheus exposition) matching
//! `cl/mandrill_ffi/web.lisp` 1-for-1 (all 24 symbols).

use crate::abi::{
    MandrillHeaderPair, MandrillRuntime, MandrillStatus, MandrillSubsystem,
    MandrillWebSecurityConfig,
};
use crate::ffi::{
    read_bytes, read_slice_utf8, read_utf8, run_ffi, run_ffi_rt, write_out_bytes,
    OutBuf, write_out_scalar, write_out_str, write_two_out_bytes,
};
use crate::http_helpers::{format_headers_text, pack_headers_binary};
use crate::web;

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
            rt.web.configure(&*config)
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
            let (nonce, hdr) = rt.web.generate_csp_header()?;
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
            rt.web.i18n_register(locale, key, msg)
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
            let gen_id = rt.web.i18n_publish();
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
            let (gen_id, count) = rt.web.i18n_load_dir(dir)?;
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
