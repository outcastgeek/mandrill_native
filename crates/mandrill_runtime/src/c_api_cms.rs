//! Complete C-ABI entrypoints for `crates/effect_cms` (`cms`), covering:
//! - Resource registration, binary per-field form schema (`MandrillCmsFormFieldSpec`),
//!   full `contentmgmt2` `ResourceDefinition` + `ResourceRelationDescriptor` configuration,
//!   and localized UI translation catalog registration.
//! - Tier-1/Tier-2/Tier-3 populated rendering (`list`, `detail`, `form`, `dashboard`,
//!   Datastar live search/pagination SSE), per-`(kind, page_kind)` `SharedHtml` overrides
//!   across all 4 page kinds, and document layout wrappers.
//! - Zero-Foreign-Thread Reverse `CmsCapabilityCall` async flows (`QueryList`, `QueryDetail`,
//!   `ExecuteCommand`, `MediaStore`) populating real consumer records & CSRF tokens.
//! - Domain engines: `content` (formats/shortcodes/assets/sanitize/slugify), `attachments` &
//!   `contentmedia`, `localization` & W13 `authoring`, `queries`/`validation`/`commands`,
//!   full `seo` (JSON-LD, filtered list SEO, rich sitemaps & `<sitemapindex>`), and `temporal`.

use crate::abi::{
    MandrillCmsCapabilityKind, MandrillCmsFormFieldSpec, MandrillCmsResourceSpec, MandrillEvent,
    MandrillEventKind, MandrillHeaderPair, MandrillRuntime, MandrillStatus, MandrillSubsystem,
};
use crate::c_api_core::{borrow_runtime, read_bytes, read_utf8, write_out_bytes};
use crate::cms::{
    CmsPageKind, CmsSitemapEntryInput, CmsSubsystemState, OwnedCmsResourceSpec,
    parse_form_sections_abi,
};
use crate::event_ring::EventRing;
use effect_cms::seo::SEOProps;
use native_interop::catch_ffi;
use serde_json::{Map, Value};
use std::sync::Arc;

/// Helper to build a failure [`MandrillEvent`] for `CmsReplyComplete`.
const fn cms_reply_error_event(op_id: u64, status: MandrillStatus) -> MandrillEvent {
    MandrillEvent {
        kind: MandrillEventKind::CmsReplyComplete as u32,
        status: status.as_i32(),
        op_id,
        resource_id: 0,
        aux_id: 0,
        flags: 0,
        payload_len: 0,
        payload_ptr: core::ptr::null(),
        trace_id_hi: 0,
        trace_id_lo: 0,
    }
}

/// Merge runtime request metadata (`locale`, `base_path`, `csrf_token`, `manage_view`) into
/// consumer-returned JSON payload bytes for `QueryList` or `QueryDetail`.
fn merge_consumer_page_payload(
    raw_bytes: &[u8],
    is_list: bool,
    locale: &str,
    base_path: &str,
    csrf_token: &str,
    manage_view: bool,
) -> Result<String, MandrillStatus> {
    let mut obj: Map<String, Value> = if raw_bytes.is_empty() {
        Map::new()
    } else {
        let text = core::str::from_utf8(raw_bytes).map_err(|_| MandrillStatus::ProtocolError)?;
        let trimmed = text.trim();
        if trimmed.is_empty() {
            Map::new()
        } else {
            let parsed: Value =
                serde_json::from_str(trimmed).map_err(|_| MandrillStatus::ProtocolError)?;
            match parsed {
                Value::Object(map) => map,
                Value::Array(arr) if is_list => {
                    let mut m = Map::new();
                    m.insert(String::from("items"), Value::Array(arr));
                    m
                }
                _ => return Err(MandrillStatus::ProtocolError),
            }
        }
    };
    if !obj.contains_key("locale") && !locale.is_empty() {
        obj.insert(String::from("locale"), Value::String(locale.to_owned()));
    }
    if !obj.contains_key("base_path") && !base_path.is_empty() {
        obj.insert(
            String::from("base_path"),
            Value::String(base_path.to_owned()),
        );
    }
    if !obj.contains_key("csrf_token") && !csrf_token.is_empty() {
        obj.insert(
            String::from("csrf_token"),
            Value::String(csrf_token.to_owned()),
        );
    }
    if !obj.contains_key("manage_view") {
        obj.insert(String::from("manage_view"), Value::Bool(manage_view));
    }
    Ok(Value::Object(obj).to_string())
}

