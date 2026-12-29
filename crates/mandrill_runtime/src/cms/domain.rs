//! Pure domain-engine exports standing strictly on `crates/effect_cms`
//! (`content`, `attachments`, `media::contentmedia`, `localization`, `authoring`,
//! `queries`, `validation`, `temporal`, `seo`). Zero `serde_json`, zero hand-built
//! JSON/HTML/SSE/XML strings.

use super::platform::with_cms_scratch_buffer;
use super::{
    CmsState, JSON_DEPTH, build_json_string, j_as_arr, j_as_obj, j_bool, j_f64, j_for_each_entry,
    j_i64, j_str, j_str_or, j_str_or_ref, json_bool_field, json_i64_field, json_str_field,
};
use crate::abi::{MandrillHeaderPair, MandrillStatus};
use crate::effect_ops::parse_json_value;
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, read_utf8};
use crate::html::HtmlState;
use crate::runtime::MandrillRuntimeInner;
use effect::memory::{Buffer, PreparedMemory};
use effect::{
    DuplicateFields, JsonValue, LogLevel, ParseLimits, ParsePolicy, SchemaErrorMode, SchemaPolicy,
    UnknownFields, memory_write,
};
use effect_tracing::SinkFieldValue;
use effect_cms::attachments::{
    MediaAttachmentFormItem, MediaAttachmentInput, MediaAttachmentRoleOptions,
    attach_asset_ids_to_attachment_inputs, dedupe_media_attachment_inputs,
    media_shortcode as cms_media_shortcode, promote_attachment_input, remove_attachment_input,
};
use effect_cms::authoring::{
    AuthoringTranslationPatchOptions, AuthoringTranslationSignals, TranslationSignalValue,
    authoring_translation_failure_patch, authoring_translation_status_patch,
    authoring_translation_unavailable_patch, parse_authoring_translation_fields_json,
};
use effect_cms::commands::{InputBytes, SubmitActionVM};
use effect_cms::content::{
    content_format_from_stored_fields, content_storage_columns_for_format,
    resolve_content_asset_url, sanitize_html, slugify, source_content_from_stored_fields,
};
use effect_cms::definitions::{
    DefinitionRegistry, RESOURCE_ACTION_TRANSLATE, ResourceAction, ResourceFilterDefinition,
    ResourceFilterKey, ResourceFilterMode, ResourceViewMode, new_resource_relation_descriptor,
};
use effect_cms::forms::{decide_mode, filter_submit_actions};
use effect_cms::localization::{
    DescriptionJsonPolicy, LocalizedFieldValues, LocalizedTextDraft,
    collect_localized_content_drafts_from_values, collect_localized_text_drafts_from_values,
    localized_text_drafts_from_description_json, serialize_localized_text_draft_descriptions,
};
use effect_cms::media::contentmedia::{
    content_media_items_from_attachment_items, content_video_from_attachment_items,
};
use effect_cms::queries::{
    FilterToggleURLOptions, QueryValues, SearchTokenOptions, append_encoded_query,
    parse_relation_selection as eff_parse_relation_selection, resource_filter_toggle_url,
    search_tokens_with_options,
};
use effect_cms::seo::{
    Hreflang, ItemListEntry, MetaTag, SEOProps, SchemaObjectJSONLDInput, SitemapWriteError,
    StructuredVideo, collection_list_json_ld_blocks, collection_page_json_ld,
    definition_sitemap_index, item_list_json_ld, normalize_sitemap_lastmod, schema_object_json_ld,
    schema_object_json_ld_from_map, seo_head, seo_indexable, video_object_json_ld,
    write_sitemap_index,
};
use effect_cms::temporal::{
    BackgroundContext, DATE_TIME_VALIDATION_VALID, TemporalInstant, TemporalZone,
    breakdown_duration, format_date, format_date_iso, format_date_time, format_duration,
    format_localized_date_short_ctx, format_localized_date_time_ctx,
    normalize_date_time_form_values, normalize_duration_value, parse_display_date_time,
    parse_duration_minutes, temporal_status_at,
};
use effect_cms::validation::{BuiltinContractError, validate_builtin_contract_serialized};
use effect_server::Request;
use std::collections::BTreeMap;
use std::num::NonZeroUsize;

// ---------------------------------------------------------------------------
// 1. Content, Shortcodes, Assets, Slugify
// ---------------------------------------------------------------------------

pub fn cms_sanitize_html(cms: &CmsState, raw: &str) -> BridgeResult<String> {
    cms.require_enabled()?;
    Ok(sanitize_html(raw))
}

pub fn cms_storage_columns_for_format(
    cms: &CmsState,
    fmt: &str,
    body: &str,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let cols = content_storage_columns_for_format(body, fmt);
    build_json_string(|w| {
        w.begin_object()?;
        w.property("content_markdown")?;
        if let Some(md) = cols.markdown.as_deref() {
            w.string(md)?;
        } else {
            w.null()?;
        }
        w.property("content_org")?;
        if let Some(org) = cols.org.as_deref() {
            w.string(org)?;
        } else {
            w.null()?;
        }
        json_bool_field(w, "suppress_rendered_html", cols.suppress_rendered_html)?;
        w.end_object()
    })
}

pub fn cms_source_from_stored_fields(
    cms: &CmsState,
    md: &str,
    org: &str,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let md_opt = (!md.is_empty()).then_some(md);
    let org_opt = (!org.is_empty()).then_some(org);
    let format = content_format_from_stored_fields(md_opt, org_opt);
    let source = source_content_from_stored_fields(md_opt, org_opt);
    build_json_string(|w| {
        w.begin_object()?;
        json_str_field(w, "format", &format)?;
        json_str_field(w, "source", &source)?;
        w.end_object()
    })
}

pub fn cms_resolve_asset_url(cms: &CmsState, base: &str, path: &str) -> BridgeResult<String> {
    cms.require_enabled()?;
    Ok(resolve_content_asset_url(base, path))
}

pub fn cms_slugify(cms: &CmsState, title: &str, max_chars: usize) -> BridgeResult<String> {
    cms.require_enabled()?;
    let limit = NonZeroUsize::new(max_chars)
        .ok_or((MandrillStatus::InvalidArg, "slugify max_chars must be >= 1"))?;
    slugify(title, limit).map_err(|_| (MandrillStatus::InvalidArg, "slug exceeds max_chars"))
}

// ---------------------------------------------------------------------------
// 2. Attachments & `media::contentmedia`
// ---------------------------------------------------------------------------

