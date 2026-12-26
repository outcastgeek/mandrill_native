//! Bridges for `effect_cms::media`, `effect_cms::authoring`, and `effect_cms::content`
//! (`PreparedShortcodeRenderer` + `ContentLinkShortcodeCatalog` in `REGION_CMS`):
//! - `cms_media_promote_hero` (single-`hero` promotion preserving exact input order)
//! - `cms_media_validate_upload` (`effect_cms::media::assets` normalization + upload policy checks)
//! - `cms_media_picker_query` (`effect_cms::media::assets::normalize_media_query`)
//! - `cms_authoring_translate_key` (sync `effect_cms::routing::translate` + async `TranslateKey` cap)
//! - `cms_render_shortcodes_prepared` & `cms_render_shortcodes_compat` (`PreparedShortcodeRenderer`).

use super::domain::synthetic_request;
use super::{
    CmsState, JSON_DEPTH, j_as_arr, j_as_obj, j_for_each_entry, j_str, j_str_or, json_obj,
    write_json_value_to_string,
};
use crate::abi::MandrillStatus;
use crate::cms_abi::{MandrillCmsMediaPickerQuery, MandrillCmsMediaUploadSpec};
use crate::effect_ops::parse_json_value;
use crate::ffi::{BridgeResult, map_memory_status, read_slice_utf8};
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use effect::{Exit, JsonValue, effect_sync};
use effect_cms::attachments::{
    MediaAttachmentInput, MediaAttachmentRoleOptions, promote_attachment_input,
};
use effect_cms::commands::InputBytes;
use effect_cms::content::{
    ContentLinkShortcodeCatalogOptions, ContentLinkShortcodeRequest,
    ContentLinkShortcodeResolverOptions, ContentLinkShortcodeTarget, ContentRenderOptions,
    PreparedContentFragment, PreparedShortcodeRenderer, ShortcodeCatalog, ShortcodeResolver,
    ShortcodeToken, new_content_link_shortcode_catalog,
};
use effect_cms::localization::TranslateKeyFunc;
use effect_cms::media::assets::{
    MEDIA_KIND_DOCUMENT, MEDIA_KIND_IMAGE, MEDIA_KIND_VIDEO, MediaAssetFormInput,
    media_looks_renderable_as_image, normalize_media_kind, normalize_media_query,
    normalize_media_source_kind, normalize_media_status, resolve_media_provider,
    validate_media_asset_url,
};
use effect_cms::media::surface::{
    DEFAULT_MEDIA_CREATE_ROOT_ID, DEFAULT_MEDIA_PICKER_ROOT_ID, MediaQuery,
};
use effect_cms::routing::translate as cms_routing_translate;
use effect_html::security::is_safe_url;
use effect_server::Request;
use std::collections::BTreeMap;
use std::sync::Arc;

// ---------------------------------------------------------------------------
// 1. Media Hero Promotion, Upload Validation & Picker Query (`effect_cms::media`)
// ---------------------------------------------------------------------------

