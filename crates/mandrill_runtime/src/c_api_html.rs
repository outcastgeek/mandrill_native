//! Thin C-ABI exports for `crates/effect_html` (`HtmlSink`, atomic checkpoint/rollback,
//! HTML5 DSD Suspense, HTTP-streamed Suspense, and Datastar v1 SSE) matching
//! `cl/mandrill_ffi/html.lisp` 1-for-1 (all 21 symbols).

use crate::abi::{MandrillRuntime, MandrillStatus, MandrillSubsystem};
use crate::ffi::{read_bytes, read_utf8, run_ffi_rt, write_out_bytes, write_out_scalar};
use crate::html::HtmlState;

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
    unsafe { run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| rt.html.sink_rollback(sink_id, cp)) }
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
            let (bytes, fits) = rt.html.sink_finish(sink_id, out_cap)?;
            let status = write_out_bytes(&bytes, out_ptr, out_cap, out_len);
            if !fits {
                return Err((MandrillStatus::MemoryUnderbudget, "HTML sink output underbudget"));
            }
            status.map_err(|st| (st, "HTML sink output write failed"))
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
    unsafe { run_ffi_rt(runtime, MandrillSubsystem::Html, |rt| rt.html.sink_release(sink_id)) }
}

/// Begin an out-of-order HTML5 Declarative Shadow DOM Suspense session.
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

/// Submit an asynchronous Suspense slot resolved via `PreparedTokioClock` and `EventRing`.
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
            rt.html
                .suspense_submit_slot(&crate::html::SuspenseSlotSubmit {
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
            let (bytes, fits) = rt.html.suspense_finish(rt, stream_id, out_cap)?;
            let status = write_out_bytes(&bytes, out_ptr, out_cap, out_len);
            if !fits {
                return Err((MandrillStatus::MemoryUnderbudget, "Suspense output underbudget"));
            }
            status.map_err(|st| (st, "Suspense output write failed"))
        })
    }
}

/// Begin an HTTP-streamed out-of-order HTML5 DSD Suspense response on `request_id`.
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

/// Abort an in-flight HTTP-streamed HTML5 DSD Suspense session (idempotent no-op if settled).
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
            let status = write_out_bytes(&frame, out_ptr, out_cap, out_len);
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
            let frame = HtmlState::datastar_patch_signals(rt, json)?;
            write_out_bytes(&frame, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "Datastar signals SSE output underbudget"))
        })
    }
}