pub fn cms_normalize_attachments(
    cms: &CmsState,
    inputs_json: &str,
    action: &str,
    asset_id: &str,
    role: &str,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let parsed = parse_json_value(inputs_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid attachments JSON"))?;
    let arr = j_as_arr(&parsed)
        .ok_or((MandrillStatus::InvalidArg, "attachments inputs must be array"))?;
    let inputs: Vec<MediaAttachmentInput> = arr
        .iter()
        .filter_map(j_as_obj)
        .map(|m| MediaAttachmentInput {
            asset_id: InputBytes::from(j_str_or_ref(m, "asset_id", "")),
            role: InputBytes::from(j_str_or_ref(m, "role", "")),
            title_override: InputBytes::from(j_str_or_ref(m, "title_override", "")),
            caption: InputBytes::from(j_str_or_ref(m, "caption", "")),
            alt_override: InputBytes::from(j_str_or_ref(m, "alt_override", "")),
        })
        .collect();
    let role_opts = MediaAttachmentRoleOptions {
        hero_role: if role.trim().is_empty() {
            "hero".to_owned()
        } else {
            role.trim().to_owned()
        },
        gallery_role: "gallery".to_owned(),
        normalize_role: None,
    };
    let result = match action.trim() {
        "dedupe" => dedupe_media_attachment_inputs(&inputs, None),
        "attach" => {
            let ids = [InputBytes::from(asset_id)];
            attach_asset_ids_to_attachment_inputs(&inputs, &ids, role, &role_opts)
        }
        "promote" => promote_attachment_input(&inputs, asset_id, &role_opts),
        "remove" => remove_attachment_input(&inputs, asset_id, None),
        _ => return Err((MandrillStatus::InvalidArg, "unknown attachment action")),
    };
    build_json_string(|w| {
        w.begin_array()?;
        for a in &result {
            w.begin_object()?;
            json_str_field(w, "asset_id", a.asset_id.to_str().unwrap_or(""))?;
            json_str_field(w, "role", a.role.to_str().unwrap_or(""))?;
            json_str_field(w, "title_override", a.title_override.to_str().unwrap_or(""))?;
            json_str_field(w, "caption", a.caption.to_str().unwrap_or(""))?;
            json_str_field(w, "alt_override", a.alt_override.to_str().unwrap_or(""))?;
            w.end_object()?;
        }
        w.end_array()
    })
}

pub fn cms_build_media_shortcode(
    cms: &CmsState,
    asset_id: &str,
    role: &str,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    if asset_id.trim().is_empty() {
        return Err((MandrillStatus::InvalidArg, "asset_id must not be empty"));
    }
    let sc = cms_media_shortcode(asset_id, role);
    Ok(sc.to_str().unwrap_or("").to_owned())
}

pub fn cms_content_media_from_attachments(
    cms: &CmsState,
    att_json: &str,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let parsed = parse_json_value(att_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid attachments JSON"))?;
    let arr = j_as_arr(&parsed)
        .ok_or((MandrillStatus::InvalidArg, "attachments must be JSON array"))?;
    let form_items: Vec<MediaAttachmentFormItem> = arr
        .iter()
        .filter_map(j_as_obj)
        .map(|m| {
            let ct = j_str_or_ref(m, "content_type", "");
            let inferred_kind = j_str(m, "kind").map_or_else(
                || {
                    if ct.starts_with("video/") {
                        "video".to_owned()
                    } else if ct.starts_with("application/") {
                        "document".to_owned()
                    } else {
                        "image".to_owned()
                    }
                },
                ToOwned::to_owned,
            );
            MediaAttachmentFormItem {
                asset_id: InputBytes::from(j_str_or_ref(m, "asset_id", "")),
                role: InputBytes::from(j_str_or_ref(m, "role", "")),
                kind: inferred_kind,
                title: InputBytes::from(j_str_or_ref(m, "title", "")),
                description: InputBytes::from(j_str_or_ref(m, "description", "")),
                url: InputBytes::from(j_str_or_ref(m, "url", "")),
                thumbnail_url: InputBytes::from(j_str_or_ref(m, "thumbnail_url", "")),
                alt: InputBytes::from(j_str_or_ref(m, "alt", "")),
                ..Default::default()
            }
        })
        .collect();

    let media_items = content_media_items_from_attachment_items(&form_items);
    let (hero_img, video) = content_video_from_attachment_items(&form_items);

    build_json_string(|w| {
        w.begin_object()?;
        json_str_field(w, "hero_image", hero_img.to_str().unwrap_or(""))?;
        w.property("items")?;
        w.begin_array()?;
        for it in &media_items {
            w.begin_object()?;
            json_str_field(w, "id", it.id.to_str().unwrap_or(""))?;
            json_str_field(w, "role", &it.role)?;
            json_str_field(w, "type", &it.kind)?;
            json_str_field(w, "url", it.url.to_str().unwrap_or(""))?;
            json_str_field(w, "thumbnail", it.thumbnail.to_str().unwrap_or(""))?;
            json_str_field(w, "title", it.title.to_str().unwrap_or(""))?;
            w.end_object()?;
        }
        w.end_array()?;
        w.property("video")?;
        if let Some(v) = video.as_ref() {
            w.begin_object()?;
            json_str_field(w, "id", v.id.to_str().unwrap_or(""))?;
            json_str_field(w, "title", v.title.to_str().unwrap_or(""))?;
            json_str_field(w, "url", v.url.to_str().unwrap_or(""))?;
            json_str_field(w, "thumbnail", v.metadata.thumbnail.to_str().unwrap_or(""))?;
            w.end_object()?;
        } else {
            w.null()?;
        }
        w.end_object()
    })
}

// ---------------------------------------------------------------------------
// 3. Localization & Authoring
// ---------------------------------------------------------------------------

pub fn cms_collect_localized_drafts(
    cms: &CmsState,
    form_json: &str,
    locales_csv: &str,
    field_prefix: &str,
    is_content: bool,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let parsed = parse_json_value(form_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid localized form JSON"))?;
    let map = j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "form JSON must be object"))?;
    let mut raw_values: BTreeMap<InputBytes, Vec<InputBytes>> = BTreeMap::new();
    j_for_each_entry(map, |k, v| {
        if let JsonValue::String(s) = v {
            let _ = raw_values.insert(InputBytes::from(k), vec![InputBytes::from(s.as_str())]);
        }
    });
    let values = LocalizedFieldValues::from_decoded(raw_values);
    let locales = split_csv_owned(locales_csv);
    if is_content {
        let drafts =
            collect_localized_content_drafts_from_values(Some(&values), &locales, None, None);
        build_json_string(|w| {
            w.begin_array()?;
            for d in &drafts {
                w.begin_object()?;
                json_str_field(w, "language", &d.lang)?;
                json_str_field(w, "description", d.description.to_str().unwrap_or(""))?;
                json_str_field(w, "content", d.content.to_str().unwrap_or(""))?;
                json_str_field(w, "format", d.content_format.to_str().unwrap_or(""))?;
                w.end_object()?;
            }
            w.end_array()
        })
    } else {
        let drafts =
            collect_localized_text_drafts_from_values(Some(&values), &locales, field_prefix, None);
        build_json_string(|w| {
            w.begin_array()?;
            for d in &drafts {
                w.begin_object()?;
                json_str_field(w, "language", &d.lang)?;
                json_str_field(w, "value", d.description.to_str().unwrap_or(""))?;
                w.end_object()?;
            }
            w.end_array()
        })
    }
}

pub fn cms_serialize_localized_descriptions(
    cms: &CmsState,
    drafts_json: &str,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let parsed = parse_json_value(drafts_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid localized drafts JSON"))?;
    let arr = j_as_arr(&parsed).ok_or((MandrillStatus::InvalidArg, "drafts must be array"))?;
    let drafts: Vec<LocalizedTextDraft> = arr
        .iter()
        .filter_map(j_as_obj)
        .map(|m| LocalizedTextDraft {
            lang: j_str_or(m, "language", j_str_or_ref(m, "lang", "")),
            description: InputBytes::from(j_str_or_ref(
                m,
                "value",
                j_str_or_ref(m, "description", ""),
            )),
            required: j_bool(m, "required").unwrap_or(false),
        })
        .collect();
    Ok(serialize_localized_text_draft_descriptions(&drafts, None))
}

pub fn cms_parse_localized_descriptions(
    cms: &CmsState,
    locales_csv: &str,
    raw_json: &str,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let locales = split_csv_owned(locales_csv);
    let policy = DescriptionJsonPolicy {
        max_nesting_depth: NonZeroUsize::MIN.saturating_add(15),
    };
    let drafts = localized_text_drafts_from_description_json(&locales, raw_json, None, policy)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid localized description JSON"))?;
    build_json_string(|w| {
        w.begin_array()?;
        for d in &drafts {
            w.begin_object()?;
            json_str_field(w, "language", &d.lang)?;
            json_str_field(w, "value", d.description.to_str().unwrap_or(""))?;
            w.end_object()?;
        }
        w.end_array()
    })
}

pub fn cms_parse_authoring_fields_json(cms: &CmsState, raw: &str) -> BridgeResult<String> {
    cms.require_enabled()?;
    let fields = parse_authoring_translation_fields_json(raw)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid authoring translation JSON"))?;
    build_json_string(|w| {
        w.begin_object()?;
        for (k, v) in &fields {
            json_str_field(w, k.to_str().unwrap_or(""), v.to_str().unwrap_or(""))?;
        }
        w.end_object()
    })
}

pub fn cms_build_authoring_sse_patch(
    rt: &MandrillRuntimeInner,
    payload_json: &str,
) -> BridgeResult<String> {
    rt.cms.require_enabled()?;
    let parsed = parse_json_value(payload_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid authoring SSE payload JSON"))?;
    let obj =
        j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "SSE payload must be object"))?;
    let mode = j_str_or_ref(obj, "mode", "status");
    let status_text = j_str_or_ref(obj, "status_text", "");
    let signals = AuthoringTranslationSignals {
        widget_key: j_str_or(obj, "widget_key", "content"),
        translation_available: j_str_or(
            obj,
            "translation_available_signal",
            "translationAvailable",
        ),
        translating: j_str_or(obj, "translating_signal", "translating"),
        status_text: j_str_or(obj, "status_text_signal", "translationStatus"),
    };
    let mut patch = match mode {
        "unavailable" => authoring_translation_unavailable_patch(&signals, status_text),
        "failure" => {
            let opts = AuthoringTranslationPatchOptions {
                signals,
                failed_status_text: status_text.to_owned(),
                submit_error_open_signal: j_str_or(
                    obj,
                    "submit_error_open_signal",
                    "submitErrorOpen",
                ),
                submit_error_text_signal: j_str_or(
                    obj,
                    "submit_error_text_signal",
                    "submitErrorText",
                ),
                ..Default::default()
            };
            authoring_translation_failure_patch(&opts)
        }
        _ => authoring_translation_status_patch(&signals, status_text),
    };
    if let Some(extra) = obj.get("translated_signals").and_then(j_as_obj) {
        j_for_each_entry(extra, |k, v| match v {
            JsonValue::String(s) => {
                let _ = patch.insert(k.to_owned(), TranslationSignalValue::Text(s.clone()));
            }
            JsonValue::Bool(b) => {
                let _ = patch.insert(k.to_owned(), TranslationSignalValue::Bool(*b));
            }
            JsonValue::Null
            | JsonValue::Number(_)
            | JsonValue::Array(_)
            | JsonValue::Object(_) => {}
        });
    }
    let raw_signals = build_json_string(|w| {
        w.begin_object()?;
        for (k, v) in &patch {
            match v {
                TranslationSignalValue::Bool(b) => json_bool_field(w, k, *b)?,
                TranslationSignalValue::Text(s) => json_str_field(w, k, s)?,
            }
        }
        w.end_object()
    })?;
    let sse_buf = HtmlState::datastar_patch_signals(rt, raw_signals.as_bytes())?;
    String::from_utf8(sse_buf)
        .map_err(|_| (MandrillStatus::InternalDefect, "datastar SSE non-UTF-8"))
}

// ---------------------------------------------------------------------------
// 4. Queries, Filters, Relations, Validation Contracts & Actions
// ---------------------------------------------------------------------------

pub fn cms_tokenize_search(
    cms: &CmsState,
    query: &str,
    max_tokens: usize,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let opts = SearchTokenOptions {
        max_tokens: NonZeroUsize::new(max_tokens),
    };
    let Ok(tokens) = search_tokens_with_options(query, &opts) else {
        let max_i64 = i64::try_from(max_tokens).unwrap_or(i64::MAX);
        cms.env.otel_emit_borrowed(
            LogLevel::Warn,
            "effect_cms::queries",
            "cms.query.limit_exceeded",
            &[("max_tokens", SinkFieldValue::I64(max_i64))],
        );
        return Err((MandrillStatus::InvalidArg, "search query exceeded max_tokens"));
    };
    let token_count = i64::try_from(tokens.len()).unwrap_or(i64::MAX);
    cms.env.otel_emit_borrowed(
        LogLevel::Debug,
        "effect_cms::queries",
        "cms.query.tokenized",
        &[("tokens", SinkFieldValue::I64(token_count))],
    );
    build_json_string(|w| {
        w.begin_array()?;
        for t in &tokens {
            w.string(t)?;
        }
        w.end_array()
    })
}

/// Parameters for `cms_filter_toggle_url`.
pub struct FilterToggleArgs<'a> {
    pub current_url: &'a str,
    pub filter_key: &'a str,
    pub filter_param: &'a str,
    pub filter_mode: &'a str,
    pub value: &'a str,
    pub reset_page: bool,
}