/// Promote `asset_id` to the sole `"hero"` attachment while preserving exact input order
/// via `effect_cms::attachments::promote_attachment_input`.
pub fn cms_media_promote_hero(
    cms: &CmsState,
    attachments_json: &str,
    asset_id: &str,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    if asset_id.trim().is_empty() {
        return Err((MandrillStatus::InvalidArg, "asset_id must not be empty"));
    }
    let parsed = parse_json_value(attachments_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid attachments JSON"))?;
    let arr = j_as_arr(&parsed)
        .ok_or((MandrillStatus::InvalidArg, "attachments must be JSON array"))?;
    let inputs: Vec<MediaAttachmentInput> = arr
        .iter()
        .filter_map(j_as_obj)
        .map(|m| MediaAttachmentInput {
            asset_id: InputBytes::from(j_str_or(m, "asset_id", "")),
            role: InputBytes::from(j_str_or(m, "role", "")),
            title_override: InputBytes::from(j_str_or(m, "title_override", "")),
            caption: InputBytes::from(j_str_or(m, "caption", "")),
            alt_override: InputBytes::from(j_str_or(m, "alt_override", "")),
        })
        .collect();
    let opts = MediaAttachmentRoleOptions {
        hero_role: "hero".to_owned(),
        gallery_role: "gallery".to_owned(),
        normalize_role: None,
    };
    let promoted = promote_attachment_input(&inputs, asset_id.trim(), &opts);
    let mut hero_count: i64 = 0;
    let mut hero_asset_id = String::new();
    let items_json: Vec<JsonValue> = promoted
        .into_iter()
        .map(|a| {
            let aid = a.asset_id.to_str().unwrap_or("").to_owned();
            let role = a.role.to_str().unwrap_or("").to_owned();
            if role == "hero" {
                hero_count = hero_count.saturating_add(1);
                if hero_asset_id.is_empty() {
                    hero_asset_id.clone_from(&aid);
                }
            }
            let mut o = BTreeMap::new();
            let _ = o.insert("asset_id".to_owned(), JsonValue::String(aid));
            let _ = o.insert("role".to_owned(), JsonValue::String(role));
            let _ = o.insert(
                "title_override".to_owned(),
                JsonValue::String(a.title_override.to_str().unwrap_or("").to_owned()),
            );
            let _ = o.insert(
                "caption".to_owned(),
                JsonValue::String(a.caption.to_str().unwrap_or("").to_owned()),
            );
            let _ = o.insert(
                "alt_override".to_owned(),
                JsonValue::String(a.alt_override.to_str().unwrap_or("").to_owned()),
            );
            json_obj(o)
        })
        .collect();
    let mut root = BTreeMap::new();
    let _ = root.insert("hero_asset_id".to_owned(), JsonValue::String(hero_asset_id));
    let _ = root.insert("hero_count".to_owned(), JsonValue::from(hero_count));
    let _ = root.insert("attachments".to_owned(), JsonValue::Array(items_json));
    write_json_value_to_string(&json_obj(root))
}

fn validate_upload_fields(
    filename: &str,
    content_type: &str,
    url: &str,
    kind: &str,
    size_bytes: u64,
    max_bytes: u64,
) -> Vec<String> {
    let mut issues = Vec::new();
    if filename.trim().is_empty() {
        issues.push("filename is required".to_owned());
    } else if filename.contains('/')
        || filename.contains('\\')
        || filename.contains("..")
        || filename.bytes().any(|b| b == 0)
    {
        issues.push("filename must not contain path separators, '..', or NUL".to_owned());
    }
    if max_bytes > 0 && size_bytes > max_bytes {
        issues.push(format!("upload size {size_bytes} exceeds max_bytes {max_bytes}"));
    }
    let form_input = MediaAssetFormInput {
        url: InputBytes::from(url),
        ..Default::default()
    };
    let url_err = validate_media_asset_url(&form_input, "media url is required");
    if !url_err.is_empty() {
        issues.push(url_err);
    } else if !is_safe_url(url.trim()) {
        issues.push("media url uses an unsafe scheme".to_owned());
    }
    let ct = content_type.trim().to_ascii_lowercase();
    if !ct.is_empty() {
        let ct_matches = match kind {
            MEDIA_KIND_IMAGE => ct.starts_with("image/"),
            MEDIA_KIND_VIDEO => ct.starts_with("video/"),
            MEDIA_KIND_DOCUMENT => {
                ct.starts_with("application/") || ct.starts_with("text/")
            }
            _ => false,
        };
        if !ct_matches {
            issues.push(format!("content_type '{ct}' does not match media kind '{kind}'"));
        }
    }
    issues
}

/// Validate and normalize a media upload specification via `effect_cms::media::assets`.
///
/// # Safety
/// Every `BorrowedSlice` in `raw` must be valid for reads.
pub unsafe fn cms_media_validate_upload(
    cms: &CmsState,
    raw: &MandrillCmsMediaUploadSpec,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    // SAFETY: caller guarantees valid slices in `raw`.
    let filename =
        unsafe { read_slice_utf8(raw.filename) }.map_err(|st| (st, "invalid filename"))?;
    // SAFETY: valid slice.
    let content_type =
        unsafe { read_slice_utf8(raw.content_type) }.map_err(|st| (st, "invalid content_type"))?;
    // SAFETY: valid slice.
    let url = unsafe { read_slice_utf8(raw.url) }.map_err(|st| (st, "invalid url"))?;
    // SAFETY: valid slice.
    let kind_raw = unsafe { read_slice_utf8(raw.kind) }.map_err(|st| (st, "invalid kind"))?;
    // SAFETY: valid slice.
    let source_raw =
        unsafe { read_slice_utf8(raw.source_kind) }.map_err(|st| (st, "invalid source_kind"))?;
    // SAFETY: valid slice.
    let provider_raw =
        unsafe { read_slice_utf8(raw.provider) }.map_err(|st| (st, "invalid provider"))?;

    let kind = normalize_media_kind(kind_raw);
    let source_kind = normalize_media_source_kind(source_raw);
    let status = normalize_media_status("ready");
    let provider = resolve_media_provider(
        &InputBytes::from(provider_raw),
        &InputBytes::from(url),
        &source_kind,
        &kind,
    );
    let renderable = media_looks_renderable_as_image(url.as_bytes());
    let issues = validate_upload_fields(
        filename,
        content_type,
        url,
        &kind,
        raw.size_bytes,
        raw.max_bytes,
    );

    let mut root = BTreeMap::new();
    let _ = root.insert("valid".to_owned(), JsonValue::Bool(issues.is_empty()));
    let _ = root.insert("kind".to_owned(), JsonValue::String(kind));
    let _ = root.insert("source_kind".to_owned(), JsonValue::String(source_kind));
    let _ = root.insert("status".to_owned(), JsonValue::String(status));
    let _ = root.insert(
        "provider".to_owned(),
        JsonValue::String(provider.to_str().unwrap_or("").to_owned()),
    );
    let _ = root.insert("renderable_as_image".to_owned(), JsonValue::Bool(renderable));
    let _ = root.insert(
        "issues".to_owned(),
        JsonValue::Array(issues.into_iter().map(JsonValue::String).collect()),
    );
    write_json_value_to_string(&json_obj(root))
}

/// Validate and normalize a media picker query via `effect_cms::media::assets::normalize_media_query`.
///
/// # Safety
/// Every `BorrowedSlice` in `raw` must be valid for reads.
pub unsafe fn cms_media_picker_query(
    cms: &CmsState,
    raw: &MandrillCmsMediaPickerQuery,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    // SAFETY: caller guarantees valid slices in `raw`.
    let search = unsafe { read_slice_utf8(raw.search) }.map_err(|st| (st, "invalid search"))?;
    // SAFETY: valid slice.
    let kind = unsafe { read_slice_utf8(raw.kind) }.map_err(|st| (st, "invalid kind"))?;
    // SAFETY: valid slice.
    let status = unsafe { read_slice_utf8(raw.status) }.map_err(|st| (st, "invalid status"))?;
    // SAFETY: valid slice.
    let sort = unsafe { read_slice_utf8(raw.sort) }.map_err(|st| (st, "invalid sort"))?;

    let normalized = normalize_media_query(MediaQuery {
        search: InputBytes::from(search),
        kind: InputBytes::from(kind),
        status: InputBytes::from(status),
        sort: InputBytes::from(sort),
        limit: raw.limit,
        offset: raw.offset,
    })
    .map_err(|_| (MandrillStatus::InvalidArg, "invalid media picker query"))?;

    let mut root = BTreeMap::new();
    let _ = root.insert(
        "search".to_owned(),
        JsonValue::String(normalized.search.to_str().unwrap_or("").to_owned()),
    );
    let _ = root.insert(
        "kind".to_owned(),
        JsonValue::String(normalized.kind.to_str().unwrap_or("").to_owned()),
    );
    let _ = root.insert(
        "status".to_owned(),
        JsonValue::String(normalized.status.to_str().unwrap_or("").to_owned()),
    );
    let _ = root.insert(
        "sort".to_owned(),
        JsonValue::String(normalized.sort.to_str().unwrap_or("").to_owned()),
    );
    let _ = root.insert("limit".to_owned(), JsonValue::from(normalized.limit));
    let _ = root.insert("offset".to_owned(), JsonValue::from(normalized.offset));
    let _ = root.insert(
        "picker_root_id".to_owned(),
        JsonValue::String(DEFAULT_MEDIA_PICKER_ROOT_ID.to_owned()),
    );
    let _ = root.insert(
        "create_root_id".to_owned(),
        JsonValue::String(DEFAULT_MEDIA_CREATE_ROOT_ID.to_owned()),
    );
    write_json_value_to_string(&json_obj(root))
}

// ---------------------------------------------------------------------------
// 2. Authoring Translation Key (Sync `routing::translate` + Async `TranslateKey`)
// ---------------------------------------------------------------------------

/// Resolve a translation key synchronously (`op_id == 0`) via `effect_cms::routing::translate`
/// or dispatch an async reverse `MandrillCmsCapabilityKind::TranslateKey` call (`op_id != 0`).
pub fn cms_authoring_translate_key(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    kind: &str,
    locale: &str,
    key: &str,
) -> BridgeResult<String> {
    rt.cms.require_enabled()?;
    if key.trim().is_empty() {
        return Err((MandrillStatus::InvalidArg, "translation key must not be empty"));
    }
    if op_id != 0 {
        let mut payload = BTreeMap::new();
        let _ = payload.insert("locale".to_owned(), JsonValue::String(locale.trim().to_owned()));
        let _ = payload.insert("key".to_owned(), JsonValue::String(key.trim().to_owned()));
        let encoded = write_json_value_to_string(&json_obj(payload))?;
        rt.cms.request_translate_key_capability(
            op_id,
            kind,
            encoded.as_bytes(),
        )?;
        return Ok(String::new());
    }
    let syn_req = synthetic_request("/")?;
    let cms_ref = Arc::clone(&rt.cms);
    let loc_owned = locale.trim().to_owned();
    let translator: TranslateKeyFunc<Request> =
        Arc::new(move |_req: &Request, k: &str| cms_ref.translate(&loc_owned, k));
    Ok(cms_routing_translate(Some(&translator), &syn_req, key))
}

// ---------------------------------------------------------------------------
// 3. `PreparedShortcodeRenderer` (`REGION_CMS`) + `ContentLinkShortcodeCatalog`
// ---------------------------------------------------------------------------

type TargetMap = Arc<BTreeMap<String, (String, String)>>;

fn parse_link_targets(val: Option<&JsonValue>) -> TargetMap {
    let mut map = BTreeMap::new();
    if let Some(obj) = val.and_then(j_as_obj) {
        j_for_each_entry(obj, |id, entry| {
            if let Some(em) = j_as_obj(entry) {
                let href = j_str_or(em, "href", "");
                let label = j_str_or(em, "label", "");
                let _ = map.insert(id.to_owned(), (href, label));
            }
        });
    }
    Arc::new(map)
}

fn build_shortcode_resolvers(
    targets: TargetMap,
) -> BTreeMap<String, Arc<dyn ShortcodeResolver<MandrillStatus, MandrillRuntimeEnv>>> {
    let link_resolver = ContentLinkShortcodeResolverOptions {
        name: "link".to_owned(),
        value_keys: vec!["id".to_owned(), "href".to_owned(), "slug".to_owned()],
        label_keys: vec!["label".to_owned(), "title".to_owned(), "text".to_owned()],
        resolve: Some(Arc::new(
            move |req: ContentLinkShortcodeRequest, _opts: ContentRenderOptions| {
                let targets = Arc::clone(&targets);
                effect_sync! {
                    body: move || {
                        let id = req.arg(&["id"]);
                        let explicit_href = req.arg(&["href", "url"]);
                        let lookup = targets.get(&id).or_else(|| targets.get(&req.value));
                        let href = if explicit_href.is_empty() {
                            lookup.map_or_else(String::new, |(h, _)| h.clone())
                        } else {
                            explicit_href
                        };
                        let default_label = lookup
                            .map(|(_, l)| l.clone())
                            .filter(|l| !l.is_empty())
                            .unwrap_or_else(|| {
                                if id.is_empty() { req.value.clone() } else { id }
                            });
                        ContentLinkShortcodeTarget {
                            label: req.label.clone(),
                            default_label,
                            href,
                            cache_key: String::new(),
                            block: false,
                        }
                    },
                }
            },
        )),
    };
    let catalog = new_content_link_shortcode_catalog(ContentLinkShortcodeCatalogOptions {
        links: vec![link_resolver],
        include_presentation: true,
    });
    let mut by_name = BTreeMap::new();
    for resolver in catalog.resolvers() {
        let _ = by_name.insert(resolver.name().to_ascii_lowercase(), resolver);
    }
    by_name
}

fn resolve_one_prepared_token(
    rt: &MandrillRuntimeInner,
    renderer: &Arc<PreparedShortcodeRenderer>,
    resolvers: &BTreeMap<String, Arc<dyn ShortcodeResolver<MandrillStatus, MandrillRuntimeEnv>>>,
    token: ShortcodeToken,
    options: ContentRenderOptions,
) -> BridgeResult<Option<PreparedContentFragment>> {
    let key = token.name.trim().to_ascii_lowercase();
    let Some(resolver) = resolvers.get(&key) else {
        return Ok(None);
    };
    let eff = renderer.resolve(Arc::clone(resolver), token, options, map_memory_status);
    let exit = rt
        .env
        .block_on_framed(&eff)
        .map_err(|e| (map_memory_status(e), "PreparedShortcodeRenderer execution refused"))?;
    match exit {
        Exit::Success(frag) => Ok(Some(frag)),
        Exit::Fail(st) => Err((st, "PreparedShortcodeRenderer failed")),
        Exit::Interrupted => Err((MandrillStatus::Cancelled, "shortcode render cancelled")),
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            Err((MandrillStatus::InternalDefect, "shortcode render defect"))
        }
    }
}

