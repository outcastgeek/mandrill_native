//! Thin C-ABI exports for `crates/effect_html`:
//! - All 21 existing HTML C-ABI exports (100% backwards-compatible with `cl/mandrill_ffi/html.lisp`)
//! - Phase R15 full `effect_html` surface: `HtmlRuntime` configure & stats, checked comment /
//!   raw-text / LD-JSON / `ShadowRootNode` / `LocalizedCatalog` / `UiSdkCspMeta` / safe-URL &
//!   `xlink:href` predicates, `ui_sdk` 34-component metadata, DSD Suspense V2 + HTTP Suspense V2
//!   (`Cache-Control: no-cache`, fault isolation vs fatal abort), `ProgressivePage` `stream_outlet()`,
//!   and Datastar v1 V2 (`patch_elements_v2`, `patch_signals_v2`, `remove_elements`).

use crate::abi::{MandrillHeaderPair, MandrillRuntime, MandrillStatus, MandrillSubsystem};
use crate::ffi::{
    BridgeResult, map_memory_status, read_bytes, read_slice_utf8, read_utf8, run_ffi, run_ffi_rt,
    write_out_bytes, write_out_scalar, write_out_str,
};
use crate::html::{
    BuilderScriptSrc, DatastarPatchV2Request, HtmlState, LocalizedSinkWrite, SuspenseSlotSubmit,
    SuspenseSlotSubmitV2, check_builder_caps, check_is_url_attr_name, check_safe_url_bytes,
    parse_slot_fault_kind, ui_sdk_component_name,
};
use crate::html_abi::{
    MANDRILL_HTML_UI_SDK_COMPONENT_COUNT, MandrillDatastarPatchOptions, MandrillHtmlRuntimeConfig,
    MandrillHtmlRuntimeStats, MandrillHtmlSuspenseConfig, MandrillHtmlSuspenseSlotV2,
};
use crate::runtime::MandrillRuntimeInner;
use effect::memory::FixedVector;

const LOCALIZED_INLINE_ARGS: usize = 16;

// ===========================================================================
// Regional `HtmlRuntime` Configuration & Live Stats (Phase R15)
// ===========================================================================

/// Configure and prepare a real `effect_html::runtime::HtmlRuntime` inside `REGION_HTML`.
///
/// # Safety
/// `runtime` and `config` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_runtime_configure(
    runtime: *mut MandrillRuntime,
    config: *const MandrillHtmlRuntimeConfig,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            if config.is_null() {
                return Err((MandrillStatus::InvalidArg, "null HtmlRuntimeConfig"));
            }
            let cfg = &*config;
            rt.html.runtime_configure(rt, cfg)
        })
    }
}

/// Snapshot live `HtmlRuntimeDemand`, chunk-pool, Suspense-lane, and active stream counters.
///
/// # Safety
/// `runtime` and `out_stats` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_runtime_stats(
    runtime: *mut MandrillRuntime,
    out_stats: *mut MandrillHtmlRuntimeStats,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            write_out_scalar(out_stats, rt.html.runtime_stats())
                .map_err(|st| (st, "null out_stats"))
        })
    }
}

// ===========================================================================
// Regional `HtmlSink` Core (Existing V1 Exports — 100% Backwards-Compatible)
// ===========================================================================

/// Create a regional `effect_html::HtmlSink` backed by `REGION_HTML`.
///
/// # Safety
/// `runtime` and `out_sink_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_create(
    runtime: *mut MandrillRuntime,
    max_bytes: usize,
    out_sink_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let id = rt.html.sink_create(rt, max_bytes)?;
            write_out_scalar(out_sink_id, id).map_err(|st| (st, "null out_sink_id"))
        })
    }
}

/// Open a validated HTML5 tag on `sink_id`.
///
/// # Safety
/// `runtime` and `tag_ptr..tag_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_open_tag(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    tag_ptr: *const u8,
    tag_len: usize,
    is_void: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let tag = read_utf8(tag_ptr, tag_len).map_err(|st| (st, "invalid tag"))?;
            rt.html.sink_open_tag(sink_id, tag, is_void)
        })
    }
}

/// Add an escaped HTML attribute to the currently open tag on `sink_id`.
///
/// # Safety
/// `runtime`, `name_ptr`, and `val_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_attr(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    name_ptr: *const u8,
    name_len: usize,
    val_ptr: *const u8,
    val_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid attr name"))?;
            let val = read_utf8(val_ptr, val_len).map_err(|st| (st, "invalid attr value"))?;
            rt.html.sink_attr(sink_id, name, val)
        })
    }
}

/// Add a boolean HTML5 attribute to the currently open tag on `sink_id`.
///
/// # Safety
/// `runtime` and `name_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_bool_attr(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    name_ptr: *const u8,
    name_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid bool attr"))?;
            rt.html.sink_bool_attr(sink_id, name)
        })
    }
}

