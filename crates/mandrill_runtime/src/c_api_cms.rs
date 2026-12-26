//! Thin C-ABI exports for `crates/effect_cms` matching `cl/mandrill_ffi/cms.lisp`
//! 1-for-1 (all 56 legacy symbols + 16 Phase R15 full-platform symbols = 72 total).

use crate::abi::{
    MandrillCmsCapabilityKind, MandrillCmsFormFieldSpec, MandrillCmsResourceSpec,
    MandrillHeaderPair, MandrillRuntime, MandrillStatus, MandrillSubsystem,
};
use crate::cms::{access_routing, domain, media_authoring, platform, render, workflows};
use crate::cms_abi::{
    MandrillCmsAccessCheckRequest, MandrillCmsAccessDecision, MandrillCmsDashboardFilterRequest,
    MandrillCmsMediaPickerQuery, MandrillCmsMediaUploadSpec, MandrillCmsMemoryStats,
    MandrillCmsPlatformConfig, MandrillCmsRouteResolveRequest,
};
use crate::ffi::{
    OutBuf, read_bytes, read_utf8, run_ffi_rt, write_out_scalar, write_out_str, write_two_out_bytes,
};

unsafe fn read_pairs(
    ptr: *const MandrillHeaderPair,
    len: usize,
) -> Result<Vec<(String, String)>, (MandrillStatus, &'static str)> {
    if len == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err((MandrillStatus::InvalidArg, "null header pair array"));
    }
    // SAFETY: caller guarantees `ptr..len` is valid.
    let slice = unsafe { core::slice::from_raw_parts(ptr, len) };
    let mut out = Vec::with_capacity(len);
    for p in slice {
        // SAFETY: caller guarantees valid slices in each pair.
        let k = unsafe { read_utf8(p.name.data, p.name.length) }
            .map_err(|st| (st, "invalid pair key"))?;
        // SAFETY: caller guarantees valid slices in each pair.
        let v = unsafe { read_utf8(p.value.data, p.value.length) }
            .map_err(|st| (st, "invalid pair value"))?;
        out.push((k.to_owned(), v.to_owned()));
    }
    Ok(out)
}

/// Register a CMS resource spec.
///
/// # Safety
/// `runtime` and `spec` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_register_resource(
    runtime: *mut MandrillRuntime,
    spec: *const MandrillCmsResourceSpec,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            if spec.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillCmsResourceSpec"));
            }
            rt.cms.register_resource(&*spec)
        })
    }
}

/// Register ordered per-field form widget specs for a CMS resource.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_set_resource_form_schema(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    fields_ptr: *const MandrillCmsFormFieldSpec,
    fields_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let slice = if fields_len == 0 {
                &[]
            } else if fields_ptr.is_null() {
                return Err((MandrillStatus::InvalidArg, "null fields array"));
            } else {
                core::slice::from_raw_parts(fields_ptr, fields_len)
            };
            rt.cms.set_resource_form_schema(kind, slice)
        })
    }
}

/// Bind a rendered `HtmlSink` as a custom `:typed-value` field editor.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_set_field_typed_editor(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    field_key_ptr: *const u8,
    field_key_len: usize,
    sink_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let fk =
                read_utf8(field_key_ptr, field_key_len).map_err(|st| (st, "invalid field_key"))?;
            rt.cms.set_field_typed_editor(kind, fk, sink_id)
        })
    }
}

/// Configure full `contentmgmt2` model/relation metadata for a registered CMS resource.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_configure_resource_model(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    model_ptr: *const u8,
    model_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let model = read_utf8(model_ptr, model_len).map_err(|st| (st, "invalid model JSON"))?;
            rt.cms.configure_resource_model(kind, model)
        })
    }
}

/// Register caller-supplied locale translation pairs for CMS rendering.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_set_translations(
    runtime: *mut MandrillRuntime,
    locale_ptr: *const u8,
    locale_len: usize,
    entries_ptr: *const MandrillHeaderPair,
    entries_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let locale = read_utf8(locale_ptr, locale_len).map_err(|st| (st, "invalid locale"))?;
            let pairs = read_pairs(entries_ptr, entries_len)?;
            rt.cms.set_translations(locale, &pairs)
        })
    }
}

/// List all synced RBAC permissions (`<prefix>:{view,create,edit,delete}`) joined by `\n`.
///
/// # Safety
/// `runtime` and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_list_synced_permissions(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let perms = rt.cms.list_synced_permissions();
            write_out_str(&perms, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "synced permissions output underbudget"))
        })
    }
}

/// Install a Tier-2 `SharedHtml` page override from a regional `HtmlSink`.
///
/// # Safety
/// `runtime` and `kind_ptr..kind_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_set_page_override(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    page_kind: u32,
    sink_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            rt.cms.set_page_override(kind, page_kind, sink_id)
        })
    }
}

/// Clear a previously registered Tier-2 page override.
///
/// # Safety
/// `runtime` and `kind_ptr..kind_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_clear_page_override(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    page_kind: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            rt.cms.clear_page_override(kind, page_kind)
        })
    }
}