fn tokenize_bracket_body(inner: &str) -> ShortcodeToken {
    let trimmed = inner.trim();
    let (name, mut rest) = trimmed.split_once(char::is_whitespace).map_or_else(
        || (trimmed.to_ascii_lowercase(), ""),
        |(head, tail)| (head.to_ascii_lowercase(), tail.trim_start()),
    );
    let mut args = BTreeMap::new();
    while !rest.is_empty() {
        let Some((k_raw, after_eq)) = rest.split_once('=') else {
            break;
        };
        let key = k_raw.trim().to_ascii_lowercase();
        let after_eq = after_eq.trim_start();
        let (val, next_rest) = after_eq.strip_prefix('"').map_or_else(
            || {
                after_eq.strip_prefix('\'').map_or_else(
                    || after_eq.split_once(char::is_whitespace).unwrap_or((after_eq, "")),
                    |quoted| quoted.split_once('\'').unwrap_or((quoted, "")),
                )
            },
            |quoted| quoted.split_once('"').unwrap_or((quoted, "")),
        );
        if !key.is_empty() {
            let _ = args.insert(key, val.to_owned());
        }
        rest = next_rest.trim_start();
    }
    ShortcodeToken {
        raw: format!("[[{inner}]]"),
        name,
        args,
    }
}