/// Add a URL-sanitized attribute (`effect_html::security::is_safe_url`) to `sink_id`.
///
/// # Safety
/// `runtime`, `name_ptr`, and `url_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_url_attr(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    name_ptr: *const u8,
    name_len: usize,
    url_ptr: *const u8,
    url_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid url attr name"))?;
            let url = read_utf8(url_ptr, url_len).map_err(|st| (st, "invalid url value"))?;
            rt.html.sink_url_attr(sink_id, name, url)
        })
    }
}

/// Write HTML-escaped text into `sink_id` via `effect_html::sink::HtmlSink::write_escaped_text`.
///
/// # Safety
/// `runtime` and `text_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_text(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    text_ptr: *const u8,
    text_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let text = read_utf8(text_ptr, text_len).map_err(|st| (st, "invalid text"))?;
            rt.html.sink_text(sink_id, text)
        })
    }
}

/// Write explicitly attested `TrustedHtml` markup into `sink_id`.
///
/// # Safety
/// `runtime` and `markup_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_trusted(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    markup_ptr: *const u8,
    markup_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let markup = read_utf8(markup_ptr, markup_len).map_err(|st| (st, "invalid markup"))?;
            rt.html.sink_trusted(sink_id, markup)
        })
    }
}

/// Write `<script type="application/json">`-escaped JSON bytes into `sink_id`.
///
/// # Safety
/// `runtime` and `json_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_raw_script_json(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    json_ptr: *const u8,
    json_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let json = read_bytes(json_ptr, json_len).map_err(|st| (st, "invalid json bytes"))?;
            rt.html.sink_raw_script_json(sink_id, json)
        })
    }
}

/// Close a validated HTML5 tag on `sink_id`.
///
/// # Safety
/// `runtime` and `tag_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_close_tag(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    tag_ptr: *const u8,
    tag_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let tag = read_utf8(tag_ptr, tag_len).map_err(|st| (st, "invalid close tag"))?;
            rt.html.sink_close_tag(sink_id, tag)
        })
    }
}

/// Capture an atomic rollback checkpoint on `sink_id`.
///
/// # Safety
/// `runtime` and `out_cp` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_checkpoint(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    out_cp: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let cp = rt.html.sink_checkpoint(sink_id)?;
            write_out_scalar(out_cp, cp).map_err(|st| (st, "null out_cp"))
        })
    }
}

/// Roll `sink_id` back atomically to a previously captured checkpoint.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_rollback(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    cp: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            rt.html.sink_rollback(sink_id, cp)
        })
    }
}

/// Finalize `sink_id` into caller buffer (two-phase: retains sink on underbudget, consumes on fit).
///
/// # Safety
/// `runtime`, `out_ptr`, and `out_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_finish(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            rt.html.sink_finish_write(sink_id, out_cap, |bytes| {
                write_out_bytes(bytes, out_ptr, out_cap, out_len)
            })
        })
    }
}

/// Release an unused `HtmlSink` back to `REGION_HTML`.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_release(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            rt.html.sink_release(sink_id)
        })
    }
}

// ===========================================================================
// Checked Security, LD-JSON, ShadowRoot, LocalizedCatalog, & UI-SDK (Phase R15)
// ===========================================================================

/// Write a checked HTML5 comment (`<!-- ... -->`) into `sink_id`, rejecting breakout sequences.
///
/// # Safety
/// `runtime` and `body_ptr..body_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_write_comment(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    body_ptr: *const u8,
    body_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let body = read_utf8(body_ptr, body_len).map_err(|st| (st, "invalid comment body"))?;
            rt.html.sink_write_comment(sink_id, body)
        })
    }
}

/// Write checked raw-text body inside `tag` into `sink_id`, rejecting `</tag` breakout.
///
/// # Safety
/// `runtime`, `tag_ptr`, and `body_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_write_raw_text(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    tag_ptr: *const u8,
    tag_len: usize,
    body_ptr: *const u8,
    body_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let tag = read_utf8(tag_ptr, tag_len).map_err(|st| (st, "invalid raw-text tag"))?;
            let body = read_utf8(body_ptr, body_len).map_err(|st| (st, "invalid raw-text body"))?;
            rt.html.sink_write_raw_text(sink_id, tag, body)
        })
    }
}

/// Write a breakout-safe `<script type="application/ld+json">...</script>` block into `sink_id`.
///
/// # Safety
/// `runtime` and `json_ptr..json_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_write_ld_json(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    json_ptr: *const u8,
    json_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let json = read_bytes(json_ptr, json_len).map_err(|st| (st, "invalid LD-JSON bytes"))?;
            rt.html.sink_write_ld_json(sink_id, json)
        })
    }
}