/// Configure or clear the outer HTML5 document wrapper for CMS pages.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_set_document_layout(
    runtime: *mut MandrillRuntime,
    lang_ptr: *const u8,
    lang_len: usize,
    site_name_ptr: *const u8,
    site_name_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let lang = read_utf8(lang_ptr, lang_len).map_err(|st| (st, "invalid lang"))?;
            let site =
                read_utf8(site_name_ptr, site_name_len).map_err(|st| (st, "invalid site_name"))?;
            rt.cms.set_document_layout(lang, site)
        })
    }
}

/// Render a canonical CMS page (or active Tier-2 override).
///
/// # Safety
/// All pointers and lengths must be valid.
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
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let title = read_utf8(title_ptr, title_len).map_err(|st| (st, "invalid title"))?;
            let csrf = read_utf8(csrf_ptr, csrf_len).map_err(|st| (st, "invalid csrf"))?;
            let html = render::render_canonical_page(&rt.cms, kind, page_kind, title, csrf)?;
            write_out_str(&html, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "canonical page output underbudget"))
        })
    }
}

/// Render a populated list page from JSON data.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_render_list_page_with_data(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let payload = read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid JSON"))?;
            let html = render::render_list_page_with_data(&rt.cms, kind, payload)?;
            write_out_str(&html, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "list page output underbudget"))
        })
    }
}

/// Render a populated detail page from JSON data.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_render_detail_page_with_data(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let payload = read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid JSON"))?;
            let html = render::render_detail_page_with_data(&rt.cms, kind, payload)?;
            write_out_str(&html, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "detail page output underbudget"))
        })
    }
}

/// Render a populated form page from JSON state.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_render_form_page_with_state(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let payload = read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid JSON"))?;
            let html = render::render_form_page_with_state(&rt.cms, kind, payload)?;
            write_out_str(&html, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "form page output underbudget"))
        })
    }
}

/// Render a populated dashboard page from JSON data.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_render_dashboard_page_with_data(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let payload = read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid JSON"))?;
            let html = render::render_dashboard_page_with_data(&rt.cms, kind, payload)?;
            write_out_str(&html, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "dashboard page output underbudget"))
        })
    }
}

/// Render a Datastar v1 SSE live search/pagination patch.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_render_search_sse(
    runtime: *mut MandrillRuntime,
    selector_ptr: *const u8,
    selector_len: usize,
    fragment_ptr: *const u8,
    fragment_len: usize,
    signal_ptr: *const u8,
    signal_len: usize,
    next_url_ptr: *const u8,
    next_url_len: usize,
    replace_mode: u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let selector =
                read_utf8(selector_ptr, selector_len).map_err(|st| (st, "invalid selector"))?;
            let fragment =
                read_utf8(fragment_ptr, fragment_len).map_err(|st| (st, "invalid fragment"))?;
            let signal = read_utf8(signal_ptr, signal_len).map_err(|st| (st, "invalid signal"))?;
            let next_url =
                read_utf8(next_url_ptr, next_url_len).map_err(|st| (st, "invalid next_url"))?;
            let sse = render::render_search_sse(
                rt,
                selector,
                fragment,
                signal,
                next_url,
                replace_mode != 0,
            )?;
            write_out_str(&sse, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "search SSE output underbudget"))
        })
    }
}

/// Request a CMS list page asynchronously via reverse `QueryList` capability call.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_request_list_page(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    kind_ptr: *const u8,
    kind_len: usize,
    locale_ptr: *const u8,
    locale_len: usize,
    base_path_ptr: *const u8,
    base_path_len: usize,
    csrf_ptr: *const u8,
    csrf_len: usize,
    manage_view: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let locale = read_utf8(locale_ptr, locale_len).map_err(|st| (st, "invalid locale"))?;
            let base =
                read_utf8(base_path_ptr, base_path_len).map_err(|st| (st, "invalid base_path"))?;
            let csrf = read_utf8(csrf_ptr, csrf_len).map_err(|st| (st, "invalid csrf"))?;
            rt.cms
                .request_list_page(op_id, kind, locale, base, csrf, manage_view != 0)
        })
    }
}

/// Request a CMS detail page asynchronously via reverse `QueryDetail` capability call.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_request_detail_page(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    kind_ptr: *const u8,
    kind_len: usize,
    record_id_ptr: *const u8,
    record_id_len: usize,
    locale_ptr: *const u8,
    locale_len: usize,
    base_path_ptr: *const u8,
    base_path_len: usize,
    csrf_ptr: *const u8,
    csrf_len: usize,
    manage_view: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let rid =
                read_utf8(record_id_ptr, record_id_len).map_err(|st| (st, "invalid record_id"))?;
            let locale = read_utf8(locale_ptr, locale_len).map_err(|st| (st, "invalid locale"))?;
            let base =
                read_utf8(base_path_ptr, base_path_len).map_err(|st| (st, "invalid base_path"))?;
            let csrf = read_utf8(csrf_ptr, csrf_len).map_err(|st| (st, "invalid csrf"))?;
            rt.cms
                .request_detail_page(&crate::cms::DetailPageRequest {
                    op_id,
                    kind,
                    record_id: rid,
                    locale,
                    base_path: base,
                    csrf_token: csrf,
                    manage_view: manage_view != 0,
                })
        })
    }
}

/// Dispatch an async reverse `ExecuteCommand` capability call.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_request_execute_command(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    kind_ptr: *const u8,
    kind_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let payload =
                read_bytes(payload_ptr, payload_len).map_err(|st| (st, "invalid payload"))?;
            rt.cms.request_passthrough_capability(
                op_id,
                MandrillCmsCapabilityKind::ExecuteCommand,
                kind,
                payload,
            )
        })
    }
}

