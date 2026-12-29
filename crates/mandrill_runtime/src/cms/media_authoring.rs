//! Bridges for `effect_cms::media`, `effect_cms::authoring`, and `effect_cms::content`
//! (`PreparedShortcodeRenderer` + `ContentLinkShortcodeCatalog` in `REGION_CMS`):
//! - `cms_media_promote_hero` (single-`hero` promotion preserving exact input order)
//! - `cms_media_validate_upload` (`effect_cms::media::assets` normalization + upload policy checks)
//! - `cms_media_picker_query` (`effect_cms::media::assets::normalize_media_query`)
//! - `cms_authoring_translate_key` (sync `effect_cms::routing::translate` + async `TranslateKey` cap)
//! - `cms_render_shortcodes_prepared` & `cms_render_shortcodes_compat` (`PreparedShortcodeRenderer`).

use super::domain::synthetic_request;
use super::{
    CmsState, JSON_DEPTH, build_json_string, j_as_arr, j_as_obj, j_for_each_entry, j_str,
    j_str_or, j_str_or_ref, json_bool_field, json_i64_field, json_str_field, json_usize_field,
};
use crate::abi::MandrillStatus;
use crate::cms_abi::{MandrillCmsMediaPickerQuery, MandrillCmsMediaUploadSpec};
use crate::effect_ops::parse_json_value;
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, map_memory_status, read_slice_utf8};
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use effect::memory::FixedVector;
use effect::{Exit, JsonValue, LogLevel, effect_sync, memory_write};
use effect_tracing::SinkFieldValue;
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
            asset_id: InputBytes::from(j_str_or_ref(m, "asset_id", "")),
            role: InputBytes::from(j_str_or_ref(m, "role", "")),
            title_override: InputBytes::from(j_str_or_ref(m, "title_override", "")),
            caption: InputBytes::from(j_str_or_ref(m, "caption", "")),
            alt_override: InputBytes::from(j_str_or_ref(m, "alt_override", "")),
        })
        .collect();
    let opts = MediaAttachmentRoleOptions {
        hero_role: "hero".to_owned(),
        gallery_role: "gallery".to_owned(),
        normalize_role: None,
    };
    let promoted = promote_attachment_input(&inputs, asset_id.trim(), &opts);
    let mut hero_count: i64 = 0;
    let mut hero_asset_id: &str = "";
    for a in &promoted {
        if a.role.to_str().unwrap_or("") == "hero" {
            hero_count = hero_count.saturating_add(1);
            if hero_asset_id.is_empty() {
                hero_asset_id = a.asset_id.to_str().unwrap_or("");
            }
        }
    }
    build_json_string(|w| {
        w.begin_object()?;
        json_str_field(w, "hero_asset_id", hero_asset_id)?;
        json_i64_field(w, "hero_count", hero_count)?;
        w.property("attachments")?;
        w.begin_array()?;
        for a in &promoted {
            w.begin_object()?;
            json_str_field(w, "asset_id", a.asset_id.to_str().unwrap_or(""))?;
            json_str_field(w, "role", a.role.to_str().unwrap_or(""))?;
            json_str_field(w, "title_override", a.title_override.to_str().unwrap_or(""))?;
            json_str_field(w, "caption", a.caption.to_str().unwrap_or(""))?;
            json_str_field(w, "alt_override", a.alt_override.to_str().unwrap_or(""))?;
            w.end_object()?;
        }
        w.end_array()?;
        w.end_object()
    })
}

fn starts_with_ignore_ascii_case(s: &str, prefix: &str) -> bool {
    s.as_bytes()
        .get(..prefix.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(prefix.as_bytes()))
}

struct UploadValidationIssues {
    items: [Option<String>; 4],
    len: usize,
}

impl UploadValidationIssues {
    const fn new() -> Self {
        Self {
            items: [None, None, None, None],
            len: 0,
        }
    }

    fn push(&mut self, msg: String) {
        if let Some(slot) = self.items.get_mut(self.len) {
            *slot = Some(msg);
            self.len += 1;
        }
    }

    const fn is_empty(&self) -> bool {
        self.len == 0
    }

    fn iter(&self) -> impl Iterator<Item = &str> {
        self.items
            .get(..self.len)
            .unwrap_or(&[])
            .iter()
            .filter_map(Option::as_deref)
    }
}