/// Write a Declarative Shadow DOM `<template shadowrootmode="...">` into `sink_id` via `ShadowRootNode`.
///
/// # Safety
/// `runtime` and `config` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_write_shadow_root(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    config: *const MandrillHtmlSuspenseConfig,
    inner_sink_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            if config.is_null() {
                return Err((MandrillStatus::InvalidArg, "null shadow root config"));
            }
            rt.html.sink_write_shadow_root(sink_id, &*config, inner_sink_id)
        })
    }
}

/// Mark the single balanced `stream_outlet()` point on `sink_id` for `ProgressivePage` splitting.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_stream_outlet(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            rt.html.sink_stream_outlet(sink_id)
        })
    }
}

/// Read localized argument pairs into inline stack storage (`<= 16`) or a regional
/// `FixedVector` in `REGION_HTML` (zero global-heap `Vec`) and invoke `sink_write_localized`.
///
/// # Safety
/// When `args_len > 0`, `args_ptr` and all `MandrillHeaderPair` slices must be valid.
unsafe fn invoke_localized_sink_write(
    rt: &MandrillRuntimeInner,
    sink_id: u64,
    gen_id: u64,
    locale: &str,
    key: &str,
    args_ptr: *const MandrillHeaderPair,
    args_len: usize,
) -> BridgeResult<()> {
    if args_len == 0 {
        return rt.html.sink_write_localized(
            rt,
            &LocalizedSinkWrite {
                sink_id,
                gen_id,
                locale,
                key,
                args: &[],
            },
        );
    }
    if args_ptr.is_null() {
        return Err((MandrillStatus::InvalidArg, "null args_ptr with non-zero args_len"));
    }
    // SAFETY: `args_ptr` checked non-null and caller guarantees `args_len` readable pairs.
    let raw_pairs = unsafe { core::slice::from_raw_parts(args_ptr, args_len) };
    if args_len <= LOCALIZED_INLINE_ARGS {
        let mut stack_pairs = [("", ""); LOCALIZED_INLINE_ARGS];
        for (dst, pair) in stack_pairs.iter_mut().zip(raw_pairs.iter()) {
            // SAFETY: caller guarantees pair slice validity.
            let k = unsafe { read_slice_utf8(pair.name) }.map_err(|st| (st, "invalid arg name"))?;
            // SAFETY: caller guarantees pair slice validity.
            let v =
                unsafe { read_slice_utf8(pair.value) }.map_err(|st| (st, "invalid arg value"))?;
            *dst = (k, v);
        }
        let slice = stack_pairs.get(..args_len).unwrap_or(&[]);
        return rt.html.sink_write_localized(
            rt,
            &LocalizedSinkWrite {
                sink_id,
                gen_id,
                locale,
                key,
                args: slice,
            },
        );
    }
    let alloc = rt.html.clone_html_alloc()?;
    let mut reg_pairs = FixedVector::prepare(alloc, args_len)
        .map_err(|e| (map_memory_status(e), "REGION_HTML localized args vector refused"))?;
    for pair in raw_pairs {
        // SAFETY: caller guarantees pair slice validity.
        let k = unsafe { read_slice_utf8(pair.name) }.map_err(|st| (st, "invalid arg name"))?;
        // SAFETY: caller guarantees pair slice validity.
        let v = unsafe { read_slice_utf8(pair.value) }.map_err(|st| (st, "invalid arg value"))?;
        reg_pairs
            .push((k, v))
            .map_err(|_| (MandrillStatus::NoSlot, "REGION_HTML localized args vector full"))?;
    }
    rt.html.sink_write_localized(
        rt,
        &LocalizedSinkWrite {
            sink_id,
            gen_id,
            locale,
            key,
            args: reg_pairs.as_slice(),
        },
    )
}

/// Render a localized i18n message directly into `sink_id` via `effect_html::localize::LocalizedCatalog`.
///
/// # Safety
/// `runtime`, `locale_ptr`, `key_ptr`, and `args_ptr` (when `args_len > 0`) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_write_localized(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    gen_id: u64,
    locale_ptr: *const u8,
    locale_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    args_ptr: *const MandrillHeaderPair,
    args_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let locale = read_utf8(locale_ptr, locale_len).map_err(|st| (st, "invalid locale"))?;
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid i18n key"))?;
            invoke_localized_sink_write(rt, sink_id, gen_id, locale, key, args_ptr, args_len)
        })
    }
}