pub fn cms_filter_toggle_url(cms: &CmsState, args: &FilterToggleArgs<'_>) -> BridgeResult<String> {
    let FilterToggleArgs {
        current_url,
        filter_key,
        filter_param,
        filter_mode,
        value,
        reset_page,
    } = *args;
    cms.require_enabled()?;
    let req = synthetic_request(current_url)?;
    let opts = FilterToggleURLOptions {
        request: Some(&req),
        base_path: String::new(),
        definition: ResourceFilterDefinition {
            key: ResourceFilterKey::new(filter_key),
            param: filter_param.to_owned(),
            mode: ResourceFilterMode::new(filter_mode),
            ..Default::default()
        },
        value: InputBytes::from(value),
        reset_page,
        sort_values: false,
        max_filter_values: None,
        max_query_segments: None,
    };
    resource_filter_toggle_url(&opts)
        .map_err(|_| (MandrillStatus::InvalidArg, "filter_toggle_url failed"))
}

pub fn cms_parse_relation_selection(
    cms: &CmsState,
    kind: &str,
    relation_name: &str,
    raw_token: &str,
) -> BridgeResult<String> {
    let rec = cms.lookup_resource(kind)?;
    let rel_def = rec
        .definition
        .relations
        .iter()
        .find(|r| r.name.trim() == relation_name.trim())
        .ok_or((MandrillStatus::NotFound, "unknown CMS relation name"))?;
    let desc = new_resource_relation_descriptor(rec.definition.kind.clone(), rel_def.clone())
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid relation descriptor"))?;
    let sel = eff_parse_relation_selection(&desc, raw_token)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid relation selection token"))?;
    let tag = sel.tag();
    let identity = sel.identity();
    let keys = sel.keys();
    build_json_string(|w| {
        w.begin_object()?;
        json_str_field(w, "target", sel.target().as_str())?;
        json_str_field(w, "tag", &tag)?;
        json_str_field(w, "identity", &identity)?;
        w.property("keys")?;
        w.begin_array()?;
        for k in &keys {
            w.begin_object()?;
            json_str_field(w, "field", k.field().as_str())?;
            json_str_field(
                w,
                "value",
                k.string_value()
                    .and_then(|b| core::str::from_utf8(b).ok())
                    .unwrap_or(""),
            )?;
            w.end_object()?;
        }
        w.end_array()?;
        w.end_object()
    })
}