fn expand_text_with_prepared_renderer(
    rt: &MandrillRuntimeInner,
    renderer: &Arc<PreparedShortcodeRenderer>,
    resolvers: &BTreeMap<String, Arc<dyn ShortcodeResolver<MandrillStatus, MandrillRuntimeEnv>>>,
    text: &str,
    options: &ContentRenderOptions,
) -> BridgeResult<(String, usize)> {
    let mut out = String::with_capacity(text.len());
    let mut resolved_count = 0usize;
    let mut rest = text;
    while let Some((before, after)) = rest.split_once("[[") {
        out.push_str(before);
        let Some((inner, tail)) = after.split_once("]]") else {
            out.push_str("[[");
            out.push_str(after);
            rest = "";
            break;
        };
        let token = tokenize_bracket_body(inner);
        if let Some(frag) =
            resolve_one_prepared_token(rt, renderer, resolvers, token, options.clone())?
        {
            let html_str = core::str::from_utf8(frag.html.as_ref())
                .map_err(|_| (MandrillStatus::InternalDefect, "shortcode HTML non-UTF-8"))?;
            out.push_str(html_str);
            resolved_count = resolved_count.saturating_add(1);
        } else {
            out.push_str("[[");
            out.push_str(inner);
            out.push_str("]]");
        }
        rest = tail;
    }
    out.push_str(rest);
    Ok((out, resolved_count))
}