/// Render `effect_html::ui_sdk::UiSdkCspMeta` directly into `sink_id`.
///
/// # Safety
/// `runtime` and `nonce_ptr` (when `nonce_len > 0`) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_write_ui_sdk_csp_meta(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    nonce_ptr: *const u8,
    nonce_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let nonce = if nonce_len == 0 {
                None
            } else {
                Some(read_utf8(nonce_ptr, nonce_len).map_err(|st| (st, "invalid CSP nonce"))?)
            };
            rt.html.sink_write_ui_sdk_csp_meta(sink_id, nonce)
        })
    }
}

/// Check URL scheme safety directly via `effect_html::security::is_safe_url_bytes`.
///
/// # Safety
/// `url_ptr..url_len` (when `url_len > 0`) and `out_is_safe` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_check_safe_url(
    url_ptr: *const u8,
    url_len: usize,
    out_is_safe: *mut u32,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        let bytes = unsafe { read_bytes(url_ptr, url_len)? };
        let safe = check_safe_url_bytes(bytes);
        // SAFETY: null checked inside `write_out_scalar`.
        unsafe { write_out_scalar(out_is_safe, u32::from(safe)) }
    })
}

/// Check whether `name` is an HTML/SVG URL-bearing attribute (`href`, `src`, `action`,
/// `formaction`, `xlink:href`, `poster`, `cite`) via `effect_html::attrs::is_url_attr_name`.
///
/// # Safety
/// `name_ptr..name_len` and `out_is_url_attr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_is_url_attr(
    name_ptr: *const u8,
    name_len: usize,
    out_is_url_attr: *mut u32,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        let name = unsafe { read_utf8(name_ptr, name_len)? };
        let is_url = check_is_url_attr_name(name);
        // SAFETY: null checked inside `write_out_scalar`.
        unsafe { write_out_scalar(out_is_url_attr, u32::from(is_url)) }
    })
}

/// Return the exact count (`34`) of `@ui-sdk/web` components in `effect_html::ui_sdk`.
///
/// # Safety
/// `out_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_ui_sdk_component_count(out_count: *mut u32) -> i32 {
    run_ffi(|| {
        // SAFETY: null checked inside `write_out_scalar`.
        unsafe { write_out_scalar(out_count, MANDRILL_HTML_UI_SDK_COMPONENT_COUNT) }
    })
}

/// Return the canonical component name for `index` (`0..34`) in `effect_html::ui_sdk`.
///
/// # Safety
/// `out_ptr`, `out_cap`, and `out_len` must satisfy the two-phase output contract.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_ui_sdk_component_name(
    index: u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        let name = ui_sdk_component_name(index).ok_or(MandrillStatus::NotFound)?;
        // SAFETY: pointer validity guaranteed by caller.
        unsafe { write_out_str(name, out_ptr, out_cap, out_len) }
    })
}

// ===========================================================================
// Out-of-Order HTML5 DSD Suspense (V1 + V2) & HTTP-Streamed Suspense
// ===========================================================================

/// Begin an out-of-order HTML5 Declarative Shadow DOM Suspense session (V1, `ShadowRootMode::Open`).
///
/// # Safety
/// `runtime` and `out_stream_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_suspense_begin(
    runtime: *mut MandrillRuntime,
    boundary_count: u32,
    out_stream_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let id = rt.html.suspense_begin(boundary_count)?;
            write_out_scalar(out_stream_id, id).map_err(|st| (st, "null out_stream_id"))
        })
    }
}

/// Begin a configurable V2 HTML5 DSD Suspense session (`ShadowRootMode::{Open, Closed}`, shadow attrs, timeout).
///
/// # Safety
/// `runtime`, `config`, and `out_stream_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_suspense_begin_v2(
    runtime: *mut MandrillRuntime,
    config: *const MandrillHtmlSuspenseConfig,
    out_stream_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            if config.is_null() {
                return Err((MandrillStatus::InvalidArg, "null SuspenseConfig"));
            }
            let id = rt.html.suspense_begin_v2(&*config)?;
            write_out_scalar(out_stream_id, id).map_err(|st| (st, "null out_stream_id"))
        })
    }
}

/// Submit an asynchronous V1 Suspense slot resolved via `PreparedTokioClock` and `EventRing`.
///
/// # Safety
/// `runtime`, `slot_name_ptr`, and `body_text_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_suspense_submit_slot(
    runtime: *mut MandrillRuntime,
    stream_id: u64,
    op_id: u64,
    slot_index: u32,
    slot_name_ptr: *const u8,
    slot_name_len: usize,
    delay_ms: u64,
    body_text_ptr: *const u8,
    body_text_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let name = read_utf8(slot_name_ptr, slot_name_len)
                .map_err(|st| (st, "invalid slot_name"))?;
            let body = read_utf8(body_text_ptr, body_text_len)
                .map_err(|st| (st, "invalid slot body_text"))?;
            rt.html.suspense_submit_slot(&SuspenseSlotSubmit {
                stream_id,
                op_id,
                slot_index,
                slot_name: name,
                delay_ms,
                body_text: body,
            })
        })
    }
}