pub fn cms_validate_builtin_contract(
    cms: &CmsState,
    selector: &str,
    payload_json: &str,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let bytes = NonZeroUsize::new(payload_json.len().max(1024))
        .ok_or((MandrillStatus::InvalidArg, "invalid byte limit"))?;
    let nodes = NonZeroUsize::new(payload_json.len().saturating_add(1024))
        .ok_or((MandrillStatus::InvalidArg, "invalid node limit"))?;
    let policy = SchemaPolicy {
        parse: ParsePolicy {
            limits: ParseLimits {
                bytes,
                depth: NonZeroUsize::MIN.saturating_add(31),
                nodes,
                collection: NonZeroUsize::MIN.saturating_add(1023),
                issues: NonZeroUsize::MIN.saturating_add(63),
            },
            errors: SchemaErrorMode::Accumulate,
            unknown_fields: UnknownFields::Ignore,
            duplicate_fields: DuplicateFields::Reject,
        },
        json_depth: NonZeroUsize::MIN.saturating_add(31),
        string_length: bytes,
        integer_digits: NonZeroUsize::MIN.saturating_add(63),
        pattern_steps: NonZeroUsize::MIN.saturating_add(4095),
    };
    match validate_builtin_contract_serialized(selector, payload_json, policy) {
        Ok(()) => build_json_string(|w| {
            w.begin_object()?;
            json_str_field(w, "selector", selector)?;
            json_bool_field(w, "valid", true)?;
            w.property("issues")?;
            w.begin_array()?;
            w.end_array()?;
            w.end_object()
        }),
        Err(BuiltinContractError::UnknownSelector(_)) => Err((
            MandrillStatus::NotFound,
            "unknown builtin contract selector",
        )),
        Err(BuiltinContractError::Unavailable { .. }) => Err((
            MandrillStatus::InternalDefect,
            "builtin contract unavailable",
        )),
        Err(BuiltinContractError::Invalid { error, .. }) => build_json_string(|w| {
            w.begin_object()?;
            json_str_field(w, "selector", selector)?;
            json_bool_field(w, "valid", false)?;
            w.property("issues")?;
            w.begin_array()?;
            for iss in error.issues() {
                w.begin_object()?;
                json_str_field(w, "path", &iss.path)?;
                json_str_field(w, "code", iss.code.as_str())?;
                json_str_field(w, "message", &iss.message)?;
                w.end_object()?;
            }
            w.end_array()?;
            w.end_object()
        }),
    }
}

pub fn cms_resolve_actions(
    cms: &CmsState,
    kind: &str,
    mode: &str,
    locale: &str,
) -> BridgeResult<String> {
    let rec = cms.lookup_resource(kind)?;
    let decision = decide_mode(&ResourceViewMode::new(mode));
    let mut actions: Vec<ResourceAction> = rec.definition.actions.to_vec();
    let has_localized = !rec.definition.widgets.is_empty()
        || rec.definition.form.sections.with(|secs| {
            secs.iter().any(|s| {
                s.fields
                    .with(|flds| flds.iter().any(|f| f.kind.as_str() == "localized"))
            })
        });
    if has_localized
        && !actions
            .iter()
            .any(|a| a.as_str() == RESOURCE_ACTION_TRANSLATE)
    {
        actions.push(ResourceAction::new(RESOURCE_ACTION_TRANSLATE));
    }
    let vms: Vec<SubmitActionVM> = actions
        .into_iter()
        .map(|a| {
            let mut key = StackFmt::<64>::new();
            let _ = memory_write! { into: key, format: format_args!("common.{}", a.as_str()), };
            SubmitActionVM {
                action: a,
                label: cms.translate(locale, key.as_str()),
            }
        })
        .collect();
    let filtered = filter_submit_actions(vms, &decision.mode);
    build_json_string(|w| {
        w.begin_array()?;
        for a in &filtered {
            w.begin_object()?;
            json_str_field(w, "action", a.action.as_str())?;
            json_str_field(w, "label", &a.label)?;
            w.end_object()?;
        }
        w.end_array()
    })
}

// ---------------------------------------------------------------------------
// 5. Temporal (`effect_cms::temporal`)
// ---------------------------------------------------------------------------