// ---------------------------------------------------------------------------
// 1. Resource Registration, Schema, Full Definition, Translations & Overrides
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
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if spec.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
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

/// Register or replace the declared form sections and per-field form widgets for a CMS resource.
///
/// # Safety
/// `runtime`, `kind_ptr`, and `fields_ptr[..fields_len]` (including embedded slices and option pairs)
/// must remain valid for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_set_resource_form_schema(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    fields_ptr: *const MandrillCmsFormFieldSpec,
    fields_len: usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let raw_fields = if fields_len == 0 {
            &[][..]
        } else {
            if fields_ptr.is_null() {
                return Ok(MandrillStatus::InvalidArg.as_i32());
            }
            unsafe { core::slice::from_raw_parts(fields_ptr, fields_len) }
        };
        let sections = match unsafe { parse_form_sections_abi(raw_fields, inner.html.as_deref()) } {
            Ok(secs) => secs,
            Err(st) => return Ok(st.as_i32()),
        };
        Ok(inner
            .cms
            .set_resource_form_schema(kind, sections)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Attach a frozen `SharedHtml` custom editor (from `sink_id`) onto a registered CMS resource
/// form field (e.g., a `typed_value` field) and release `sink_id`.
///
/// # Safety
/// `runtime`, `kind_ptr`, and `field_key_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_set_field_typed_editor(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    field_key_ptr: *const u8,
    field_key_len: usize,
    sink_id: u64,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(field_key) = (unsafe { read_utf8(field_key_ptr, field_key_len) }) else {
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
            .set_field_typed_editor(kind, field_key, shared)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Configure full `contentmgmt2` `ResourceDefinition` (list, detail, dashboard, filters, actions,
/// localized widgets, management route mode, display keys, SEO, sitemap, and checked relations).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_configure_resource_model(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    model_json_ptr: *const u8,
    model_json_len: usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(model_json) = (unsafe { read_utf8(model_json_ptr, model_json_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.configure_resource_model_json(kind, model_json) {
            Ok(_) => Ok(MandrillStatus::Ok.as_i32()),
            Err((status, msg)) => {
                inner.record_error(MandrillSubsystem::Cms, status, &msg);
                Ok(status.as_i32())
            }
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Register or merge localized UI message translations for `locale`.
///
/// # Safety
/// `runtime`, `locale_ptr`, and `entries_ptr[..entries_len]` must remain valid for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_set_translations(
    runtime: *mut MandrillRuntime,
    locale_ptr: *const u8,
    locale_len: usize,
    entries_ptr: *const MandrillHeaderPair,
    entries_len: usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(locale) = (unsafe { read_utf8(locale_ptr, locale_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let mut pairs = Vec::with_capacity(entries_len);
        if entries_len > 0 {
            if entries_ptr.is_null() {
                return Ok(MandrillStatus::InvalidArg.as_i32());
            }
            let slice = unsafe { core::slice::from_raw_parts(entries_ptr, entries_len) };
            for pair in slice {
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
        Ok(inner.cms.set_translations(locale, &pairs).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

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

/// Freeze `sink_id` into a `crates/effect_html::SharedHtml` override for CMS `(kind, page_kind)`
/// (`0=List, 1=Detail, 2=Form, 3=Dashboard`), consuming & releasing `sink_id`.
///
/// # Safety
/// `runtime` and `kind_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_set_page_override(
    runtime: *mut MandrillRuntime,
    kind_ptr: *const u8,
    kind_len: usize,
    page_kind: u32,
    sink_id: u64,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(pk) = CmsPageKind::from_u32(page_kind) else {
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
        Ok(inner.cms.set_page_override(kind, pk, shared).as_i32())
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
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(pk) = CmsPageKind::from_u32(page_kind) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(inner.cms.clear_page_override(kind, pk).as_i32())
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

// ---------------------------------------------------------------------------
// 2. Populated 3-Tier Renderers & Reverse Async Capability Workflows
// ---------------------------------------------------------------------------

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
        let Some(pk) = CmsPageKind::from_u32(page_kind) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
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

/// Render a populated Tier-1/Tier-2 list page from a structured JSON data payload.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(payload) = (unsafe { read_utf8(payload_ptr, payload_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.render_list_page_with_data(kind, payload) {
            Ok(html_str) => {
                Ok(unsafe { write_out_bytes(html_str.as_bytes(), out_ptr, out_cap, out_len) }
                    .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Render a populated Tier-1/Tier-2 detail page from a structured JSON record payload.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(payload) = (unsafe { read_utf8(payload_ptr, payload_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.render_detail_page_with_data(kind, payload) {
            Ok(html_str) => {
                Ok(unsafe { write_out_bytes(html_str.as_bytes(), out_ptr, out_cap, out_len) }
                    .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Render a populated Tier-1/Tier-2 create/edit form page with live values, validation issues,
/// mode-filtered submit actions, `LocalizedTabs`, `MediaAttachmentManager`, `relation_control`,
/// and automatic two-column media workbench.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(payload) = (unsafe { read_utf8(payload_ptr, payload_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.render_form_page_with_state(kind, payload) {
            Ok(html_str) => {
                Ok(unsafe { write_out_bytes(html_str.as_bytes(), out_ptr, out_cap, out_len) }
                    .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Render a populated Tier-1/Tier-2 dashboard page from a structured JSON data payload.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(payload) = (unsafe { read_utf8(payload_ptr, payload_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.render_dashboard_page_with_data(kind, payload) {
            Ok(html_str) => {
                Ok(unsafe { write_out_bytes(html_str.as_bytes(), out_ptr, out_cap, out_len) }
                    .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Render a Datastar v1 live search/pagination SSE patch (`datastar-patch-elements` + optional
/// `datastar-patch-signals`) using `effect_cms::resourcepages` SSE URL rules.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(selector) = (unsafe { read_utf8(selector_ptr, selector_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(fragment) = (unsafe { read_utf8(fragment_ptr, fragment_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(signal) = (unsafe { read_utf8(signal_ptr, signal_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(next_url) = (unsafe { read_utf8(next_url_ptr, next_url_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner
            .cms
            .render_search_sse(selector, fragment, signal, next_url, replace_mode != 0)
        {
            Ok(sse) => {
                Ok(unsafe { write_out_bytes(sse.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Request a populated CMS list page asynchronously on Tokio.
///
/// Dispatches reverse `CmsCapabilityCall(QueryList)` onto `EventRing` (ZERO Tokio -> SBCL
/// callbacks), parses the consumer's returned JSON rows/items and merges `locale`/`base_path`/
/// `csrf_token`/`manage_view`, renders the populated `effect_cms` `@ui-sdk/web` page (or
/// registered `SharedHtml` override), and emits `CmsReplyComplete`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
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
        let Ok(base_path) = (unsafe { read_utf8(base_path_ptr, base_path_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(csrf) = (unsafe { read_utf8(csrf_ptr, csrf_len) }) else {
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
        let base_path_owned = base_path.to_owned();
        let csrf_owned = csrf.to_owned();
        let manage = manage_view != 0;
        let spawn_st = env.spawn_tracked(rt, async move {
            let cap_res = cms
                .dispatch_capability_call(
                    &env_clone.event_ring,
                    MandrillCmsCapabilityKind::QueryList,
                    &kind_owned,
                    locale_owned.as_bytes().to_vec(),
                )
                .await;
            let event = match cap_res {
                Ok(consumer_rows) => match merge_consumer_page_payload(
                    &consumer_rows,
                    true,
                    &locale_owned,
                    &base_path_owned,
                    &csrf_owned,
                    manage,
                )
                .and_then(|merged| cms.render_list_page_with_data(&kind_owned, &merged))
                {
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
                    Err(st) => cms_reply_error_event(op_id, st),
                },
                Err(st) => cms_reply_error_event(op_id, st),
            };
            let _ = EventRing::push_async(queue, event).await;
        });
        Ok(spawn_st.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Request a populated CMS detail page asynchronously on Tokio via reverse `QueryDetail`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if !inner.cms.is_enabled() {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        }
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(record_id) = (unsafe { read_utf8(record_id_ptr, record_id_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(locale) = (unsafe { read_utf8(locale_ptr, locale_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(base_path) = (unsafe { read_utf8(base_path_ptr, base_path_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(csrf) = (unsafe { read_utf8(csrf_ptr, csrf_len) }) else {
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
        let rec_owned = record_id.to_owned();
        let locale_owned = locale.to_owned();
        let base_path_owned = base_path.to_owned();
        let csrf_owned = csrf.to_owned();
        let manage = manage_view != 0;
        let spawn_st = env.spawn_tracked(rt, async move {
            let cap_res = cms
                .dispatch_capability_call(
                    &env_clone.event_ring,
                    MandrillCmsCapabilityKind::QueryDetail,
                    &kind_owned,
                    rec_owned.into_bytes(),
                )
                .await;
            let event = match cap_res {
                Ok(consumer_record) => match merge_consumer_page_payload(
                    &consumer_record,
                    false,
                    &locale_owned,
                    &base_path_owned,
                    &csrf_owned,
                    manage,
                )
                .and_then(|merged| cms.render_detail_page_with_data(&kind_owned, &merged))
                {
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
                    Err(st) => cms_reply_error_event(op_id, st),
                },
                Err(st) => cms_reply_error_event(op_id, st),
            };
            let _ = EventRing::push_async(queue, event).await;
        });
        Ok(spawn_st.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Dispatch an async reverse `ExecuteCommand` capability call and return the settlement payload.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_request_execute_command(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    kind_ptr: *const u8,
    kind_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if !inner.cms.is_enabled() {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        }
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(bytes) = (unsafe { read_bytes(payload_ptr, payload_len) }) else {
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
        let req_bytes = bytes.to_vec();
        let spawn_st = env.spawn_tracked(rt, async move {
            let cap_res = cms
                .dispatch_capability_call(
                    &env_clone.event_ring,
                    MandrillCmsCapabilityKind::ExecuteCommand,
                    &kind_owned,
                    req_bytes,
                )
                .await;
            let event = match cap_res {
                Ok(reply_bytes) => {
                    let (res_id, ptr, len) = payloads.insert(reply_bytes);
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
                Err(st) => cms_reply_error_event(op_id, st),
            };
            let _ = EventRing::push_async(queue, event).await;
        });
        Ok(spawn_st.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Dispatch an async reverse `MediaStore` capability call and return the resolved media payload.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_request_media_resolve(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    kind_ptr: *const u8,
    kind_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if !inner.cms.is_enabled() {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        }
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(bytes) = (unsafe { read_bytes(payload_ptr, payload_len) }) else {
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
        let req_bytes = bytes.to_vec();
        let spawn_st = env.spawn_tracked(rt, async move {
            let cap_res = cms
                .dispatch_capability_call(
                    &env_clone.event_ring,
                    MandrillCmsCapabilityKind::MediaStore,
                    &kind_owned,
                    req_bytes,
                )
                .await;
            let event = match cap_res {
                Ok(reply_bytes) => {
                    let (res_id, ptr, len) = payloads.insert(reply_bytes);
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
                Err(st) => cms_reply_error_event(op_id, st),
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
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.pending_capability_details(call_id) {
            Ok((call_kind, resource_kind, raw_payload)) => {
                if !out_call_kind.is_null() {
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
// 3. Content, Shortcodes, Assets, Slugify, Attachments & ContentMedia
// ---------------------------------------------------------------------------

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

/// Normalize content format (`markdown`/`org`/`edn`) and compute storage columns as JSON.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(fmt) = (unsafe { read_utf8(fmt_ptr, fmt_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(body) = (unsafe { read_utf8(body_ptr, body_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.storage_columns_for_format(fmt, body) {
            Ok(json_str) => {
                Ok(unsafe { write_out_bytes(json_str.as_bytes(), out_ptr, out_cap, out_len) }
                    .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Reconstruct `{format, source}` from stored `content_markdown` and `content_org` columns.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let md = if md_ptr.is_null() {
            None
        } else {
            let Ok(s) = (unsafe { read_utf8(md_ptr, md_len) }) else {
                return Ok(MandrillStatus::InvalidArg.as_i32());
            };
            (!s.is_empty()).then_some(s)
        };
        let org = if org_ptr.is_null() {
            None
        } else {
            let Ok(s) = (unsafe { read_utf8(org_ptr, org_len) }) else {
                return Ok(MandrillStatus::InvalidArg.as_i32());
            };
            (!s.is_empty()).then_some(s)
        };
        match inner.cms.source_from_stored_fields(md, org) {
            Ok(json_str) => {
                Ok(unsafe { write_out_bytes(json_str.as_bytes(), out_ptr, out_cap, out_len) }
                    .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Expand `[[callout ...]]`, `[[cta ...]]`, and `[[link ...]]` shortcodes into safe HTML.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_render_shortcodes(
    runtime: *mut MandrillRuntime,
    text_ptr: *const u8,
    text_len: usize,
    targets_json_ptr: *const u8,
    targets_json_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(text) = (unsafe { read_utf8(text_ptr, text_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(targets) = (unsafe { read_utf8(targets_json_ptr, targets_json_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.render_shortcodes(text, targets) {
            Ok(html_str) => {
                Ok(unsafe { write_out_bytes(html_str.as_bytes(), out_ptr, out_cap, out_len) }
                    .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Resolve a content asset URL against `base_url` via `effect_cms::content::resolve_content_asset_url`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(base) = (unsafe { read_utf8(base_ptr, base_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(path) = (unsafe { read_utf8(path_ptr, path_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.resolve_asset_url(base, path) {
            Ok(url) => {
                Ok(unsafe { write_out_bytes(url.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Slugify `title` enforcing an explicit positive `max_chars` limit.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(title) = (unsafe { read_utf8(title_ptr, title_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.slugify_text(title, max_chars) {
            Ok(slug) => {
                Ok(unsafe { write_out_bytes(slug.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Run attachment algebra (`dedupe`, `attach`, `promote`, `remove`) over JSON inputs.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_normalize_attachments(
    runtime: *mut MandrillRuntime,
    inputs_json_ptr: *const u8,
    inputs_json_len: usize,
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(inputs) = (unsafe { read_utf8(inputs_json_ptr, inputs_json_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(action) = (unsafe { read_utf8(action_ptr, action_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(asset_id) = (unsafe { read_utf8(asset_id_ptr, asset_id_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(role) = (unsafe { read_utf8(role_ptr, role_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner
            .cms
            .normalize_attachments_json(inputs, action, asset_id, role)
        {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Build a canonical `[[media ...]]` shortcode via `effect_cms::attachments::media_shortcode`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(asset_id) = (unsafe { read_utf8(asset_id_ptr, asset_id_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(role) = (unsafe { read_utf8(role_ptr, role_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.build_media_shortcode(asset_id, role) {
            Ok(sc) => {
                Ok(unsafe { write_out_bytes(sc.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Derive `ContentMediaItem[]` and primary `ContentVideo` JSON from attachment items JSON.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_content_media_from_attachments(
    runtime: *mut MandrillRuntime,
    attachments_json_ptr: *const u8,
    attachments_json_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(att_json) = (unsafe { read_utf8(attachments_json_ptr, attachments_json_len) })
        else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.content_media_from_attachments_json(att_json) {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// 4. Localization Drafts & W13 Authoring Translation
// ---------------------------------------------------------------------------

/// Extract localized text or content drafts from submitted form key-value JSON.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_collect_localized_drafts(
    runtime: *mut MandrillRuntime,
    form_json_ptr: *const u8,
    form_json_len: usize,
    locales_csv_ptr: *const u8,
    locales_csv_len: usize,
    prefix_ptr: *const u8,
    prefix_len: usize,
    is_content: u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(form_json) = (unsafe { read_utf8(form_json_ptr, form_json_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(locales_csv) = (unsafe { read_utf8(locales_csv_ptr, locales_csv_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(prefix) = (unsafe { read_utf8(prefix_ptr, prefix_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.collect_localized_drafts_json(
            form_json,
            locales_csv,
            prefix,
            is_content != 0,
        ) {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Serialize localized text drafts into compact canonical JSON.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_serialize_localized_descriptions(
    runtime: *mut MandrillRuntime,
    drafts_json_ptr: *const u8,
    drafts_json_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(drafts) = (unsafe { read_utf8(drafts_json_ptr, drafts_json_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.serialize_localized_descriptions(drafts) {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Parse stored description JSON into ordered localized text drafts across `locales_csv`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_parse_localized_descriptions(
    runtime: *mut MandrillRuntime,
    locales_csv_ptr: *const u8,
    locales_csv_len: usize,
    raw_json_ptr: *const u8,
    raw_json_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(locales) = (unsafe { read_utf8(locales_csv_ptr, locales_csv_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(raw) = (unsafe { read_utf8(raw_json_ptr, raw_json_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.parse_localized_descriptions(locales, raw) {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Parse provider-returned authoring translation JSON (stripping Markdown fences & repairing escapes).
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_parse_authoring_fields_json(
    runtime: *mut MandrillRuntime,
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(raw) = (unsafe { read_utf8(raw_ptr, raw_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.parse_authoring_fields_json(raw) {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Build a Datastar v1 SSE authoring translation patch (`status`/`failure`/`unavailable`/`translated`).
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_build_authoring_sse_patch(
    runtime: *mut MandrillRuntime,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(payload) = (unsafe { read_utf8(payload_ptr, payload_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.build_authoring_sse_patch(payload) {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// 5. Queries, Filters, Relations, Validation Contracts & Action Resolution
// ---------------------------------------------------------------------------

/// Tokenize a CMS search query string via `effect_cms::queries::search_tokens_with_options`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(query) = (unsafe { read_utf8(query_ptr, query_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.tokenize_search(query, max_tokens) {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Compute a toggled filter URL (`single` or `multi_all`) preserving unrelated query parameters.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(url) = (unsafe { read_utf8(url_ptr, url_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(param) = (unsafe { read_utf8(param_ptr, param_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(mode) = (unsafe { read_utf8(mode_ptr, mode_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(val) = (unsafe { read_utf8(val_ptr, val_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner
            .cms
            .filter_toggle_url(url, key, param, mode, val, reset_page != 0)
        {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Parse a raw composite or polymorphic relation selection token against a registered relation.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(rel) = (unsafe { read_utf8(rel_ptr, rel_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(token) = (unsafe { read_utf8(token_ptr, token_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.parse_relation_selection_json(kind, rel, token) {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Validate submitted relation rows (cardinality, min/max, duplicate keys, patch/replacement).
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(rel) = (unsafe { read_utf8(rel_ptr, rel_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(payload) = (unsafe { read_utf8(payload_ptr, payload_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.validate_relation_rows_json(kind, rel, payload) {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Validate a JSON payload against a built-in `effect_cms::validation` contract selector.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(selector) = (unsafe { read_utf8(selector_ptr, selector_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(payload) = (unsafe { read_utf8(payload_ptr, payload_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.validate_builtin_contract_json(selector, payload) {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Resolve mode-filtered `SubmitActionVM` buttons for `(resource_kind, mode, locale)`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(mode) = (unsafe { read_utf8(mode_ptr, mode_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(locale) = (unsafe { read_utf8(locale_ptr, locale_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.resolve_actions_json(kind, mode, locale) {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// 6. Temporal (IANA Timezones, Datetimes, Durations, Status)
// ---------------------------------------------------------------------------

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

/// Format a stored date/time string as a short localized date via `effect_cms::temporal`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(dt) = (unsafe { read_utf8(dt_ptr, dt_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(tz) = (unsafe { read_utf8(tz_ptr, tz_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.format_localized_date_short(dt, tz) {
            Ok(text) => {
                Ok(unsafe { write_out_bytes(text.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Parse, normalize, break down, and format a duration expression (`"90m"`, `"2h 30m"`, `"1d"`).
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_normalize_duration(
    runtime: *mut MandrillRuntime,
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(raw) = (unsafe { read_utf8(raw_ptr, raw_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.normalize_duration_json(raw) {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Compute temporal status (`"upcoming"`, `"ongoing"`, `"past"`) at `now_unix_secs`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_temporal_status(
    runtime: *mut MandrillRuntime,
    start_ptr: *const u8,
    start_len: usize,
    duration_ptr: *const u8,
    duration_len: usize,
    now_unix_secs: i64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(start) = (unsafe { read_utf8(start_ptr, start_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(dur) = (unsafe { read_utf8(duration_ptr, duration_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner
            .cms
            .compute_temporal_status(start, dur, now_unix_secs)
        {
            Ok(st_str) => {
                Ok(unsafe { write_out_bytes(st_str.as_bytes(), out_ptr, out_cap, out_len) }
                    .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// 7. SEO, Schema.org JSON-LD, Filtered List SEO & Sitemaps
// ---------------------------------------------------------------------------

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
            let slice = unsafe { core::slice::from_raw_parts(query_ptr, query_count) };
            for pair in slice {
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

/// Render full `effect_cms::seo::SEOProps` head HTML from JSON (robots, og_image, jsonld, meta).
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_render_seo_head_full(
    runtime: *mut MandrillRuntime,
    props_json_ptr: *const u8,
    props_json_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(props_json) = (unsafe { read_utf8(props_json_ptr, props_json_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.render_seo_head_full_json(props_json) {
            Ok(html_str) => {
                Ok(unsafe { write_out_bytes(html_str.as_bytes(), out_ptr, out_cap, out_len) }
                    .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Generate Schema.org JSON-LD (`object`, `collection`, `item_list`, `collection_blocks`, `video`).
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(payload) = (unsafe { read_utf8(payload_ptr, payload_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.build_json_ld(kind, payload) {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Compute filtered-list SEO (`robots`, `canonical_url`, `indexable`) honoring resource policy.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(kind) = (unsafe { read_utf8(kind_ptr, kind_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(payload) = (unsafe { read_utf8(payload_ptr, payload_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.compute_filtered_list_seo_json(kind, payload) {
            Ok(res) => {
                Ok(unsafe { write_out_bytes(res.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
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

/// Build an XML Sitemap 0.9 document from rich JSON entries (`loc`, `lastmod`, `changefreq`,
/// `priority`, `alternates`).
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cms_build_sitemap_entries_xml(
    runtime: *mut MandrillRuntime,
    entries_json_ptr: *const u8,
    entries_json_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(entries_json) = (unsafe { read_utf8(entries_json_ptr, entries_json_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.build_sitemap_entries_json_xml(entries_json) {
            Ok(xml) => {
                Ok(unsafe { write_out_bytes(xml.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Build a `<sitemapindex>` XML document enumerating all sitemap-enabled registered resources.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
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
    catch_ffi(|| {
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(origin) = (unsafe { read_utf8(origin_ptr, origin_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match inner.cms.build_sitemap_index_xml(origin, max_entries) {
            Ok(xml) => {
                Ok(unsafe { write_out_bytes(xml.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}