/// Dispatch an async reverse `MediaStore` capability call.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_request_media_resolve(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    kind_ptr: *const u8,
    kind_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let payload =
                read_bytes(payload_ptr, payload_len).map_err(|st| (st, "invalid payload"))?;
            rt.cms.request_passthrough_capability(
                op_id,
                MandrillCmsCapabilityKind::MediaStore,
                kind,
                payload,
            )
        })
    }
}

/// Complete a pending reverse `CmsCapabilityCall` with status and settled bytes.
///
/// # Safety
/// `runtime` and `payload_ptr..payload_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_complete_capability_call(
    runtime: *mut MandrillRuntime,
    call_id: u64,
    status: i32,
    payload_ptr: *const u8,
    payload_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let payload =
                read_bytes(payload_ptr, payload_len).map_err(|st| (st, "invalid payload"))?;
            rt.cms.complete_capability_call(call_id, status, payload)
        })
    }
}

/// Inspect a pending reverse `CmsCapabilityCall` `(call_kind, resource_kind, payload)`.
///
/// # Safety
/// All pointers and capacities must be valid.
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
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let (ck, kind, payload) = rt.cms.pending_capability_details(call_id)?;
            if !out_call_kind.is_null() {
                write_out_scalar(out_call_kind, ck)
                    .map_err(|st| (st, "out_call_kind write failed"))?;
            }
            write_two_out_bytes(
                &OutBuf {
                    src: kind.as_bytes(),
                    ptr: out_kind_ptr,
                    cap: out_kind_cap,
                    len: out_kind_len,
                },
                &OutBuf {
                    src: &payload,
                    ptr: out_payload_ptr,
                    cap: out_payload_cap,
                    len: out_payload_len,
                },
            )
            .map_err(|st| (st, "capability details output underbudget"))
        })
    }
}

// ---------------------------------------------------------------------------
// Content, Shortcodes, Attachments, Media, Localization, Authoring
// ---------------------------------------------------------------------------

/// Sanitize HTML via `effect_cms::content::sanitize_html`.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_sanitize_html(
    runtime: *mut MandrillRuntime,
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let raw = read_utf8(raw_ptr, raw_len).map_err(|st| (st, "invalid HTML"))?;
            let clean = domain::cms_sanitize_html(&rt.cms, raw)?;
            write_out_str(&clean, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "sanitize_html output underbudget"))
        })
    }
}

/// Compute content storage columns JSON for format (`markdown`/`org`/`edn`).
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_storage_columns_for_format(
    runtime: *mut MandrillRuntime,
    fmt_ptr: *const u8,
    fmt_len: usize,
    body_ptr: *const u8,
    body_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let fmt = read_utf8(fmt_ptr, fmt_len).map_err(|st| (st, "invalid format"))?;
            let body = read_utf8(body_ptr, body_len).map_err(|st| (st, "invalid body"))?;
            let json = domain::cms_storage_columns_for_format(&rt.cms, fmt, body)?;
            write_out_str(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "storage_columns output underbudget"))
        })
    }
}

/// Reconstruct `{format, source}` JSON from stored markdown and org columns.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_source_from_stored_fields(
    runtime: *mut MandrillRuntime,
    md_ptr: *const u8,
    md_len: usize,
    org_ptr: *const u8,
    org_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let md = read_utf8(md_ptr, md_len).map_err(|st| (st, "invalid markdown"))?;
            let org = read_utf8(org_ptr, org_len).map_err(|st| (st, "invalid org"))?;
            let json = domain::cms_source_from_stored_fields(&rt.cms, md, org)?;
            write_out_str(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "source_from_stored output underbudget"))
        })
    }
}

/// Expand shortcodes (`callout`, `cta`, `link`) via `effect_cms::content`.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_render_shortcodes(
    runtime: *mut MandrillRuntime,
    text_ptr: *const u8,
    text_len: usize,
    targets_ptr: *const u8,
    targets_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let text = read_utf8(text_ptr, text_len).map_err(|st| (st, "invalid text"))?;
            let targets =
                read_utf8(targets_ptr, targets_len).map_err(|st| (st, "invalid targets"))?;
            let out = media_authoring::cms_render_shortcodes_compat(rt, text, targets)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "render_shortcodes output underbudget"))
        })
    }
}

/// Resolve a content asset URL against `base_url`.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_resolve_asset_url(
    runtime: *mut MandrillRuntime,
    base_ptr: *const u8,
    base_len: usize,
    path_ptr: *const u8,
    path_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let base = read_utf8(base_ptr, base_len).map_err(|st| (st, "invalid base"))?;
            let path = read_utf8(path_ptr, path_len).map_err(|st| (st, "invalid path"))?;
            let out = domain::cms_resolve_asset_url(&rt.cms, base, path)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "resolve_asset_url output underbudget"))
        })
    }
}

/// Slugify `title` enforcing `max_chars`.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_slugify(
    runtime: *mut MandrillRuntime,
    title_ptr: *const u8,
    title_len: usize,
    max_chars: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let title = read_utf8(title_ptr, title_len).map_err(|st| (st, "invalid title"))?;
            let out = domain::cms_slugify(&rt.cms, title, max_chars)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "slugify output underbudget"))
        })
    }
}