pub fn cms_validate_timezone(cms: &CmsState, tz: &str) -> BridgeResult<String> {
    cms.require_enabled()?;
    let Some(zone) = TemporalZone::iana(tz.trim()) else {
        cms.env.otel_emit_borrowed(
            LogLevel::Warn,
            "effect_cms::temporal",
            "cms.temporal.invalid_timezone",
            &[("tz", SinkFieldValue::Str(tz.trim()))],
        );
        return Err((MandrillStatus::InvalidArg, "invalid IANA timezone"));
    };
    Ok(zone.name().to_owned())
}

pub fn cms_normalize_datetime(
    cms: &CmsState,
    dt: &str,
    tz: &str,
) -> BridgeResult<(String, String)> {
    cms.require_enabled()?;
    let (utc, canon_tz, code) = normalize_date_time_form_values(dt, tz);
    if code == DATE_TIME_VALIDATION_VALID {
        Ok((utc, canon_tz))
    } else {
        Err((MandrillStatus::InvalidArg, "invalid datetime or timezone"))
    }
}

pub fn cms_format_unix_timestamp(
    cms: &CmsState,
    unix_secs: i64,
    tz: &str,
    include_time: bool,
    iso_date: bool,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let zone = TemporalZone::iana(tz.trim())
        .ok_or((MandrillStatus::InvalidArg, "invalid IANA timezone"))?;
    let text = if iso_date {
        format_date_iso(unix_secs, &zone)
    } else if include_time {
        format_date_time(unix_secs, &zone)
    } else {
        format_date(unix_secs, &zone)
    };
    Ok(text)
}

pub fn cms_format_localized_datetime(cms: &CmsState, dt: &str, tz: &str) -> BridgeResult<String> {
    cms.require_enabled()?;
    let _ = TemporalZone::iana(tz.trim())
        .ok_or((MandrillStatus::InvalidArg, "invalid IANA timezone"))?;
    Ok(format_localized_date_time_ctx(&BackgroundContext, dt, tz))
}

pub fn cms_format_localized_date_short(
    cms: &CmsState,
    dt: &str,
    tz: &str,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let _ = TemporalZone::iana(tz.trim())
        .ok_or((MandrillStatus::InvalidArg, "invalid IANA timezone"))?;
    Ok(format_localized_date_short_ctx(&BackgroundContext, dt, tz))
}

pub fn cms_normalize_duration(cms: &CmsState, raw: &str) -> BridgeResult<String> {
    cms.require_enabled()?;
    let canonical = normalize_duration_value(raw)
        .ok_or((MandrillStatus::InvalidArg, "invalid duration expression"))?;
    let minutes = parse_duration_minutes(raw)
        .ok_or((MandrillStatus::InvalidArg, "invalid duration expression"))?;
    let parts = breakdown_duration(minutes);
    let formatted = format_duration(&BackgroundContext, &canonical);
    build_json_string(|w| {
        w.begin_object()?;
        json_str_field(w, "canonical", &canonical)?;
        json_i64_field(w, "minutes", minutes)?;
        json_i64_field(w, "weeks", parts.weeks)?;
        json_i64_field(w, "days", parts.days)?;
        json_i64_field(w, "hours", parts.hours)?;
        json_i64_field(w, "remainder_minutes", parts.minutes)?;
        json_str_field(w, "formatted", &formatted)?;
        w.end_object()
    })
}

pub fn cms_temporal_status(
    cms: &CmsState,
    start_rfc3339: &str,
    tz_or_dur: &str,
    now_unix_secs: i64,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let start_trimmed = start_rfc3339.trim();
    if start_trimmed.is_empty() {
        return Ok("unscheduled".to_owned());
    }
    let param = tz_or_dur.trim();
    if param.is_empty() || TemporalZone::iana(param).is_some() {
        let millis = now_unix_secs
            .checked_mul(1000)
            .ok_or((MandrillStatus::InvalidArg, "now_unix_secs overflow"))?;
        let now = TemporalInstant::from_utc_millis(millis, TemporalZone::utc())
            .ok_or((MandrillStatus::InvalidArg, "invalid now_unix_secs"))?;
        let status = temporal_status_at(start_trimmed, param, &now)
            .ok_or((MandrillStatus::InvalidArg, "unparseable start datetime"))?;
        return Ok(status.to_owned());
    }
    let dur_mins = parse_duration_minutes(param)
        .filter(|&m| m > 0)
        .ok_or((
            MandrillStatus::InvalidArg,
            "invalid IANA timezone or duration expression",
        ))?;
    let start_parsed = parse_display_date_time(start_trimmed)
        .ok_or((MandrillStatus::InvalidArg, "unparseable start datetime"))?;
    let start_secs = start_parsed.value.instant().timestamp();
    let dur_secs = dur_mins
        .checked_mul(60)
        .ok_or((MandrillStatus::InvalidArg, "duration overflow"))?;
    let end_secs = start_secs
        .checked_add(dur_secs)
        .ok_or((MandrillStatus::InvalidArg, "temporal interval end overflow"))?;
    let status = if now_unix_secs < start_secs {
        "upcoming"
    } else if now_unix_secs < end_secs {
        "active"
    } else {
        "ended"
    };
    Ok(status.to_owned())
}

// ---------------------------------------------------------------------------
// 6. SEO, Schema.org JSON-LD & Sitemap XML (`effect_cms::seo` + `effect_html`)
// ---------------------------------------------------------------------------

/// Build an RFC 3986 percent-encoded canonical URL from `origin`, `path`, and borrowed query pairs.
///
/// # Safety
/// Every `MandrillHeaderPair` in `query_pairs` must contain valid UTF-8 byte slices.
pub unsafe fn cms_build_canonical_url(
    cms: &CmsState,
    origin: &str,
    path: &str,
    query_pairs: &[MandrillHeaderPair],
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let base = join_origin_path(origin, path);
    if query_pairs.is_empty() {
        return Ok(base);
    }
    let mut qv: QueryValues = BTreeMap::new();
    for pair in query_pairs {
        // SAFETY: caller guarantees valid slices in each pair.
        let k = unsafe { read_utf8(pair.name.data, pair.name.length) }
            .map_err(|st| (st, "invalid pair key"))?;
        // SAFETY: caller guarantees valid slices in each pair.
        let v = unsafe { read_utf8(pair.value.data, pair.value.length) }
            .map_err(|st| (st, "invalid pair value"))?;
        qv.entry(InputBytes::from(k))
            .or_default()
            .push(InputBytes::from(v));
    }
    Ok(append_encoded_query(&base, &qv))
}

fn join_origin_locale_suffix(origin: &str, locale: &str, suffix: &str) -> String {
    let o = origin.trim().trim_end_matches('/');
    let mut out = String::with_capacity(o.len() + 1 + locale.len() + suffix.len());
    let _ = memory_write! { into: out, format: format_args!("{o}/{locale}{suffix}"), };
    out
}