/// Submit a fault-isolated V2 Suspense slot supporting `ok`/`err`/`timeout` fallbacks and fatal abort.
///
/// # Safety
/// `runtime` and `slot` (including all `BorrowedSlice` fields) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_suspense_submit_slot_v2(
    runtime: *mut MandrillRuntime,
    stream_id: u64,
    op_id: u64,
    slot: *const MandrillHtmlSuspenseSlotV2,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            if slot.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillHtmlSuspenseSlotV2"));
            }
            let s = &*slot;
            let fault_kind = parse_slot_fault_kind(s.fault_kind)?;
            let slot_name =
                read_slice_utf8(s.slot_name).map_err(|st| (st, "invalid slot_name"))?;
            let ok_markup =
                read_slice_utf8(s.ok_markup).map_err(|st| (st, "invalid ok_markup"))?;
            let err_markup =
                read_slice_utf8(s.err_markup).map_err(|st| (st, "invalid err_markup"))?;
            let timeout_markup =
                read_slice_utf8(s.timeout_markup).map_err(|st| (st, "invalid timeout_markup"))?;
            rt.html.suspense_submit_slot_v2(&SuspenseSlotSubmitV2 {
                stream_id,
                op_id,
                slot_index: s.slot_index,
                fault_kind,
                delay_ms: s.delay_ms,
                timeout_ms: s.timeout_ms,
                slot_name,
                ok_markup,
                err_markup,
                timeout_markup,
            })
        })
    }
}

/// Abort an in-flight DSD Suspense session (idempotent no-op if already settled; 0 leaks).
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_suspense_abort(
    runtime: *mut MandrillRuntime,
    stream_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            rt.html.suspense_abort(stream_id);
            Ok(())
        })
    }
}

/// Render settled Suspense slots via `effect_html::html!` + `ShadowRootNode` (two-phase).
///
/// # Safety
/// `runtime`, `out_ptr`, and `out_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_suspense_finish(
    runtime: *mut MandrillRuntime,
    stream_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            rt.html
                .suspense_finish_write(rt, stream_id, out_cap, |bytes| {
                    write_out_bytes(bytes, out_ptr, out_cap, out_len)
                })
        })
    }
}

/// Begin an HTTP-streamed out-of-order HTML5 DSD Suspense response (`Cache-Control: no-cache`).
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_http_suspense_begin(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    prefix_sink_id: u64,
    suffix_sink_id: u64,
    boundary_count: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            rt.html.http_suspense_begin(
                rt,
                request_id,
                prefix_sink_id,
                suffix_sink_id,
                boundary_count,
            )
        })
    }
}

/// Begin a configurable V2 HTTP-streamed HTML5 DSD Suspense response (`Cache-Control: no-cache`,
/// pre-commit validation before HTTP 200).
///
/// # Safety
/// `runtime` and `config` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_http_suspense_begin_v2(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    prefix_sink_id: u64,
    suffix_sink_id: u64,
    boundary_count: u32,
    config: *const MandrillHtmlSuspenseConfig,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            if config.is_null() {
                return Err((MandrillStatus::InvalidArg, "null SuspenseConfig"));
            }
            rt.html.http_suspense_begin_v2(
                rt,
                request_id,
                prefix_sink_id,
                suffix_sink_id,
                boundary_count,
                &*config,
            )
        })
    }
}

/// Resolve one slot on an HTTP-streamed HTML5 DSD Suspense response.
///
/// # Safety
/// `runtime`, `slot_name_ptr`, and `out_finished` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_http_suspense_resolve_slot(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    slot_name_ptr: *const u8,
    slot_name_len: usize,
    chunk_sink_id: u64,
    out_finished: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let slot_name =
                read_utf8(slot_name_ptr, slot_name_len).map_err(|st| (st, "invalid slot_name"))?;
            let done =
                rt.html
                    .http_suspense_resolve_slot(rt, request_id, slot_name, chunk_sink_id)?;
            write_out_scalar(out_finished, u32::from(done))
                .map_err(|st| (st, "null out_finished"))
        })
    }
}

/// Resolve one slot on an HTTP-streamed DSD Suspense response with explicit `fault_kind`
/// (`Ok`/`ExpectedError`/`Timeout` fault-isolated; `Die`/`MemoryError`/`Interrupted` fatal abort).
///
/// # Safety
/// `runtime`, `slot_name_ptr`, and `out_finished` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_http_suspense_resolve_slot_v2(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    slot_name_ptr: *const u8,
    slot_name_len: usize,
    chunk_sink_id: u64,
    fault_kind: u32,
    out_finished: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let slot_name =
                read_utf8(slot_name_ptr, slot_name_len).map_err(|st| (st, "invalid slot_name"))?;
            let fault = parse_slot_fault_kind(fault_kind)?;
            let done = rt.html.http_suspense_resolve_slot_v2(
                rt,
                request_id,
                slot_name,
                chunk_sink_id,
                fault,
            )?;
            write_out_scalar(out_finished, u32::from(done))
                .map_err(|st| (st, "null out_finished"))
        })
    }
}