/// Run attachment algebra (`dedupe`/`attach`/`promote`/`remove`).
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_normalize_attachments(
    runtime: *mut MandrillRuntime,
    inputs_ptr: *const u8,
    inputs_len: usize,
    action_ptr: *const u8,
    action_len: usize,
    asset_id_ptr: *const u8,
    asset_id_len: usize,
    role_ptr: *const u8,
    role_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let inputs = read_utf8(inputs_ptr, inputs_len).map_err(|st| (st, "invalid inputs"))?;
            let action = read_utf8(action_ptr, action_len).map_err(|st| (st, "invalid action"))?;
            let aid =
                read_utf8(asset_id_ptr, asset_id_len).map_err(|st| (st, "invalid asset_id"))?;
            let role = read_utf8(role_ptr, role_len).map_err(|st| (st, "invalid role"))?;
            let out = domain::cms_normalize_attachments(&rt.cms, inputs, action, aid, role)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "normalize_attachments output underbudget"))
        })
    }
}

/// Build canonical `[[media ...]]` shortcode.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_media_shortcode(
    runtime: *mut MandrillRuntime,
    asset_id_ptr: *const u8,
    asset_id_len: usize,
    role_ptr: *const u8,
    role_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let aid =
                read_utf8(asset_id_ptr, asset_id_len).map_err(|st| (st, "invalid asset_id"))?;
            let role = read_utf8(role_ptr, role_len).map_err(|st| (st, "invalid role"))?;
            let out = domain::cms_build_media_shortcode(&rt.cms, aid, role)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "media_shortcode output underbudget"))
        })
    }
}

/// Derive stored `ContentMediaItem[]` and primary `ContentVideo` JSON from attachments.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_content_media_from_attachments(
    runtime: *mut MandrillRuntime,
    att_ptr: *const u8,
    att_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let att = read_utf8(att_ptr, att_len).map_err(|st| (st, "invalid attachments"))?;
            let out = domain::cms_content_media_from_attachments(&rt.cms, att)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "content_media output underbudget"))
        })
    }
}

/// Collect localized text or content drafts from form values JSON.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_collect_localized_drafts(
    runtime: *mut MandrillRuntime,
    form_ptr: *const u8,
    form_len: usize,
    locales_ptr: *const u8,
    locales_len: usize,
    prefix_ptr: *const u8,
    prefix_len: usize,
    is_content: u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let form = read_utf8(form_ptr, form_len).map_err(|st| (st, "invalid form"))?;
            let locs = read_utf8(locales_ptr, locales_len).map_err(|st| (st, "invalid locales"))?;
            let pref = read_utf8(prefix_ptr, prefix_len).map_err(|st| (st, "invalid prefix"))?;
            let out =
                domain::cms_collect_localized_drafts(&rt.cms, form, locs, pref, is_content != 0)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "collect_localized_drafts output underbudget"))
        })
    }
}

/// Serialize localized text drafts into canonical description JSON.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_serialize_localized_descriptions(
    runtime: *mut MandrillRuntime,
    drafts_ptr: *const u8,
    drafts_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let drafts = read_utf8(drafts_ptr, drafts_len).map_err(|st| (st, "invalid drafts"))?;
            let out = domain::cms_serialize_localized_descriptions(&rt.cms, drafts)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "serialize_localized_descriptions output underbudget"))
        })
    }
}

/// Parse stored description JSON into ordered localized drafts.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_parse_localized_descriptions(
    runtime: *mut MandrillRuntime,
    locales_ptr: *const u8,
    locales_len: usize,
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let locs = read_utf8(locales_ptr, locales_len).map_err(|st| (st, "invalid locales"))?;
            let raw = read_utf8(raw_ptr, raw_len).map_err(|st| (st, "invalid raw JSON"))?;
            let out = domain::cms_parse_localized_descriptions(&rt.cms, locs, raw)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "parse_localized_descriptions output underbudget"))
        })
    }
}

/// Parse provider-returned authoring translation JSON (fence stripping & escape repair).
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_parse_authoring_fields_json(
    runtime: *mut MandrillRuntime,
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let raw = read_utf8(raw_ptr, raw_len).map_err(|st| (st, "invalid raw"))?;
            let out = domain::cms_parse_authoring_fields_json(&rt.cms, raw)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "parse_authoring_fields output underbudget"))
        })
    }
}

/// Build Datastar v1 SSE authoring translation patch.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_build_authoring_sse_patch(
    runtime: *mut MandrillRuntime,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let payload =
                read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid payload"))?;
            let out = domain::cms_build_authoring_sse_patch(rt, payload)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "authoring_sse_patch output underbudget"))
        })
    }
}

// ---------------------------------------------------------------------------
// Queries, Filters, Relations, Validation & Actions
// ---------------------------------------------------------------------------

/// Tokenize a search query into a JSON string array.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_tokenize_search(
    runtime: *mut MandrillRuntime,
    query_ptr: *const u8,
    query_len: usize,
    max_tokens: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let query = read_utf8(query_ptr, query_len).map_err(|st| (st, "invalid query"))?;
            let out = domain::cms_tokenize_search(&rt.cms, query, max_tokens)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "tokenize_search output underbudget"))
        })
    }
}