/// Backwards-compatible shortcode expansion delegated strictly to `PreparedShortcodeRenderer`
/// + `ContentLinkShortcodeCatalog` inside `REGION_CMS`.
pub fn cms_render_shortcodes_compat(
    rt: &MandrillRuntimeInner,
    text: &str,
    targets_json: &str,
) -> BridgeResult<String> {
    rt.cms.require_enabled()?;
    let targets_val = if targets_json.trim().is_empty() {
        None
    } else {
        parse_json_value(targets_json, JSON_DEPTH).ok()
    };
    let targets = parse_link_targets(targets_val.as_ref());
    let resolvers = build_shortcode_resolvers(targets);
    let renderer = rt
        .cms
        .with_prepared_bundle(&rt.memory, |b| Ok(Arc::clone(&b.shortcodes)))?;
    let (expanded, _) = expand_text_with_prepared_renderer(
        rt,
        &renderer,
        &resolvers,
        text,
        &ContentRenderOptions::default(),
    )?;
    Ok(expanded)
}

fn parse_render_options(obj: &JsonValue) -> ContentRenderOptions {
    obj.get("options").and_then(j_as_obj).map_or_else(
        ContentRenderOptions::default,
        |m| ContentRenderOptions {
            surface: j_str_or(m, "surface", ""),
            lang: j_str_or(m, "lang", ""),
            viewer_role: j_str_or(m, "viewer_role", ""),
            viewer_user_id: j_str_or(m, "viewer_user_id", ""),
            target_user_id: j_str_or(m, "target_user_id", ""),
        },
    )
}