/// Abort an in-flight HTTP-streamed HTML5 DSD Suspense session (idempotent no-op if settled; 0 leaks).
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_http_suspense_abort(
    runtime: *mut MandrillRuntime,
    request_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            rt.html.http_suspense_abort(rt, request_id);
            Ok(())
        })
    }
}

// ===========================================================================
// Single-Tree `ProgressivePage` & `stream_outlet()` Streaming (Phase R15)
// ===========================================================================

/// Begin a single-tree progressive HTML stream split around one exact `stream_outlet()` marker.
///
/// Validates single-outlet balance and prefix/suffix budgets BEFORE committing HTTP 200.
///
/// # Safety
/// `runtime` and `out_stream_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_progressive_begin(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    shell_sink_id: u64,
    out_stream_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let id = rt.html.progressive_begin(rt, request_id, shell_sink_id)?;
            write_out_scalar(out_stream_id, id).map_err(|st| (st, "null out_stream_id"))
        })
    }
}

/// Emit one outlet chunk into an open progressive HTML stream (enforcing sticky `first_error`).
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_progressive_emit_outlet(
    runtime: *mut MandrillRuntime,
    stream_id: u64,
    chunk_sink_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            rt.html.progressive_emit_outlet(rt, stream_id, chunk_sink_id)
        })
    }
}

/// Flush the balanced closing suffix and finish an open progressive HTML stream.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_progressive_finish(
    runtime: *mut MandrillRuntime,
    stream_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            rt.html.progressive_finish(rt, stream_id)
        })
    }
}

/// Abort an open progressive HTML stream and release all regional buffer leases (0 leaks).
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_progressive_abort(
    runtime: *mut MandrillRuntime,
    stream_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            rt.html.progressive_abort(rt, stream_id);
            Ok(())
        })
    }
}

// ===========================================================================
// Datastar v1 SSE (`effect_html::datastar`) — V1 + V2 Full Surface
// ===========================================================================

/// Format a Datastar v1 `datastar-patch-elements` SSE frame via `effect_html::datastar` (two-phase).
///
/// # Safety
/// `runtime`, `selector_ptr`, and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_datastar_patch_elements(
    runtime: *mut MandrillRuntime,
    selector_ptr: *const u8,
    selector_len: usize,
    mode: u32,
    sink_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let selector =
                read_utf8(selector_ptr, selector_len).map_err(|st| (st, "invalid selector"))?;
            let (frame, fits) =
                rt.html
                    .datastar_patch_elements(rt, selector, mode, sink_id, out_cap)?;
            let status = write_out_bytes(frame.as_slice(), out_ptr, out_cap, out_len);
            if !fits {
                return Err((MandrillStatus::MemoryUnderbudget, "Datastar SSE output underbudget"));
            }
            status.map_err(|st| (st, "Datastar SSE output write failed"))
        })
    }
}

/// Format a configurable V2 Datastar v1 `datastar-patch-elements` SSE frame (`use_view_transition`,
/// `event_id`, `only_if_missing`, `if_missing_policy`) with two-phase sizing.
///
/// # Safety
/// `runtime`, `options` (including slices), and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_datastar_patch_elements_v2(
    runtime: *mut MandrillRuntime,
    options: *const MandrillDatastarPatchOptions,
    sink_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            if options.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillDatastarPatchOptions"));
            }
            let opts = &*options;
            let selector =
                read_slice_utf8(opts.selector).map_err(|st| (st, "invalid selector"))?;
            let event_id =
                read_slice_utf8(opts.event_id).map_err(|st| (st, "invalid event_id"))?;
            let if_missing_policy = read_slice_utf8(opts.if_missing_policy)
                .map_err(|st| (st, "invalid if_missing_policy"))?;
            let (frame, fits) = rt.html.datastar_patch_elements_v2(
                rt,
                &DatastarPatchV2Request {
                    sink_id,
                    mode_raw: opts.mode,
                    use_view_transition: opts.use_view_transition,
                    only_if_missing: opts.only_if_missing,
                    selector,
                    event_id,
                    if_missing_policy,
                    out_cap,
                },
            )?;
            let status = write_out_bytes(frame.as_slice(), out_ptr, out_cap, out_len);
            if !fits {
                return Err((MandrillStatus::MemoryUnderbudget, "Datastar SSE output underbudget"));
            }
            status.map_err(|st| (st, "Datastar SSE output write failed"))
        })
    }
}