/// Compute a toggled filter URL (`single` or `multi_all`).
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_filter_toggle_url(
    runtime: *mut MandrillRuntime,
    url_ptr: *const u8,
    url_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    param_ptr: *const u8,
    param_len: usize,
    mode_ptr: *const u8,
    mode_len: usize,
    val_ptr: *const u8,
    val_len: usize,
    reset_page: u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let url = read_utf8(url_ptr, url_len).map_err(|st| (st, "invalid url"))?;
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid key"))?;
            let param = read_utf8(param_ptr, param_len).map_err(|st| (st, "invalid param"))?;
            let mode = read_utf8(mode_ptr, mode_len).map_err(|st| (st, "invalid mode"))?;
            let val = read_utf8(val_ptr, val_len).map_err(|st| (st, "invalid value"))?;
            let out = domain::cms_filter_toggle_url(
                &rt.cms,
                &domain::FilterToggleArgs {
                    current_url: url,
                    filter_key: key,
                    filter_param: param,
                    filter_mode: mode,
                    value: val,
                    reset_page: reset_page != 0,
                },
            )?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "filter_toggle_url output underbudget"))
        })
    }
}

/// Parse a relation selection token against a registered resource relation.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_parse_relation_selection(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    rel_ptr: *const u8,
    rel_len: usize,
    token_ptr: *const u8,
    token_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let rel = read_utf8(rel_ptr, rel_len).map_err(|st| (st, "invalid relation"))?;
            let tok = read_utf8(token_ptr, token_len).map_err(|st| (st, "invalid token"))?;
            let out = domain::cms_parse_relation_selection(&rt.cms, kind, rel, tok)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "parse_relation_selection output underbudget"))
        })
    }
}

/// Validate submitted relation rows against a registered resource relation.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_validate_relation_rows(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    rel_ptr: *const u8,
    rel_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let rel = read_utf8(rel_ptr, rel_len).map_err(|st| (st, "invalid relation"))?;
            let payload =
                read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid payload"))?;
            let out = workflows::cms_validate_relations_v2(rt, kind, rel, payload)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "validate_relation_rows output underbudget"))
        })
    }
}

/// Validate a JSON payload against a built-in `effect_cms::validation` contract selector.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_validate_builtin_contract(
    runtime: *mut MandrillRuntime,
    selector_ptr: *const u8,
    selector_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let sel =
                read_utf8(selector_ptr, selector_len).map_err(|st| (st, "invalid selector"))?;
            let payload =
                read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid payload"))?;
            let out = domain::cms_validate_builtin_contract(&rt.cms, sel, payload)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "validate_builtin_contract output underbudget"))
        })
    }
}

/// Resolve mode-filtered form submit actions (including `translate` when localized).
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_resolve_actions(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    mode_ptr: *const u8,
    mode_len: usize,
    locale_ptr: *const u8,
    locale_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let mode = read_utf8(mode_ptr, mode_len).map_err(|st| (st, "invalid mode"))?;
            let locale = read_utf8(locale_ptr, locale_len).map_err(|st| (st, "invalid locale"))?;
            let out = domain::cms_resolve_actions(&rt.cms, kind, mode, locale)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "resolve_actions output underbudget"))
        })
    }
}

// ---------------------------------------------------------------------------
// Temporal & SEO / Sitemaps
// ---------------------------------------------------------------------------

/// Validate an IANA timezone name.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_validate_timezone(
    runtime: *mut MandrillRuntime,
    tz_ptr: *const u8,
    tz_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let tz = read_utf8(tz_ptr, tz_len).map_err(|st| (st, "invalid timezone"))?;
            let out = domain::cms_validate_timezone(&rt.cms, tz)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "validate_timezone output underbudget"))
        })
    }
}

/// Normalize a date/time and IANA timezone into `(utc_rfc3339, canonical_iana_zone)`.
///
/// # Safety
/// All pointers and lengths must be valid.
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
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let dt = read_utf8(dt_ptr, dt_len).map_err(|st| (st, "invalid datetime"))?;
            let tz = read_utf8(tz_ptr, tz_len).map_err(|st| (st, "invalid timezone"))?;
            let (utc, canon) = domain::cms_normalize_datetime(&rt.cms, dt, tz)?;
            write_two_out_bytes(
                &OutBuf {
                    src: utc.as_bytes(),
                    ptr: out_utc_ptr,
                    cap: out_utc_cap,
                    len: out_utc_len,
                },
                &OutBuf {
                    src: canon.as_bytes(),
                    ptr: out_tz_ptr,
                    cap: out_tz_cap,
                    len: out_tz_len,
                },
            )
            .map_err(|st| (st, "normalize_datetime output underbudget"))
        })
    }
}

/// Format a UNIX timestamp in an explicit IANA timezone.
///
/// # Safety
/// All pointers and lengths must be valid.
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
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let tz = read_utf8(tz_ptr, tz_len).map_err(|st| (st, "invalid timezone"))?;
            let out = domain::cms_format_unix_timestamp(
                &rt.cms,
                unix_secs,
                tz,
                include_time != 0,
                iso_date != 0,
            )?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "format_unix_timestamp output underbudget"))
        })
    }
}