pub fn cms_render_seo_head(
    cms: &CmsState,
    title: &str,
    description: &str,
    origin: &str,
    locales_csv: &str,
    default_locale: &str,
    path_suffix: &str,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let suffix_buf;
    let suffix = if path_suffix.is_empty() || path_suffix.starts_with('/') {
        path_suffix
    } else {
        let mut s = String::with_capacity(1 + path_suffix.len());
        let _ = memory_write! { into: s, format: format_args!("/{path_suffix}"), };
        suffix_buf = s;
        suffix_buf.as_str()
    };
    let canonical = join_origin_path(origin, suffix);
    let mut hreflangs: Vec<Hreflang> = Vec::new();
    for loc in split_csv_iter(locales_csv) {
        hreflangs.push(Hreflang {
            lang: loc.to_owned(),
            url: join_origin_locale_suffix(origin, loc, suffix),
        });
    }
    let def_loc = default_locale.trim();
    if !def_loc.is_empty() {
        hreflangs.push(Hreflang {
            lang: "x-default".to_owned(),
            url: join_origin_locale_suffix(origin, def_loc, suffix),
        });
    }
    let props = SEOProps {
        title: title.to_owned(),
        description: description.to_owned(),
        url: canonical,
        hreflangs,
        ..Default::default()
    };
    effect_cms::render_html_to_string(&seo_head(&props))
        .map_err(|_| (MandrillStatus::InternalDefect, "SEO head render failed"))
}

pub fn cms_render_seo_head_full(cms: &CmsState, props_json: &str) -> BridgeResult<String> {
    cms.require_enabled()?;
    let parsed = parse_json_value(props_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid SEOProps JSON"))?;
    let m = j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "SEOProps must be object"))?;
    let parse_str_arr = |key: &str| -> Vec<String> {
        m.get(key).and_then(j_as_arr).map_or_default(|a| {
            a.iter()
                .filter_map(|v| v.as_str().map(ToOwned::to_owned))
                .collect()
        })
    };
    let parse_meta_arr = |key: &str| -> Vec<MetaTag> {
        m.get(key).and_then(j_as_arr).map_or_default(|a| {
            a.iter()
                .filter_map(j_as_obj)
                .map(|t| MetaTag {
                    name: j_str_or(t, "name", ""),
                    property: j_str_or(t, "property", ""),
                    content: j_str_or(t, "content", ""),
                })
                .collect()
        })
    };
    let hreflangs = m.get("hreflangs").and_then(j_as_arr).map_or_default(|a| {
        a.iter()
            .filter_map(j_as_obj)
            .map(|h| Hreflang {
                lang: j_str_or(h, "lang", ""),
                url: j_str_or(h, "url", ""),
            })
            .collect()
    });
    let props = SEOProps {
        title: j_str_or(m, "title", ""),
        description: j_str_or(m, "description", ""),
        url: j_str_or(m, "url", ""),
        image: j_str_or(m, "image", ""),
        page_type: j_str_or(m, "page_type", ""),
        locale: j_str_or(m, "locale", ""),
        site_name: j_str_or(m, "site_name", ""),
        robots: j_str_or(m, "robots", ""),
        keywords: parse_str_arr("keywords"),
        twitter_card: j_str_or(m, "twitter_card", ""),
        jsonld_blocks: parse_str_arr("jsonld_blocks"),
        hreflangs,
        extra_meta: parse_meta_arr("extra_meta"),
        open_graph_meta: parse_meta_arr("open_graph_meta"),
        twitter_meta: parse_meta_arr("twitter_meta"),
    };
    effect_cms::render_html_to_string(&seo_head(&props))
        .map_err(|_| (MandrillStatus::InternalDefect, "SEO head full render failed"))
}

pub fn cms_build_json_ld(cms: &CmsState, kind: &str, payload_json: &str) -> BridgeResult<String> {
    cms.require_enabled()?;
    let parsed = parse_json_value(payload_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid JSON-LD payload"))?;
    let trimmed_kind = kind.trim();
    if trimmed_kind == "object" {
        let JsonValue::Object(mut props) = parsed else {
            return Err((MandrillStatus::InvalidArg, "JSON-LD payload must be object"));
        };
        let schema_type = props
            .remove("schema_type")
            .and_then(|v| v.as_str().map(ToOwned::to_owned))
            .unwrap_or_else(|| "Thing".to_owned());
        return Ok(schema_object_json_ld(SchemaObjectJSONLDInput {
            schema_type,
            props,
            video: None,
            trim_string: false,
        }));
    }
    let m =
        j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "JSON-LD payload must be object"))?;
    let parse_entries = |obj: &JsonValue| -> Vec<ItemListEntry> {
        obj.get("entries").and_then(j_as_arr).map_or_default(|a| {
            a.iter()
                .filter_map(j_as_obj)
                .map(|e| ItemListEntry {
                    position: j_i64(e, "position").unwrap_or(0),
                    url: j_str_or(e, "url", ""),
                    name: j_str_or(e, "name", ""),
                })
                .collect()
        })
    };
    match trimmed_kind {
        "collection" => Ok(collection_page_json_ld(
            j_str_or_ref(m, "name", ""),
            j_str_or_ref(m, "description", ""),
            j_str_or_ref(m, "url", ""),
            j_i64(m, "count").unwrap_or(0),
        )),
        "item_list" => Ok(item_list_json_ld(
            j_str_or_ref(m, "name", ""),
            j_str_or_ref(m, "url", ""),
            &parse_entries(m),
        )),
        "collection_blocks" => {
            let blocks = collection_list_json_ld_blocks(
                j_str_or_ref(m, "name", ""),
                j_str_or_ref(m, "description", ""),
                j_str_or_ref(m, "url", ""),
                j_i64(m, "count").unwrap_or(0),
                &parse_entries(m),
            );
            build_json_string(|w| {
                w.begin_array()?;
                for b in &blocks {
                    w.string(b)?;
                }
                w.end_array()
            })
        }
        "video" => {
            let sv = StructuredVideo {
                title: j_str_or(m, "title", ""),
                description: j_str_or(m, "description", ""),
                url: j_str_or(m, "url", ""),
                thumbnail_url: j_str_or(m, "thumbnail_url", ""),
                published_at: j_str_or(m, "published_at", ""),
                duration_seconds: j_i64(m, "duration_seconds").unwrap_or(0),
                width: j_i64(m, "width").unwrap_or(0),
                height: j_i64(m, "height").unwrap_or(0),
            };
            let mut video_map = video_object_json_ld(Some(&sv))
                .ok_or((MandrillStatus::InvalidArg, "video JSON-LD requires url"))?;
            Ok(schema_object_json_ld_from_map(&mut video_map, None))
        }
        _ => Err((MandrillStatus::InvalidArg, "unknown JSON-LD kind")),
    }
}