/// Format a Datastar v1 `datastar-patch-signals` SSE frame via `effect_html::datastar`.
///
/// # Safety
/// `runtime`, `json_ptr`, and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_datastar_patch_signals(
    runtime: *mut MandrillRuntime,
    json_ptr: *const u8,
    json_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let json = read_bytes(json_ptr, json_len).map_err(|st| (st, "invalid signals JSON"))?;
            let frame = HtmlState::datastar_patch_signals_v2(rt, json, 0, "")?;
            write_out_bytes(frame.as_slice(), out_ptr, out_cap, out_len)
                .map_err(|st| (st, "Datastar signals SSE output underbudget"))
        })
    }
}

/// Format a configurable V2 Datastar v1 `datastar-patch-signals` SSE frame (`only_if_missing`, `event_id`).
///
/// # Safety
/// `runtime`, `json_ptr`, `event_id_ptr`, and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_datastar_patch_signals_v2(
    runtime: *mut MandrillRuntime,
    json_ptr: *const u8,
    json_len: usize,
    only_if_missing: u32,
    event_id_ptr: *const u8,
    event_id_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let json = read_bytes(json_ptr, json_len).map_err(|st| (st, "invalid signals JSON"))?;
            let event_id =
                read_utf8(event_id_ptr, event_id_len).map_err(|st| (st, "invalid event_id"))?;
            let frame = HtmlState::datastar_patch_signals_v2(rt, json, only_if_missing, event_id)?;
            write_out_bytes(frame.as_slice(), out_ptr, out_cap, out_len)
                .map_err(|st| (st, "Datastar signals SSE output underbudget"))
        })
    }
}

/// Format a Datastar v1 element-removal SSE frame (`mode remove` + `selector` + optional `event_id`).
///
/// # Safety
/// `runtime`, `selector_ptr`, `event_id_ptr`, and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_datastar_remove_elements(
    runtime: *mut MandrillRuntime,
    selector_ptr: *const u8,
    selector_len: usize,
    event_id_ptr: *const u8,
    event_id_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let selector =
                read_utf8(selector_ptr, selector_len).map_err(|st| (st, "invalid selector"))?;
            let event_id =
                read_utf8(event_id_ptr, event_id_len).map_err(|st| (st, "invalid event_id"))?;
            let frame = rt.html.datastar_remove_elements(rt, selector, event_id)?;
            write_out_bytes(frame.as_slice(), out_ptr, out_cap, out_len)
                .map_err(|st| (st, "Datastar remove SSE output underbudget"))
        })
    }
}

// ===========================================================================
// Capability-Typed `effect_html::builder::HtmlBuilder<CAPS>` Exports
// ===========================================================================

/// Verify `HtmlBuilder<CAPS>` capability subset / narrowing (`required_caps ⊆ caps`).
///
/// Rejects unknown capability bits outside `HTML_CAP_ALL` with `InvalidArg`.
///
/// # Safety
/// `out_allowed` must be valid and writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_builder_check_caps(
    caps: u32,
    required_caps: u32,
    out_allowed: *mut u32,
) -> i32 {
    run_ffi(|| {
        let allowed = check_builder_caps(caps, required_caps).map_err(|(st, _)| st)?;
        // SAFETY: null checked inside `write_out_scalar`.
        unsafe { write_out_scalar(out_allowed, u32::from(allowed)) }
    })
}

/// Write escaped inert text into `sink_id` via `effect_html::builder::inert_html()`.
///
/// # Safety
/// `runtime` and `text_ptr..text_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_builder_inert_text(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    text_ptr: *const u8,
    text_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let text = read_utf8(text_ptr, text_len).map_err(|st| (st, "invalid inert text"))?;
            rt.html.sink_builder_inert_text(sink_id, text)
        })
    }
}

/// Render `HtmlBuilder<HTML_CAP_NONCE>::csp_nonce_meta()` directly into `sink_id`.
///
/// # Safety
/// `runtime` and `nonce_ptr..nonce_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_builder_csp_nonce_meta(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    caps: u32,
    nonce_ptr: *const u8,
    nonce_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let nonce = read_utf8(nonce_ptr, nonce_len).map_err(|st| (st, "invalid nonce"))?;
            rt.html.sink_builder_csp_nonce_meta(sink_id, caps, nonce)
        })
    }
}