/// Format a stored datetime localized for an IANA timezone.
///
/// # Safety
/// All pointers and lengths must be valid.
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
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let dt = read_utf8(dt_ptr, dt_len).map_err(|st| (st, "invalid datetime"))?;
            let tz = read_utf8(tz_ptr, tz_len).map_err(|st| (st, "invalid timezone"))?;
            let out = domain::cms_format_localized_datetime(&rt.cms, dt, tz)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "format_localized_datetime output underbudget"))
        })
    }
}

/// Format a stored datetime as a short localized date for an IANA timezone.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_format_localized_date_short(
    runtime: *mut MandrillRuntime,
    dt_ptr: *const u8,
    dt_len: usize,
    tz_ptr: *const u8,
    tz_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let dt = read_utf8(dt_ptr, dt_len).map_err(|st| (st, "invalid datetime"))?;
            let tz = read_utf8(tz_ptr, tz_len).map_err(|st| (st, "invalid timezone"))?;
            let out = domain::cms_format_localized_date_short(&rt.cms, dt, tz)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "format_localized_date_short output underbudget"))
        })
    }
}

/// Parse, normalize, break down, and format a duration expression.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_normalize_duration(
    runtime: *mut MandrillRuntime,
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let raw = read_utf8(raw_ptr, raw_len).map_err(|st| (st, "invalid duration"))?;
            let out = domain::cms_normalize_duration(&rt.cms, raw)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "normalize_duration output underbudget"))
        })
    }
}

/// Compute temporal status (`today`/`upcoming`/`past`) at `now_unix_secs`.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_temporal_status(
    runtime: *mut MandrillRuntime,
    start_ptr: *const u8,
    start_len: usize,
    dur_ptr: *const u8,
    dur_len: usize,
    now_unix_secs: i64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let start = read_utf8(start_ptr, start_len).map_err(|st| (st, "invalid start"))?;
            let dur = read_utf8(dur_ptr, dur_len).map_err(|st| (st, "invalid dur/tz"))?;
            let out = domain::cms_temporal_status(&rt.cms, start, dur, now_unix_secs)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "temporal_status output underbudget"))
        })
    }
}

/// Build an RFC 3986 percent-encoded canonical URL.
///
/// # Safety
/// All pointers and lengths must be valid.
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
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let origin = read_utf8(origin_ptr, origin_len).map_err(|st| (st, "invalid origin"))?;
            let path = read_utf8(path_ptr, path_len).map_err(|st| (st, "invalid path"))?;
            let pairs = read_pairs(query_ptr, query_count)?;
            let out = domain::cms_build_canonical_url(&rt.cms, origin, path, &pairs)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "build_canonical_url output underbudget"))
        })
    }
}

/// Render `effect_cms::seo::seo_head` HTML tags with optional `hreflang` alternates.
///
/// # Safety
/// All pointers and lengths must be valid.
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
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let title = read_utf8(title_ptr, title_len).map_err(|st| (st, "invalid title"))?;
            let desc = read_utf8(desc_ptr, desc_len).map_err(|st| (st, "invalid description"))?;
            let origin = read_utf8(origin_ptr, origin_len).map_err(|st| (st, "invalid origin"))?;
            let locs =
                read_utf8(locales_csv_ptr, locales_csv_len).map_err(|st| (st, "invalid locales"))?;
            let def_loc = read_utf8(default_locale_ptr, default_locale_len)
                .map_err(|st| (st, "invalid default_locale"))?;
            let suffix = read_utf8(path_suffix_ptr, path_suffix_len)
                .map_err(|st| (st, "invalid path_suffix"))?;
            let out = domain::cms_render_seo_head(
                &rt.cms, title, desc, origin, locs, def_loc, suffix,
            )?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "render_seo_head output underbudget"))
        })
    }
}

/// Render full `effect_cms::seo::SEOProps` head HTML from JSON.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_render_seo_head_full(
    runtime: *mut MandrillRuntime,
    props_ptr: *const u8,
    props_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let props = read_utf8(props_ptr, props_len).map_err(|st| (st, "invalid props JSON"))?;
            let out = domain::cms_render_seo_head_full(&rt.cms, props)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "render_seo_head_full output underbudget"))
        })
    }
}

/// Build Schema.org JSON-LD (`object`/`collection`/`item_list`/`collection_blocks`/`video`).
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_build_json_ld(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let payload =
                read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid payload"))?;
            let out = domain::cms_build_json_ld(&rt.cms, kind, payload)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "build_json_ld output underbudget"))
        })
    }
}

/// Compute filtered-list SEO (`robots`, `canonical_url`, `indexable`).
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_filtered_list_seo(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let payload =
                read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid payload"))?;
            let out = domain::cms_filtered_list_seo(&rt.cms, kind, payload)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "filtered_list_seo output underbudget"))
        })
    }
}

/// Build a Sitemap 0.9 XML document for `paths_csv` under `origin`.
///
/// # Safety
/// All pointers and lengths must be valid.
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
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let origin = read_utf8(origin_ptr, origin_len).map_err(|st| (st, "invalid origin"))?;
            let paths =
                read_utf8(paths_csv_ptr, paths_csv_len).map_err(|st| (st, "invalid paths"))?;
            let lm = read_utf8(lastmod_ptr, lastmod_len).map_err(|st| (st, "invalid lastmod"))?;
            let out = domain::cms_build_sitemap_xml(&rt.cms, &rt.memory, origin, paths, lm)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "build_sitemap_xml output underbudget"))
        })
    }
}