fn validate_upload_fields(
    filename: &str,
    content_type: &str,
    url: &str,
    kind: &str,
    size_bytes: u64,
    max_bytes: u64,
) -> UploadValidationIssues {
    let mut issues = UploadValidationIssues::new();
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
        let mut msg = StackFmt::<96>::new();
        let _ = memory_write! {
            into: msg,
            format: format_args!("upload size {size_bytes} exceeds max_bytes {max_bytes}"),
        };
        issues.push(msg.as_str().to_owned());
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
    let ct = content_type.trim();
    if !ct.is_empty() {
        let ct_matches = match kind {
            MEDIA_KIND_IMAGE => starts_with_ignore_ascii_case(ct, "image/"),
            MEDIA_KIND_VIDEO => starts_with_ignore_ascii_case(ct, "video/"),
            MEDIA_KIND_DOCUMENT => {
                starts_with_ignore_ascii_case(ct, "application/")
                    || starts_with_ignore_ascii_case(ct, "text/")
            }
            _ => false,
        };
        if !ct_matches {
            let ct_low = ct.to_ascii_lowercase();
            let mut msg = StackFmt::<160>::new();
            let _ = memory_write! {
                into: msg,
                format: format_args!("content_type '{ct_low}' does not match media kind '{kind}'"),
            };
            issues.push(msg.as_str().to_owned());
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
    if !issues.is_empty() {
        let reason = issues.iter().next().unwrap_or("upload_validation_failed");
        let size_i64 = i64::try_from(raw.size_bytes).unwrap_or(i64::MAX);
        cms.env.otel_emit_borrowed(
            LogLevel::Warn,
            "effect_cms::media",
            "cms.attachment.rejected",
            &[
                ("reason", SinkFieldValue::Str(reason)),
                ("mime", SinkFieldValue::Str(content_type)),
                ("size_bytes", SinkFieldValue::I64(size_i64)),
            ],
        );
    }

    build_json_string(|w| {
        w.begin_object()?;
        json_bool_field(w, "valid", issues.is_empty())?;
        json_str_field(w, "kind", &kind)?;
        json_str_field(w, "source_kind", &source_kind)?;
        json_str_field(w, "status", &status)?;
        json_str_field(w, "provider", provider.to_str().unwrap_or(""))?;
        json_bool_field(w, "renderable_as_image", renderable)?;
        w.property("issues")?;
        w.begin_array()?;
        for iss in issues.iter() {
            w.string(iss)?;
        }
        w.end_array()?;
        w.end_object()
    })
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

    build_json_string(|w| {
        w.begin_object()?;
        json_str_field(w, "search", normalized.search.to_str().unwrap_or(""))?;
        json_str_field(w, "kind", normalized.kind.to_str().unwrap_or(""))?;
        json_str_field(w, "status", normalized.status.to_str().unwrap_or(""))?;
        json_str_field(w, "sort", normalized.sort.to_str().unwrap_or(""))?;
        json_i64_field(w, "limit", normalized.limit)?;
        json_i64_field(w, "offset", normalized.offset)?;
        json_str_field(w, "picker_root_id", DEFAULT_MEDIA_PICKER_ROOT_ID)?;
        json_str_field(w, "create_root_id", DEFAULT_MEDIA_CREATE_ROOT_ID)?;
        w.end_object()
    })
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
        rt.env.otel_emit_borrowed(
            LogLevel::Warn,
            "effect_cms::authoring",
            "cms.translation.failed",
            &[
                ("provider", SinkFieldValue::Str("local")),
                ("target_lang", SinkFieldValue::Str(locale.trim())),
                (
                    "status",
                    SinkFieldValue::I64(i64::from(MandrillStatus::InvalidArg.as_i32())),
                ),
                ("dur_ms", SinkFieldValue::F64(0.0_f64)),
            ],
        );
        return Err((
            MandrillStatus::InvalidArg,
            "translation key must not be empty",
        ));
    }
    if op_id != 0 {
        let encoded = build_json_string(|w| {
            w.begin_object()?;
            json_str_field(w, "locale", locale.trim())?;
            json_str_field(w, "key", key.trim())?;
            w.end_object()
        })?;
        rt.cms
            .request_translate_key_capability(op_id, kind, encoded.as_bytes())?;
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

type TargetList = Arc<[(String, String, String)]>;
type ResolverList = Vec<(
    String,
    Arc<dyn ShortcodeResolver<MandrillStatus, MandrillRuntimeEnv>>,
)>;

fn parse_link_targets(val: Option<&JsonValue>) -> TargetList {
    let mut list = Vec::new();
    if let Some(obj) = val.and_then(j_as_obj) {
        j_for_each_entry(obj, |id, entry| {
            if let Some(em) = j_as_obj(entry) {
                let href = j_str_or(em, "href", "");
                let label = j_str_or(em, "label", "");
                list.push((id.to_owned(), href, label));
            }
        });
    }
    Arc::from(list)
}

fn build_shortcode_resolvers(targets: TargetList) -> ResolverList {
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
                        let lookup = targets
                            .iter()
                            .find(|(k, _, _)| k == &id)
                            .or_else(|| targets.iter().find(|(k, _, _)| k == &req.value));
                        let href = if explicit_href.is_empty() {
                            lookup.map_or_else(String::new, |(_, h, _)| h.clone())
                        } else {
                            explicit_href
                        };
                        let default_label = lookup
                            .map(|(_, _, l)| l.clone())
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
    catalog
        .resolvers()
        .into_iter()
        .map(|resolver| (resolver.name().to_ascii_lowercase(), resolver))
        .collect()
}

fn resolve_one_prepared_token(
    rt: &MandrillRuntimeInner,
    renderer: &Arc<PreparedShortcodeRenderer>,
    resolvers: &ResolverList,
    token: ShortcodeToken,
    options: ContentRenderOptions,
) -> BridgeResult<Option<PreparedContentFragment>> {
    let mut key_buf = crate::event_ring::StackFmt::<64>::new();
    let _ = core::fmt::Write::write_str(&mut key_buf, token.name.trim());
    let key = key_buf.as_str();
    let Some((_, resolver)) = resolvers
        .iter()
        .find(|(name, _)| name.eq_ignore_ascii_case(key))
    else {
        rt.env.otel_emit_borrowed(
            LogLevel::Warn,
            "effect_cms::content",
            "cms.shortcode.rejected",
            &[
                ("name", SinkFieldValue::Str(key)),
                ("reason", SinkFieldValue::Str("unknown_shortcode")),
            ],
        );
        return Ok(None);
    };
    let eff = renderer.resolve(Arc::clone(resolver), token, options, map_memory_status);
    let exit = rt.env.block_on_framed(&eff).map_err(|e| {
        (
            map_memory_status(e),
            "PreparedShortcodeRenderer execution refused",
        )
    })?;
    match exit {
        Exit::Success(frag) => Ok(Some(frag)),
        Exit::Fail(st) => {
            rt.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_cms::content",
                "cms.shortcode.rejected",
                &[
                    ("name", SinkFieldValue::Str(key)),
                    ("reason", SinkFieldValue::Str("resolver_failed")),
                ],
            );
            Err((st, "PreparedShortcodeRenderer failed"))
        }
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
    let mut raw = String::with_capacity(inner.len() + 4);
    let _ = memory_write! { into: raw, format: format_args!("[[{inner}]]"), };
    ShortcodeToken { raw, name, args }
}

fn expand_text_with_prepared_renderer(
    rt: &MandrillRuntimeInner,
    renderer: &Arc<PreparedShortcodeRenderer>,
    resolvers: &ResolverList,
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
        name: j_str_or_ref(m, "name", "").to_ascii_lowercase(),
        args,
    }
}

struct RenderedFragmentRecord {
    name: String,
    html: String,
    block: bool,
    cache_key: String,
    no_cache: bool,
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
    let obj =
        j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "payload must be JSON object"))?;
    let options = parse_render_options(obj);
    let targets = parse_link_targets(obj.get("targets"));
    let resolvers = build_shortcode_resolvers(targets);
    let renderer = rt
        .cms
        .with_prepared_bundle(&rt.memory, |b| Ok(Arc::clone(&b.shortcodes)))?;

    if let Some(tokens_arr) = obj.get("tokens").and_then(j_as_arr) {
        let mut frags = if tokens_arr.is_empty() {
            None
        } else {
            let alloc = rt.cms.cms_alloc()?;
            let cloned = alloc.try_clone().map_err(|e| {
                (
                    map_memory_status(e),
                    "REGION_CMS shortcode allocator clone refused",
                )
            })?;
            Some(
                FixedVector::prepare(cloned, tokens_arr.len()).map_err(|e| {
                    (
                        map_memory_status(e),
                        "REGION_CMS shortcode fragment list budget exceeded",
                    )
                })?,
            )
        };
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
                if let Some(vec) = frags.as_mut() {
                    let _ = vec.push(RenderedFragmentRecord {
                        name: tok_name,
                        html: html_str.to_owned(),
                        block: frag.block,
                        cache_key: frag.cache_key,
                        no_cache: frag.no_cache,
                    });
                }
            }
        }
        let frags_slice = frags.as_ref().map_or(&[][..], FixedVector::as_slice);
        return build_json_string(|w| {
            w.begin_object()?;
            json_str_field(w, "rendered", &combined)?;
            json_usize_field(w, "resolved_count", frags_slice.len())?;
            w.property("fragments")?;
            w.begin_array()?;
            for f in frags_slice {
                w.begin_object()?;
                json_str_field(w, "name", &f.name)?;
                json_str_field(w, "html", &f.html)?;
                json_bool_field(w, "block", f.block)?;
                json_str_field(w, "cache_key", &f.cache_key)?;
                json_bool_field(w, "no_cache", f.no_cache)?;
                w.end_object()?;
            }
            w.end_array()?;
            w.end_object()
        });
    }
    if let Some(text) = j_str(obj, "text") {
        let (expanded, count) =
            expand_text_with_prepared_renderer(rt, &renderer, &resolvers, text, &options)?;
        return build_json_string(|w| {
            w.begin_object()?;
            json_str_field(w, "rendered", &expanded)?;
            json_usize_field(w, "resolved_count", count)?;
            w.end_object()
        });
    }
    Err((
        MandrillStatus::InvalidArg,
        "shortcode payload must include 'tokens' array or 'text' string",
    ))
}