/// Render `HtmlBuilder<HTML_CAP_NONCE>::script_src()` directly into `sink_id`.
///
/// # Safety
/// `runtime`, `nonce_ptr`, and `src_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_builder_script_src(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    caps: u32,
    nonce_ptr: *const u8,
    nonce_len: usize,
    src_ptr: *const u8,
    src_len: usize,
    is_module: u32,
    defer: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let nonce = read_utf8(nonce_ptr, nonce_len).map_err(|st| (st, "invalid nonce"))?;
            let src = read_utf8(src_ptr, src_len).map_err(|st| (st, "invalid script src"))?;
            rt.html.sink_builder_script_src(&BuilderScriptSrc {
                sink_id,
                caps,
                nonce,
                src,
                is_module,
                defer,
            })
        })
    }
}

/// Render `HtmlBuilder<HTML_CAP_NONCE>::inline_script()` directly into `sink_id`.
///
/// # Safety
/// `runtime`, `nonce_ptr`, and `code_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_builder_inline_script(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    caps: u32,
    nonce_ptr: *const u8,
    nonce_len: usize,
    code_ptr: *const u8,
    code_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let nonce = read_utf8(nonce_ptr, nonce_len).map_err(|st| (st, "invalid nonce"))?;
            let code = read_utf8(code_ptr, code_len).map_err(|st| (st, "invalid script code"))?;
            rt.html.sink_builder_inline_script(sink_id, caps, nonce, code)
        })
    }
}

/// Render `HtmlBuilder<HTML_CAP_NONCE>::inline_style()` directly into `sink_id`.
///
/// # Safety
/// `runtime`, `nonce_ptr`, and `css_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_builder_inline_style(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    caps: u32,
    nonce_ptr: *const u8,
    nonce_len: usize,
    css_ptr: *const u8,
    css_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let nonce = read_utf8(nonce_ptr, nonce_len).map_err(|st| (st, "invalid nonce"))?;
            let css = read_utf8(css_ptr, css_len).map_err(|st| (st, "invalid style css"))?;
            rt.html.sink_builder_inline_style(sink_id, caps, nonce, css)
        })
    }
}

/// Render `HtmlBuilder<HTML_CAP_CSRF>::csrf_hidden_input()` directly into `sink_id`.
///
/// # Safety
/// `runtime`, `field_name_ptr`, and `token_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_builder_csrf_hidden_input(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    caps: u32,
    field_name_ptr: *const u8,
    field_name_len: usize,
    token_ptr: *const u8,
    token_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let field_name = read_utf8(field_name_ptr, field_name_len)
                .map_err(|st| (st, "invalid CSRF field_name"))?;
            let token =
                read_utf8(token_ptr, token_len).map_err(|st| (st, "invalid CSRF token"))?;
            rt.html
                .sink_builder_csrf_hidden_input(sink_id, caps, field_name, token)
        })
    }
}

/// Write escaped `HtmlBuilder<HTML_CAP_LOCALE>::locale()` directly into `sink_id`.
///
/// # Safety
/// `runtime` and `locale_ptr..locale_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_builder_write_locale(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    caps: u32,
    locale_ptr: *const u8,
    locale_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let locale = read_utf8(locale_ptr, locale_len).map_err(|st| (st, "invalid locale"))?;
            rt.html.sink_builder_write_locale(sink_id, caps, locale)
        })
    }
}

/// Emit `HtmlBuilder<HTML_CAP_DATASTAR>::datastar_on(event, expr)` onto the open tag of `sink_id`.
///
/// # Safety
/// `runtime`, `event_ptr`, and `expr_ptr` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_builder_datastar_on(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    caps: u32,
    event_ptr: *const u8,
    event_len: usize,
    expr_ptr: *const u8,
    expr_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let event =
                read_utf8(event_ptr, event_len).map_err(|st| (st, "invalid Datastar event"))?;
            let expr = read_utf8(expr_ptr, expr_len).map_err(|st| (st, "invalid Datastar expr"))?;
            rt.html.sink_builder_datastar_on(sink_id, caps, event, expr)
        })
    }
}

/// Emit `HtmlBuilder<HTML_CAP_DATASTAR>::datastar_bind(signal)` onto the open tag of `sink_id`.
///
/// # Safety
/// `runtime` and `signal_ptr..signal_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_builder_datastar_bind(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    caps: u32,
    signal_ptr: *const u8,
    signal_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let signal =
                read_utf8(signal_ptr, signal_len).map_err(|st| (st, "invalid Datastar signal"))?;
            rt.html.sink_builder_datastar_bind(sink_id, caps, signal)
        })
    }
}

/// Emit `HtmlBuilder<HTML_CAP_DATASTAR>::datastar_signals(json)` onto the open tag of `sink_id`.
///
/// # Safety
/// `runtime` and `json_ptr..json_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_builder_datastar_signals(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    caps: u32,
    json_ptr: *const u8,
    json_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| {
            let json =
                read_utf8(json_ptr, json_len).map_err(|st| (st, "invalid Datastar signals json"))?;
            rt.html.sink_builder_datastar_signals(sink_id, caps, json)
        })
    }
}