/// Build a Sitemap 0.9 XML document from rich JSON entries.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_build_sitemap_entries_xml(
    runtime: *mut MandrillRuntime,
    entries_ptr: *const u8,
    entries_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let entries =
                read_utf8(entries_ptr, entries_len).map_err(|st| (st, "invalid entries"))?;
            let out = domain::cms_build_sitemap_entries_xml(&rt.cms, &rt.memory, entries)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "build_sitemap_entries_xml output underbudget"))
        })
    }
}

/// Build a `<sitemapindex>` XML document enumerating sitemap-enabled registered resources.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_build_sitemap_index_xml(
    runtime: *mut MandrillRuntime,
    origin_ptr: *const u8,
    origin_len: usize,
    max_entries: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let origin = read_utf8(origin_ptr, origin_len).map_err(|st| (st, "invalid origin"))?;
            let out =
                domain::cms_build_sitemap_index_xml(&rt.cms, &rt.memory, origin, max_entries)?;
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "build_sitemap_index_xml output underbudget"))
        })
    }
}

// ---------------------------------------------------------------------------
// Phase R15: Full `crates/effect_cms` Platform Bridge (16 new C-ABI exports)
// ---------------------------------------------------------------------------

/// Query `REGION_CMS` regional memory usage, capacity, and prepared pool telemetry.
///
/// # Safety
/// `runtime` and `out_stats` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_memory_stats(
    runtime: *mut MandrillRuntime,
    out_stats: *mut MandrillCmsMemoryStats,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            if out_stats.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillCmsMemoryStats"));
            }
            let stats = platform::cms_memory_stats(rt)?;
            write_out_scalar(out_stats, stats)
                .map_err(|st| (st, "cms_memory_stats write failed"))
        })
    }
}

/// Configure CMS platform options (`FreshnessPolicy`, CSRF field name, route mode, labels, limits).
///
/// # Safety
/// `runtime` and `config` (including its borrowed UTF-8 slices) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_platform_configure(
    runtime: *mut MandrillRuntime,
    config: *const MandrillCmsPlatformConfig,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            if config.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillCmsPlatformConfig"));
            }
            platform::cms_platform_configure(rt, &*config)
        })
    }
}

/// Check per-resource CMS access (auth, `<prefix>:{view,create,edit,delete}` RBAC,
/// TOCTOU revision, and constant-time CSRF on mutating actions).
///
/// # Safety
/// `runtime`, `req`, and `out_decision` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_access_check_resource(
    runtime: *mut MandrillRuntime,
    req: *const MandrillCmsAccessCheckRequest,
    out_decision: *mut MandrillCmsAccessDecision,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            if req.is_null() || out_decision.is_null() {
                return Err((
                    MandrillStatus::InvalidArg,
                    "null access check request or decision pointer",
                ));
            }
            let decision = access_routing::cms_access_check_resource(rt, &*req)?;
            write_out_scalar(out_decision, decision)
                .map_err(|st| (st, "access_check_resource write failed"))
        })
    }
}

/// Filter registered CMS resources by per-resource `<prefix>:view` RBAC via `ManagementAccessPolicy`.
///
/// # Safety
/// `runtime`, `req`, and the output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_dashboard_filter_resources(
    runtime: *mut MandrillRuntime,
    req: *const MandrillCmsDashboardFilterRequest,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            if req.is_null() {
                return Err((
                    MandrillStatus::InvalidArg,
                    "null MandrillCmsDashboardFilterRequest",
                ));
            }
            let json = access_routing::cms_dashboard_filter_resources(rt, &*req)?;
            write_out_str(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "dashboard_filter_resources output underbudget"))
        })
    }
}

/// Validate a CMS resource action via `ActionValidationService` in `REGION_CMS`,
/// returning ALL field-level validation issues.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_validate_action_multi(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    action_ptr: *const u8,
    action_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let action = read_utf8(action_ptr, action_len).map_err(|st| (st, "invalid action"))?;
            let payload =
                read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid payload"))?;
            let json = workflows::cms_validate_action_multi(rt, kind, action, payload)?;
            write_out_str(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "validate_action_multi output underbudget"))
        })
    }
}

/// Validate submitted relation rows via `effect_cms::validation::RelationValidationService`.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_validate_relations_v2(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    rel_ptr: *const u8,
    rel_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let rel = read_utf8(rel_ptr, rel_len).map_err(|st| (st, "invalid relation"))?;
            let payload =
                read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid payload"))?;
            let json = workflows::cms_validate_relations_v2(rt, kind, rel, payload)?;
            write_out_str(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "validate_relations_v2 output underbudget"))
        })
    }
}

/// Resolve unified vs split `ResourceRouteSet` with strict RFC 3986 `{id}` encoding.
///
/// # Safety
/// `runtime`, `req`, and the output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_route_set_resolve(
    runtime: *mut MandrillRuntime,
    req: *const MandrillCmsRouteResolveRequest,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            if req.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillCmsRouteResolveRequest"));
            }
            let json = access_routing::cms_route_set_resolve(&rt.cms, &*req)?;
            write_out_str(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "route_set_resolve output underbudget"))
        })
    }
}