fn parse_explicit_token(m: &JsonValue) -> ShortcodeToken {
    let mut args = BTreeMap::new();
    if let Some(am) = m.get("args").and_then(j_as_obj) {
        j_for_each_entry(am, |k, v| {
            if let Some(s) = v.as_str() {
                let _ = args.insert(k.to_ascii_lowercase(), s.to_owned());
            }
        });
    }
    ShortcodeToken {
        raw: j_str_or(m, "raw", ""),
        name: j_str_or(m, "name", "").to_ascii_lowercase(),
        args,
    }
}

/// Resolve structured shortcode tokens and/or raw shortcode text strictly via
/// `PreparedShortcodeRenderer` in `REGION_CMS` + `ContentLinkShortcodeCatalog`.
pub fn cms_render_shortcodes_prepared(
    rt: &MandrillRuntimeInner,
    payload_json: &str,
) -> BridgeResult<String> {
    rt.cms.require_enabled()?;
    let parsed = parse_json_value(payload_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid shortcode payload JSON"))?;
    let obj = j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "payload must be JSON object"))?;
    let options = parse_render_options(obj);
    let targets = parse_link_targets(obj.get("targets"));
    let resolvers = build_shortcode_resolvers(targets);
    let renderer = rt
        .cms
        .with_prepared_bundle(&rt.memory, |b| Ok(Arc::clone(&b.shortcodes)))?;

    let mut root = BTreeMap::new();
    if let Some(tokens_arr) = obj.get("tokens").and_then(j_as_arr) {
        let mut frags_json = Vec::with_capacity(tokens_arr.len());
        let mut combined = String::new();
        for item in tokens_arr.iter().filter_map(j_as_obj) {
            let tok = parse_explicit_token(item);
            let tok_name = tok.name.clone();
            if let Some(frag) =
                resolve_one_prepared_token(rt, &renderer, &resolvers, tok, options.clone())?
            {
                let html_str = core::str::from_utf8(frag.html.as_ref())
                    .map_err(|_| (MandrillStatus::InternalDefect, "shortcode HTML non-UTF-8"))?;
                combined.push_str(html_str);
                let mut fo = BTreeMap::new();
                let _ = fo.insert("name".to_owned(), JsonValue::String(tok_name));
                let _ = fo.insert("html".to_owned(), JsonValue::String(html_str.to_owned()));
                let _ = fo.insert("block".to_owned(), JsonValue::Bool(frag.block));
                let _ = fo.insert("cache_key".to_owned(), JsonValue::String(frag.cache_key));
                let _ = fo.insert("no_cache".to_owned(), JsonValue::Bool(frag.no_cache));
                frags_json.push(json_obj(fo));
            }
        }
        let _ = root.insert("rendered".to_owned(), JsonValue::String(combined));
        let _ = root.insert(
            "resolved_count".to_owned(),
            JsonValue::from(i64::try_from(frags_json.len()).unwrap_or(i64::MAX)),
        );
        let _ = root.insert("fragments".to_owned(), JsonValue::Array(frags_json));
    } else if let Some(text) = j_str(obj, "text") {
        let (expanded, count) =
            expand_text_with_prepared_renderer(rt, &renderer, &resolvers, text, &options)?;
        let _ = root.insert("rendered".to_owned(), JsonValue::String(expanded));
        let _ = root.insert(
            "resolved_count".to_owned(),
            JsonValue::from(i64::try_from(count).unwrap_or(i64::MAX)),
        );
    } else {
        return Err((
            MandrillStatus::InvalidArg,
            "shortcode payload must include 'tokens' array or 'text' string",
        ));
    }
    write_json_value_to_string(&json_obj(root))
}