pub fn cms_filtered_list_seo(
    cms: &CmsState,
    kind: &str,
    payload_json: &str,
) -> BridgeResult<String> {
    let rec = cms.lookup_resource(kind)?;
    let parsed = parse_json_value(payload_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid filtered-list SEO payload"))?;
    let m = j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "payload must be object"))?;
    let origin = j_str_or_ref(m, "origin", "");
    let path = j_str_or_ref(m, "path", "");
    let has_filters = j_bool(m, "has_filters").unwrap_or(false);
    let base_indexable = seo_indexable(&rec.definition, &ResourceViewMode::new("list"));
    let indexable = if has_filters {
        rec.definition.seo.indexable_filtered_list
    } else {
        base_indexable
    };
    let robots = if indexable {
        "index,follow"
    } else {
        "noindex,follow"
    };
    let canonical = join_origin_path(origin, path);
    build_json_string(|w| {
        w.begin_object()?;
        json_str_field(w, "robots", robots)?;
        json_str_field(w, "canonical_url", &canonical)?;
        json_bool_field(w, "indexable", indexable)?;
        w.end_object()
    })
}

const fn xml_entity(byte: u8) -> Option<&'static [u8]> {
    match byte {
        b'&' => Some(b"&amp;"),
        b'<' => Some(b"&lt;"),
        b'>' => Some(b"&gt;"),
        b'"' => Some(b"&quot;"),
        b'\'' => Some(b"&#39;"),
        _ => None,
    }
}

fn xml_write_bytes(buf: &mut Buffer<'static>, bytes: &[u8]) -> BridgeResult<()> {
    buf.extend_from_slice(bytes).map_err(|_| {
        (
            MandrillStatus::MemoryUnderbudget,
            "REGION_CMS XML buffer exceeded",
        )
    })
}

fn xml_write_raw(buf: &mut Buffer<'static>, raw: &str) -> BridgeResult<()> {
    let bytes = raw.as_bytes();
    if bytes.contains(&0) {
        return Err((MandrillStatus::InvalidArg, "XML contains NUL byte"));
    }
    xml_write_bytes(buf, bytes)
}

fn xml_write_escaped(buf: &mut Buffer<'static>, text: &str) -> BridgeResult<()> {
    let bytes = text.as_bytes();
    if bytes.contains(&0) {
        return Err((MandrillStatus::InvalidArg, "XML contains NUL byte"));
    }
    let Some(first) = bytes.iter().position(|&b| xml_entity(b).is_some()) else {
        return xml_write_bytes(buf, bytes);
    };
    if let Some(prefix) = bytes.get(..first)
        && !prefix.is_empty()
    {
        xml_write_bytes(buf, prefix)?;
    }
    let mut start = first;
    if let Some(tail) = bytes.get(first..) {
        for (offset, &byte) in tail.iter().enumerate() {
            let Some(entity) = xml_entity(byte) else {
                continue;
            };
            let idx = first + offset;
            if let Some(chunk) = bytes.get(start..idx)
                && !chunk.is_empty()
            {
                xml_write_bytes(buf, chunk)?;
            }
            xml_write_bytes(buf, entity)?;
            start = idx + 1;
        }
    }
    if let Some(rest) = bytes.get(start..)
        && !rest.is_empty()
    {
        xml_write_bytes(buf, rest)?;
    }
    Ok(())
}

fn xml_write_text_elem(
    buf: &mut Buffer<'static>,
    open: &str,
    text: &str,
    close: &str,
) -> BridgeResult<()> {
    xml_write_raw(buf, open)?;
    xml_write_escaped(buf, text)?;
    xml_write_raw(buf, close)
}

fn xml_write_origin_path_loc(
    buf: &mut Buffer<'static>,
    origin: &str,
    path: &str,
) -> BridgeResult<()> {
    let o = origin.trim().trim_end_matches('/');
    let p = path.trim();
    xml_write_raw(buf, "<loc>")?;
    if p.starts_with("http://") || p.starts_with("https://") {
        xml_write_escaped(buf, p)?;
    } else if p.is_empty() {
        xml_write_escaped(buf, o)?;
    } else {
        xml_write_escaped(buf, o)?;
        if !p.starts_with('/') {
            xml_write_bytes(buf, b"/")?;
        }
        xml_write_escaped(buf, p)?;
    }
    xml_write_raw(buf, "</loc>")
}

fn buffer_to_utf8_string(buf: &Buffer<'static>) -> BridgeResult<String> {
    core::str::from_utf8(buf.as_slice())
        .map(ToOwned::to_owned)
        .map_err(|_| (MandrillStatus::InternalDefect, "XML output non-UTF-8"))
}

pub fn cms_build_sitemap_xml(
    cms: &CmsState,
    memory: &PreparedMemory<'static>,
    origin: &str,
    paths_csv: &str,
    lastmod: &str,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let norm_lastmod = normalize_sitemap_lastmod(lastmod);
    with_cms_scratch_buffer(cms, memory, |buf| {
        xml_write_raw(
            buf,
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">",
        )?;
        for path in split_csv_iter(paths_csv) {
            xml_write_raw(buf, "<url>")?;
            xml_write_origin_path_loc(buf, origin, path)?;
            if !norm_lastmod.is_empty() {
                xml_write_text_elem(buf, "<lastmod>", &norm_lastmod, "</lastmod>")?;
            }
            xml_write_raw(buf, "</url>")?;
        }
        xml_write_raw(buf, "</urlset>")?;
        buffer_to_utf8_string(buf)
    })
}