/// Execute a CMS mutation through W7 `execute_resource_mutation`, enforcing
/// validation-before-mutation and pre-cancellation (0 command executions on invalid/cancelled).
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_execute_command_checked(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    action_ptr: *const u8,
    action_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let action = read_utf8(action_ptr, action_len).map_err(|st| (st, "invalid action"))?;
            let payload =
                read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid payload"))?;
            let json = workflows::cms_execute_command_checked(rt, kind, action, payload)?;
            write_out_str(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "execute_command_checked output underbudget"))
        })
    }
}

/// Execute the W20 -> W21 `RelationValidationService` -> `RelationMutationService` pipeline.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_mutate_relations(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    rel_ptr: *const u8,
    rel_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let rel = read_utf8(rel_ptr, rel_len).map_err(|st| (st, "invalid relation"))?;
            let payload =
                read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid payload"))?;
            let json = workflows::cms_mutate_relations(rt, kind, rel, payload)?;
            write_out_str(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "mutate_relations output underbudget"))
        })
    }
}

/// Promote a single media attachment to `"hero"` while preserving exact input order.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_media_promote_hero(
    runtime: *mut MandrillRuntime,
    attachments_ptr: *const u8,
    attachments_len: usize,
    asset_id_ptr: *const u8,
    asset_id_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let attachments = read_utf8(attachments_ptr, attachments_len)
                .map_err(|st| (st, "invalid attachments JSON"))?;
            let asset_id =
                read_utf8(asset_id_ptr, asset_id_len).map_err(|st| (st, "invalid asset_id"))?;
            let json = media_authoring::cms_media_promote_hero(&rt.cms, attachments, asset_id)?;
            write_out_str(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "media_promote_hero output underbudget"))
        })
    }
}

/// Validate and normalize a media upload specification via `effect_cms::media::assets`.
///
/// # Safety
/// `runtime`, `spec`, and the output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_media_validate_upload(
    runtime: *mut MandrillRuntime,
    spec: *const MandrillCmsMediaUploadSpec,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            if spec.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillCmsMediaUploadSpec"));
            }
            let json = media_authoring::cms_media_validate_upload(&rt.cms, &*spec)?;
            write_out_str(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "media_validate_upload output underbudget"))
        })
    }
}

/// Normalize and validate a media picker query via `effect_cms::media::assets::normalize_media_query`.
///
/// # Safety
/// `runtime`, `req`, and the output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_media_picker_query(
    runtime: *mut MandrillRuntime,
    req: *const MandrillCmsMediaPickerQuery,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            if req.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillCmsMediaPickerQuery"));
            }
            let json = media_authoring::cms_media_picker_query(&rt.cms, &*req)?;
            write_out_str(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "media_picker_query output underbudget"))
        })
    }
}

/// Evaluate a CMS form submission via `effect_cms::forms::Service::rehydrate`
/// with multi-issue validation, constant-time CSRF check, and optional HTML rendering.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_form_evaluate(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let payload =
                read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid payload"))?;
            let json = workflows::cms_form_evaluate(rt, kind, payload)?;
            write_out_str(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "form_evaluate output underbudget"))
        })
    }
}

/// Resolve an authoring translation key synchronously (`op_id == 0`) via `effect_cms::routing::translate`
/// or dispatch an async reverse `MandrillCmsCapabilityKind::TranslateKey` event (`op_id != 0`).
///
/// # Safety
/// All pointers and lengths must be valid (in async mode `op_id != 0`, `out_ptr`/`out_len` may be null).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_authoring_translate_key(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    kind_ptr: *const u8,
    kind_len: usize,
    locale_ptr: *const u8,
    locale_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let kind = read_utf8(kind_ptr, kind_len).map_err(|st| (st, "invalid kind"))?;
            let locale = read_utf8(locale_ptr, locale_len).map_err(|st| (st, "invalid locale"))?;
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid key"))?;
            let out = media_authoring::cms_authoring_translate_key(rt, op_id, kind, locale, key)?;
            if op_id != 0 {
                if !out_len.is_null() {
                    out_len.write(0);
                }
                return Ok(());
            }
            write_out_str(&out, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "authoring_translate_key output underbudget"))
        })
    }
}

/// Render shortcodes via `PreparedShortcodeRenderer` (`REGION_CMS`) + `ContentLinkShortcodeCatalog`.
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_render_shortcodes_prepared(
    runtime: *mut MandrillRuntime,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            let payload =
                read_utf8(payload_ptr, payload_len).map_err(|st| (st, "invalid payload"))?;
            let json = media_authoring::cms_render_shortcodes_prepared(rt, payload)?;
            write_out_str(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "render_shortcodes_prepared output underbudget"))
        })
    }
}

/// Build a per-resource RBAC-filtered dashboard summary via `ManagementAccessPolicy`,
/// `DashboardService::cards`, and `FreshnessPolicy`.
///
/// # Safety
/// `runtime`, `req`, and the output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_dashboard_summary(
    runtime: *mut MandrillRuntime,
    req: *const MandrillCmsDashboardFilterRequest,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Cms, |rt| {
            if req.is_null() {
                return Err((
                    MandrillStatus::InvalidArg,
                    "null MandrillCmsDashboardFilterRequest",
                ));
            }
            let json = access_routing::cms_dashboard_summary(rt, &*req)?;
            write_out_str(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "dashboard_summary output underbudget"))
        })
    }
}