pub fn cms_build_sitemap_entries_xml(
    cms: &CmsState,
    memory: &PreparedMemory<'static>,
    entries_json: &str,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let started = std::time::Instant::now();
    let parsed = parse_json_value(entries_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid sitemap entries JSON"))?;
    let arr = j_as_arr(&parsed).ok_or((MandrillStatus::InvalidArg, "entries must be array"))?;
    let entry_count = i64::try_from(arr.len()).unwrap_or(i64::MAX);
    let has_alternates = arr.iter().filter_map(j_as_obj).any(|m| {
        m.get("alternates")
            .and_then(j_as_arr)
            .is_some_and(|a| !a.is_empty())
    });
    let xml = with_cms_scratch_buffer(cms, memory, |buf| {
        let open_urlset = if has_alternates {
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\" xmlns:xhtml=\"http://www.w3.org/1999/xhtml\">"
        } else {
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">"
        };
        xml_write_raw(buf, open_urlset)?;
        for entry in arr.iter().filter_map(j_as_obj) {
            write_sitemap_entry_xml(buf, entry)?;
        }
        xml_write_raw(buf, "</urlset>")?;
        buffer_to_utf8_string(buf)
    })?;
    let dur_ms = started.elapsed().as_secs_f64() * 1000.0;
    let bytes_i64 = i64::try_from(xml.len()).unwrap_or(i64::MAX);
    cms.env.otel_emit_borrowed(
        LogLevel::Debug,
        "effect_cms::seo",
        "cms.sitemap.built",
        &[
            ("entries", SinkFieldValue::I64(entry_count)),
            ("dur_ms", SinkFieldValue::F64(dur_ms)),
            ("bytes", SinkFieldValue::I64(bytes_i64)),
        ],
    );
    Ok(xml)
}

fn write_sitemap_entry_xml(buf: &mut Buffer<'static>, entry: &JsonValue) -> BridgeResult<()> {
    let loc = j_str_or_ref(entry, "loc", "").trim();
    if loc.is_empty() {
        return Ok(());
    }
    xml_write_raw(buf, "<url>")?;
    xml_write_text_elem(buf, "<loc>", loc, "</loc>")?;
    let lm = normalize_sitemap_lastmod(j_str_or_ref(entry, "lastmod", ""));
    if !lm.is_empty() {
        xml_write_text_elem(buf, "<lastmod>", &lm, "</lastmod>")?;
    }
    let cf = j_str_or_ref(entry, "changefreq", "").trim();
    if !cf.is_empty() {
        xml_write_text_elem(buf, "<changefreq>", cf, "</changefreq>")?;
    }
    if let Some(p) = j_f64(entry, "priority") {
        let mut pbuf = StackFmt::<32>::new();
        let _ = memory_write! { into: pbuf, format: format_args!("{p:.1}"), };
        xml_write_text_elem(buf, "<priority>", pbuf.as_str(), "</priority>")?;
    }
    if let Some(alts) = entry.get("alternates").and_then(j_as_arr) {
        for alt in alts.iter().filter_map(j_as_obj) {
            let lang = j_str_or_ref(alt, "lang", "").trim();
            let href = j_str_or_ref(alt, "url", "").trim();
            if !lang.is_empty() && !href.is_empty() {
                xml_write_raw(buf, "<xhtml:link rel=\"alternate\" hreflang=\"")?;
                xml_write_escaped(buf, lang)?;
                xml_write_raw(buf, "\" href=\"")?;
                xml_write_escaped(buf, href)?;
                xml_write_raw(buf, "\"/>")?;
            }
        }
    }
    xml_write_raw(buf, "</url>")
}

pub fn cms_build_sitemap_index_xml(
    cms: &CmsState,
    memory: &PreparedMemory<'static>,
    origin: &str,
    max_entries: usize,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let started = std::time::Instant::now();
    let max_nz = NonZeroUsize::new(max_entries)
        .ok_or((MandrillStatus::InvalidArg, "max_entries must be >= 1"))?;
    let defs = cms.all_definitions();
    let idx_vm = definition_sitemap_index(&defs);
    let entry_count = i64::try_from(idx_vm.entries.len().min(max_entries)).unwrap_or(i64::MAX);
    let registry = DefinitionRegistry::new(defs);
    // Validate bounded sitemap index serialization strictly via `effect_cms::seo::write_sitemap_index`
    // inside `REGION_CMS`.
    with_cms_scratch_buffer(cms, memory, |idx_buf| {
        match write_sitemap_index(&registry, max_nz, idx_buf) {
            Ok(()) | Err(SitemapWriteError::EntryLimit { .. }) => Ok(()),
            Err(SitemapWriteError::Memory(mem)) => Err((
                crate::ffi::map_memory_status(mem),
                "REGION_CMS sitemap index buffer refused",
            )),
            Err(SitemapWriteError::OwnedIndexValidator | SitemapWriteError::Encoding(_)) => Err((
                MandrillStatus::InternalDefect,
                "sitemap index serialization failed",
            )),
        }
    })?;
    let xml = with_cms_scratch_buffer(cms, memory, |buf| {
        xml_write_raw(
            buf,
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<sitemapindex xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">",
        )?;
        for entry in idx_vm.entries.iter().take(max_entries) {
            xml_write_raw(buf, "<sitemap>")?;
            xml_write_origin_path_loc(buf, origin, &entry.route_name)?;
            xml_write_raw(buf, "</sitemap>")?;
        }
        xml_write_raw(buf, "</sitemapindex>")?;
        buffer_to_utf8_string(buf)
    })?;
    let dur_ms = started.elapsed().as_secs_f64() * 1000.0;
    let bytes_i64 = i64::try_from(xml.len()).unwrap_or(i64::MAX);
    cms.env.otel_emit_borrowed(
        LogLevel::Debug,
        "effect_cms::seo",
        "cms.sitemap.built",
        &[
            ("entries", SinkFieldValue::I64(entry_count)),
            ("dur_ms", SinkFieldValue::F64(dur_ms)),
            ("bytes", SinkFieldValue::I64(bytes_i64)),
        ],
    );
    Ok(xml)
}

// ---------------------------------------------------------------------------
// Internal Helpers
// ---------------------------------------------------------------------------

pub fn synthetic_request(uri: &str) -> BridgeResult<Request> {
    let target = if uri.trim().is_empty() { "/" } else { uri.trim() };
    let native = effect_server::native::http::Request::builder()
        .uri(target)
        .body(effect_server::native::axum::body::Body::empty())
        .map_err(|_| {
            (
                MandrillStatus::InvalidArg,
                "invalid synthetic CMS request URI",
            )
        })?;
    let cancel = effect::Cancellation::try_new().map_err(|_| {
        (
            MandrillStatus::InternalDefect,
            "cancellation allocation failed",
        )
    })?;
    Request::from_native(native, cancel).map_err(|_| {
        (
            MandrillStatus::InternalDefect,
            "synthetic Request construction failed",
        )
    })
}

fn split_csv_iter(raw: &str) -> impl Iterator<Item = &str> {
    raw.split(',').map(str::trim).filter(|s| !s.is_empty())
}

fn split_csv_owned(raw: &str) -> Vec<String> {
    split_csv_iter(raw).map(ToOwned::to_owned).collect()
}

fn join_origin_path(origin: &str, path: &str) -> String {
    let o = origin.trim().trim_end_matches('/');
    let p = path.trim();
    if p.starts_with("http://") || p.starts_with("https://") {
        return p.to_owned();
    }
    if p.is_empty() {
        return o.to_owned();
    }
    let sep = usize::from(!p.starts_with('/'));
    let mut out = String::with_capacity(o.len() + sep + p.len());
    if sep == 0 {
        let _ = memory_write! { into: out, format: format_args!("{o}{p}"), };
    } else {
        let _ = memory_write! { into: out, format: format_args!("{o}/{p}"), };
    }
    out
}
