//! Complete `contentmgmt2` domain engines backed strictly by `crates/effect_cms`:
//! - `content`: storage formats (`markdown`/`org`/`edn`), shortcodes (`callout`/`cta`/`link`),
//!   asset URLs, `html5ever` sanitization, slugifier.
//! - `attachments` & `media::contentmedia`: attachment algebra, media shortcodes, `ContentMediaItem`
//!   & `ContentVideo` derivation.
//! - `localization` & `authoring` (W13): localized draft extraction/description JSON, provider JSON
//!   fence repair, Datastar SSE authoring translation signal patches.
//! - `queries`, `validation`, `commands`: search tokenization, filter toggle URLs, relation selection
//!   parsing & row validation against `ResourceRelationDescriptor`, builtin contract validation,
//!   and mode-filtered action resolution.
//! - `seo`: full `SEOProps` head, Schema.org JSON-LD (objects, collections, item lists, videos +
//!   OG/Twitter meta), filtered-list SEO, rich sitemap XML entries & `<sitemapindex>`.
//! - `temporal`: IANA timezone validation/normalization/formatting, durations, & temporal status.

use crate::abi::MandrillStatus;
use crate::cms::{CmsSitemapEntryInput, CmsSubsystemState};
use chrono::{DateTime, Utc};
use effect::{
    DuplicateFields, ParseLimits, ParsePolicy, SchemaErrorMode, SchemaPolicy, UnknownFields,
};
use effect_cms::attachments::{
    MediaAttachmentFormItem, MediaAttachmentInput, MediaAttachmentRoleOptions,
    attach_asset_ids_to_attachment_inputs, dedupe_media_attachment_inputs, media_shortcode,
    normalize_media_attachment_role, promote_attachment_input, remove_attachment_input,
};
use effect_cms::authoring::{
    AuthoringTranslationPatchOptions, AuthoringTranslationSignals,
    authoring_translation_failure_patch, authoring_translation_fallback_signals_json,
    authoring_translation_status_patch, authoring_translation_unavailable_patch,
    parse_authoring_translation_fields_json,
};
use effect_cms::commands::{InputBytes, SubmitActionVM};
use effect_cms::content::{
    content_format_from_stored_fields, content_storage_columns_for_format,
    normalize_content_format, render_callout_shortcode_html, render_cta_shortcode_html,
    render_shortcode_link_html, resolve_content_asset_url, sanitize_html as cms_sanitize_html,
    slugify, source_content_from_stored_fields,
};
use effect_cms::definitions::{
    RESOURCE_ACTION_TRANSLATE, ResourceAction, ResourceFilterDefinition, ResourceFilterKey,
    ResourceFilterMode, ResourceViewMode,
};
use effect_cms::forms::filter_submit_actions;
use effect_cms::localization::{
    DescriptionJsonPolicy, LocalizedFieldValues, LocalizedTextDraft,
    collect_localized_content_drafts_from_values, collect_localized_text_drafts_from_values,
    localized_text_drafts_from_description_json, serialize_localized_text_draft_descriptions,
};
use effect_cms::media::contentmedia::{
    content_media_items_from_attachment_items, content_video_from_attachment_items,
    marshal_content_media_json, marshal_content_video_json,
};
use effect_cms::queries::{
    FilterToggleURLOptions, SearchTokenOptions, parse_relation_selection,
    resource_filter_toggle_url, search_tokens_with_options,
};
use effect_cms::render_html_to_string;
use effect_cms::seo::{
    Hreflang, ItemListEntry, MetaTag, SEOProps, SchemaObjectJSONLDInput, StructuredVideo,
    collection_list_json_ld_blocks, collection_page_json_ld, item_list_json_ld,
    normalize_sitemap_lastmod, schema_object_json_ld, seo_head, video_object_json_ld,
    video_open_graph_meta, video_twitter_card, video_twitter_meta,
};
use effect_cms::temporal::{
    BackgroundContext, DATE_TIME_VALIDATION_VALID, TemporalInstant, TemporalZone,
    breakdown_duration, format_date, format_date_iso, format_date_time, format_duration,
    format_localized_date_short_ctx, format_localized_date_time_ctx,
    normalize_date_time_form_values, normalize_duration_value, parse_duration_minutes,
    temporal_status_at,
};
use effect_cms::validation::{
    builtin_contract_issues, is_builtin_contract_selector, validate_builtin_contract_serialized,
};
use effect_server::Request;
use effect_server::native::axum::body::Body;
use percent_encoding::{AsciiSet, NON_ALPHANUMERIC, utf8_percent_encode};
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, HashMap};
use std::fmt::Write as _;
use std::num::NonZeroUsize;

/// RFC 3986 query percent-encoding set preserving unreserved characters (`A-Z a-z 0-9 - _ . ~`).
const QUERY_ENCODE_SET: &AsciiSet = &NON_ALPHANUMERIC
    .remove(b'-')
    .remove(b'_')
    .remove(b'.')
    .remove(b'~');

impl CmsSubsystemState {
    // -----------------------------------------------------------------------
    // 1. `content`: sanitize, formats (`markdown`/`org`/`edn`), shortcodes, assets, slugify
    // -----------------------------------------------------------------------

    /// Sanitize untrusted HTML via `crates/effect_cms::content::sanitize_html` (`html5ever`).
    ///
    /// # Errors
    /// Returns [`MandrillStatus::SubsystemDisabled`] or [`MandrillStatus::Closed`] when inactive.
    pub(crate) fn sanitize_html(&self, raw_html: &str) -> Result<String, MandrillStatus> {
        self.check_active()?;
        Ok(cms_sanitize_html(raw_html))
    }

    /// Normalize content format (`markdown` / `org` / `edn`) and compute storage columns.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::SubsystemDisabled`] or [`MandrillStatus::Closed`] when inactive.
    pub(crate) fn storage_columns_for_format(
        &self,
        format_raw: &str,
        body: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let fmt_name = normalize_content_format(format_raw);
        let cols = content_storage_columns_for_format(body, &fmt_name);
        Ok(json!({
            "format": fmt_name,
            "markdown": cols.markdown,
            "org": cols.org,
            "suppress_rendered_html": cols.suppress_rendered_html,
        })
        .to_string())
    }

    /// Detect stored format (`markdown` / `org` / `edn`) and extract source text from persisted columns.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::SubsystemDisabled`] or [`MandrillStatus::Closed`] when inactive.
    pub(crate) fn source_from_stored_fields(
        &self,
        markdown_col: Option<&str>,
        org_col: Option<&str>,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let fmt = content_format_from_stored_fields(markdown_col, org_col);
        let src = source_content_from_stored_fields(markdown_col, org_col);
        Ok(json!({ "format": fmt, "source": src }).to_string())
    }

    /// Resolve `[callout ...]`, `[cta ...]`, and `[link ...]` shortcodes in `raw_text` strictly
    /// via `effect_cms::content::presentation` (`effect_html` + `@ui-sdk/web`).
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on malformed `link_targets_json`.
    pub(crate) fn render_shortcodes(
        &self,
        raw_text: &str,
        link_targets_json: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let mut link_targets: HashMap<String, (String, String)> = HashMap::new();
        if !link_targets_json.trim().is_empty() {
            let parsed: Value = serde_json::from_str(link_targets_json)
                .map_err(|_| MandrillStatus::InvalidArg)?;
            if let Some(map) = parsed.as_object() {
                for (k, v) in map {
                    if let Some(vo) = v.as_object() {
                        link_targets.insert(k.clone(), (get_str(vo, "label"), get_str(vo, "href")));
                    } else if let Some(href) = v.as_str() {
                        link_targets.insert(k.clone(), (k.clone(), href.to_owned()));
                    }
                }
            }
        }

        let mut out = String::with_capacity(raw_text.len());
        let mut rest = raw_text;
        while let Some(open) = rest.find("[[") {
            out.push_str(&rest[..open]);
            let after_open = &rest[open + 2..];
            let Some(close) = after_open.find("]]") else {
                out.push_str(&rest[open..]);
                return Ok(out);
            };
            let token_body = after_open[..close].trim();
            let rendered = render_single_shortcode(token_body, &link_targets)?;
            out.push_str(&rendered);
            rest = &after_open[close + 2..];
        }
        out.push_str(rest);
        Ok(out)
    }

    /// Resolve a content asset URL against `base_url` via `effect_cms::content::assets`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::SubsystemDisabled`] or [`MandrillStatus::Closed`] when inactive.
    pub(crate) fn resolve_asset_url(
        &self,
        base_url: &str,
        path: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        Ok(resolve_content_asset_url(base_url, path))
    }

    /// Slugify `title` enforcing an explicit positive `max_chars` limit via `effect_cms::content::text::slugify`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] when `max_chars == 0` or slug exceeds `max_chars`.
    pub(crate) fn slugify_text(&self, title: &str, max_chars: usize) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let limit = NonZeroUsize::new(max_chars).ok_or(MandrillStatus::InvalidArg)?;
        slugify(title, limit).map_err(|_| MandrillStatus::InvalidArg)
    }

    // -----------------------------------------------------------------------
    // 2. `attachments` & `media::contentmedia`
    // -----------------------------------------------------------------------

    /// Execute pure attachment input algebra (`dedupe`, `attach`, `promote`, `remove`) via
    /// `effect_cms::attachments`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on unknown action or invalid JSON.
    pub(crate) fn normalize_attachments_json(
        &self,
        inputs_json: &str,
        action: &str,
        asset_id: &str,
        role: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let raw_arr: Value =
            serde_json::from_str(inputs_json).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some(arr) = raw_arr.as_array() else {
            return Err(MandrillStatus::InvalidArg);
        };
        let current: Vec<MediaAttachmentInput> = arr
            .iter()
            .filter_map(Value::as_object)
            .map(|o| MediaAttachmentInput {
                asset_id: InputBytes::from(get_str(o, "asset_id")),
                role: InputBytes::from(get_str(o, "role")),
                title_override: InputBytes::from(get_str(o, "title_override")),
                caption: InputBytes::from(get_str(o, "caption")),
                alt_override: InputBytes::from(get_str(o, "alt_override")),
            })
            .collect();
        let role_opts = MediaAttachmentRoleOptions::default();
        let result = match action.trim() {
            "" | "dedupe" => dedupe_media_attachment_inputs(&current, None),
            "attach" => {
                let ids = vec![InputBytes::from(asset_id.trim())];
                attach_asset_ids_to_attachment_inputs(&current, &ids, role, &role_opts)
            }
            "promote" => promote_attachment_input(&current, asset_id.trim(), &role_opts),
            "remove" => remove_attachment_input(&current, asset_id.trim(), None),
            _ => return Err(MandrillStatus::InvalidArg),
        };
        let out: Vec<Value> = result
            .iter()
            .map(|it| {
                json!({
                    "asset_id": it.asset_id.to_str().unwrap_or(""),
                    "role": normalize_media_attachment_role(it.role.as_bytes()),
                    "title_override": it.title_override.to_str().unwrap_or(""),
                    "caption": it.caption.to_str().unwrap_or(""),
                    "alt_override": it.alt_override.to_str().unwrap_or(""),
                    "shortcode": media_shortcode(it.asset_id.as_bytes(), it.role.as_bytes())
                        .to_str()
                        .unwrap_or(""),
                })
            })
            .collect();
        Ok(Value::Array(out).to_string())
    }

    /// Generate a canonical `effect_cms::attachments::media_shortcode` string.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] if `asset_id` is empty.
    pub(crate) fn build_media_shortcode(
        &self,
        asset_id: &str,
        role: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        if asset_id.trim().is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let sc = media_shortcode(asset_id.trim(), role.trim());
        Ok(sc.to_str().unwrap_or("").to_owned())
    }

    /// Derive stored `ContentMediaItem` list and primary `ContentVideo` from attachment form items.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on invalid JSON.
    pub(crate) fn content_media_from_attachments_json(
        &self,
        attachments_json: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let raw: Value =
            serde_json::from_str(attachments_json).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some(arr) = raw.as_array() else {
            return Err(MandrillStatus::InvalidArg);
        };
        let items: Vec<MediaAttachmentFormItem> = arr
            .iter()
            .enumerate()
            .filter_map(|(idx, v)| {
                v.as_object().map(|o| MediaAttachmentFormItem {
                    key: InputBytes::from(get_str(o, "asset_id")),
                    position: o
                        .get("position")
                        .and_then(Value::as_i64)
                        .unwrap_or_else(|| i64::try_from(idx).unwrap_or(0)),
                    asset_id: InputBytes::from(get_str(o, "asset_id")),
                    kind: get_str(o, "kind"),
                    role: InputBytes::from(get_str(o, "role")),
                    status: get_str(o, "status"),
                    title: InputBytes::from(get_str(o, "title")),
                    description: InputBytes::from(get_str(o, "description")),
                    provider: InputBytes::from(get_str(o, "provider")),
                    url: InputBytes::from(get_str(o, "url")),
                    thumbnail_url: InputBytes::from(get_str(o, "thumbnail_url")),
                    resolved_url: InputBytes::from(get_str(o, "url")),
                    resolved_thumbnail: InputBytes::from(get_str(o, "thumbnail_url")),
                    alt: InputBytes::from(get_str(o, "alt")),
                    title_override: InputBytes::from(get_str(o, "title_override")),
                    caption: InputBytes::from(get_str(o, "caption")),
                    alt_override: InputBytes::from(get_str(o, "alt_override")),
                    shortcode: InputBytes::from(get_str(o, "shortcode")),
                    edit_url: get_str(o, "edit_url"),
                })
            })
            .collect();
        let media_items = content_media_items_from_attachment_items(&items);
        let (video_url, video_opt) = content_video_from_attachment_items(&items);
        let media_json =
            marshal_content_media_json(&media_items).map_err(|_| MandrillStatus::ProtocolError)?;
        let video_json = marshal_content_video_json(video_opt.as_ref())
            .map_err(|_| MandrillStatus::ProtocolError)?;
        let media_val: Value = serde_json::from_str(&media_json).unwrap_or(Value::Array(Vec::new()));
        let video_val: Value = video_json
            .as_deref()
            .and_then(|s| serde_json::from_str(s).ok())
            .unwrap_or(Value::Null);
        Ok(json!({
            "items": media_val,
            "video_url": video_url.to_str().unwrap_or(""),
            "video": video_val,
        })
        .to_string())
    }

    // -----------------------------------------------------------------------
    // 3. `localization` drafts & `authoring` (W13 translation patches & JSON repair)
    // -----------------------------------------------------------------------

    /// Extract normalized per-locale content or text drafts from flat form key-value pairs via
    /// `effect_cms::localization`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on invalid JSON or empty locales.
    pub(crate) fn collect_localized_drafts_json(
        &self,
        form_pairs_json: &str,
        locales_csv: &str,
        field_prefix: &str,
        is_content: bool,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let raw: Value =
            serde_json::from_str(form_pairs_json).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some(obj) = raw.as_object() else {
            return Err(MandrillStatus::InvalidArg);
        };
        let locales: Vec<String> = locales_csv
            .split(',')
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty())
            .collect();
        if locales.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let mut decoded: BTreeMap<InputBytes, Vec<InputBytes>> = BTreeMap::new();
        for (k, v) in obj {
            if let Some(s) = v.as_str() {
                decoded.insert(InputBytes::from(k.as_str()), vec![InputBytes::from(s)]);
            }
        }
        let values = LocalizedFieldValues::from_decoded(decoded);
        if is_content {
            let drafts = collect_localized_content_drafts_from_values(
                Some(&values),
                &locales,
                None,
                None,
            );
            let out: Vec<Value> = drafts
                .iter()
                .map(|d| {
                    json!({
                        "language": d.lang,
                        "format": d.content_format,
                        "content": d.content,
                        "description": d.description,
                    })
                })
                .collect();
            Ok(Value::Array(out).to_string())
        } else {
            let drafts = collect_localized_text_drafts_from_values(
                Some(&values),
                &locales,
                field_prefix.trim(),
                None,
            );
            let out: Vec<Value> = drafts
                .iter()
                .map(|d| json!({ "language": d.lang, "value": d.description }))
                .collect();
            Ok(Value::Array(out).to_string())
        }
    }

    /// Serialize localized text drafts into the canonical description JSON via
    /// `effect_cms::localization::serialize_localized_text_draft_descriptions`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on invalid JSON.
    pub(crate) fn serialize_localized_descriptions(
        &self,
        drafts_json: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let raw: Value =
            serde_json::from_str(drafts_json).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some(arr) = raw.as_array() else {
            return Err(MandrillStatus::InvalidArg);
        };
        let drafts: Vec<LocalizedTextDraft> = arr
            .iter()
            .filter_map(Value::as_object)
            .map(|o| {
                let lang = {
                    let l = get_str(o, "language");
                    if l.is_empty() { get_str(o, "lang") } else { l }
                };
                let desc = {
                    let v = get_str(o, "value");
                    if v.is_empty() { get_str(o, "description") } else { v }
                };
                LocalizedTextDraft {
                    lang,
                    description: InputBytes::from(desc),
                    required: o.get("required").and_then(Value::as_bool).unwrap_or(false),
                }
            })
            .collect();
        Ok(serialize_localized_text_draft_descriptions(&drafts, None))
    }

    /// Parse localized text drafts from a stored description JSON via
    /// `effect_cms::localization::localized_text_drafts_from_description_json`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on empty `locales_csv` or invalid JSON.
    pub(crate) fn parse_localized_descriptions(
        &self,
        locales_csv: &str,
        raw_desc_json: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let locales: Vec<String> = locales_csv
            .split(',')
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty())
            .collect();
        if locales.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let max_depth = NonZeroUsize::new(locales.len().saturating_add(4))
            .ok_or(MandrillStatus::InternalDefect)?;
        let drafts = localized_text_drafts_from_description_json(
            &locales,
            raw_desc_json.as_bytes(),
            None,
            DescriptionJsonPolicy {
                max_nesting_depth: max_depth,
            },
        )
        .map_err(|_| MandrillStatus::InvalidArg)?;
        let out: Vec<Value> = drafts
            .iter()
            .map(|d| json!({ "language": d.lang, "value": d.description }))
            .collect();
        Ok(Value::Array(out).to_string())
    }

    /// Repair Markdown-fenced or malformed-escape translator provider output JSON via
    /// `effect_cms::authoring::parse_authoring_translation_fields_json`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] if the payload cannot be repaired into a JSON map.
    pub(crate) fn parse_authoring_fields_json(&self, raw: &str) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let parsed =
            parse_authoring_translation_fields_json(raw).map_err(|_| MandrillStatus::InvalidArg)?;
        let mut map = Map::new();
        for (k, v) in parsed {
            if let (Ok(ks), Ok(vs)) = (k.to_str(), v.to_str()) {
                map.insert(ks.to_owned(), Value::String(vs.to_owned()));
            }
        }
        Ok(Value::Object(map).to_string())
    }

    /// Build a Datastar SSE authoring translation signal patch (`status` / `failure` /
    /// `unavailable` / `translated`) via `effect_cms::authoring`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on invalid JSON or mode.
    pub(crate) fn build_authoring_sse_patch(
        &self,
        payload_json: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let root: Value =
            serde_json::from_str(payload_json).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some(obj) = root.as_object() else {
            return Err(MandrillStatus::InvalidArg);
        };
        let mode = get_str(obj, "mode");
        let status_text = get_str(obj, "status_text");
        let signals = AuthoringTranslationSignals {
            widget_key: {
                let s = get_str(obj, "widget_key");
                if s.is_empty() { String::from("localized") } else { s }
            },
            translation_available: {
                let s = get_str(obj, "available_signal");
                if s.is_empty() { String::from("translationAvailable") } else { s }
            },
            translating: {
                let s = get_str(obj, "busy_signal");
                if s.is_empty() { String::from("translating") } else { s }
            },
            status_text: {
                let s = get_str(obj, "status_signal");
                if s.is_empty() { String::from("translationStatusText") } else { s }
            },
        };

        let patch_map = match mode.as_str() {
            "unavailable" => authoring_translation_unavailable_patch(&signals, &status_text),
            "failure" => authoring_translation_failure_patch(&AuthoringTranslationPatchOptions {
                signals: signals.clone(),
                failed_status_text: status_text.clone(),
                ..AuthoringTranslationPatchOptions::default()
            }),
            "translated" => {
                let mut m = authoring_translation_status_patch(&signals, &status_text);
                if let Some(fields) = obj.get("translated_signals").and_then(Value::as_object) {
                    for (k, v) in fields {
                        if let Some(s) = v.as_str() {
                            m.insert(
                                k.clone(),
                                effect_cms::authoring::TranslationSignalValue::Text(s.to_owned()),
                            );
                        } else if let Some(b) = v.as_bool() {
                            m.insert(
                                k.clone(),
                                effect_cms::authoring::TranslationSignalValue::Bool(b),
                            );
                        }
                    }
                }
                m
            }
            _ => authoring_translation_status_patch(&signals, &status_text),
        };

        let mut sig_obj = Map::new();
        for (k, v) in patch_map {
            let jv = match v {
                effect_cms::authoring::TranslationSignalValue::Bool(b) => Value::Bool(b),
                effect_cms::authoring::TranslationSignalValue::Text(t) => Value::String(t),
            };
            sig_obj.insert(k, jv);
        }
        let json_str = if sig_obj.is_empty() {
            authoring_translation_fallback_signals_json(&signals, &status_text)
                .map_err(|_| MandrillStatus::ProtocolError)?
        } else {
            Value::Object(sig_obj).to_string()
        };
        Ok(format!(
            "event: datastar-patch-signals\ndata: signals {json_str}\n\n"
        ))
    }

    // -----------------------------------------------------------------------
    // 4. `queries`, `validation`, `commands`, & relation rules
    // -----------------------------------------------------------------------

    /// Tokenize a search query via `effect_cms::queries::search_tokens_with_options`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] if token limit is exceeded.
    pub(crate) fn tokenize_search(
        &self,
        query: &str,
        max_tokens: usize,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let opts = SearchTokenOptions {
            max_tokens: NonZeroUsize::new(max_tokens),
        };
        let tokens =
            search_tokens_with_options(query, &opts).map_err(|_| MandrillStatus::InvalidArg)?;
        Ok(serde_json::to_string(&tokens).unwrap_or_else(|_| String::from("[]")))
    }

    /// Compute a filter toggle URL via `effect_cms::queries::resource_filter_toggle_url`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on bad URI or parameters.
    pub(crate) fn filter_toggle_url(
        &self,
        current_url: &str,
        filter_key: &str,
        filter_param: &str,
        filter_mode: &str,
        value: &str,
        reset_page: bool,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let cancel =
            effect::Cancellation::try_new().map_err(|_| MandrillStatus::InternalDefect)?;
        let http_req = http::Request::builder()
            .uri(current_url)
            .body(Body::empty())
            .map_err(|_| MandrillStatus::InvalidArg)?;
        let req = Request::from_native(http_req, cancel).map_err(|_| MandrillStatus::InvalidArg)?;
        let def = ResourceFilterDefinition {
            key: ResourceFilterKey::new(filter_key.trim()),
            param: if filter_param.trim().is_empty() {
                filter_key.trim().to_owned()
            } else {
                filter_param.trim().to_owned()
            },
            mode: ResourceFilterMode::new(if filter_mode.trim().is_empty() {
                "single"
            } else {
                filter_mode.trim()
            }),
            ..ResourceFilterDefinition::default()
        };
        let base_path = current_url
            .split('?')
            .next()
            .unwrap_or(current_url)
            .to_owned();
        resource_filter_toggle_url(&FilterToggleURLOptions {
            request: Some(&req),
            base_path,
            definition: def,
            value: InputBytes::from(value.trim()),
            reset_page,
            sort_values: true,
            max_filter_values: None,
            max_query_segments: None,
        })
        .map_err(|_| MandrillStatus::InvalidArg)
    }

    /// Parse & validate a relation selection token against a registered [`ResourceRelationDescriptor`].
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] or [`MandrillStatus::InvalidArg`].
    pub(crate) fn parse_relation_selection_json(
        &self,
        resource_kind: &str,
        relation_name: &str,
        raw_token: &str,
    ) -> Result<String, MandrillStatus> {
        let desc = self.get_relation_descriptor(resource_kind, relation_name)?;
        let sel = parse_relation_selection(&desc, raw_token.trim())
            .map_err(|_| MandrillStatus::InvalidArg)?;
        let keys: Vec<Value> = sel
            .keys()
            .iter()
            .map(|k| {
                let val = if let Some(b) = k.string_value() {
                    Value::String(String::from_utf8_lossy(b).into_owned())
                } else if let Some(i) = k.int_value() {
                    json!(i)
                } else if let Some(b) = k.bool_value() {
                    Value::Bool(b)
                } else {
                    Value::Null
                };
                json!({ "field": k.field().as_str(), "value": val })
            })
            .collect();
        Ok(json!({
            "valid": sel.is_valid(),
            "target": sel.target().as_str(),
            "tag": sel.tag(),
            "identity": sel.identity(),
            "keys": keys,
        })
        .to_string())
    }

    /// Validate submitted relation rows against a registered [`ResourceRelationDescriptor`]
    /// (cardinality, min/max bounds, allowed operations, save mode, and selection syntax).
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] or [`MandrillStatus::InvalidArg`].
    pub(crate) fn validate_relation_rows_json(
        &self,
        resource_kind: &str,
        relation_name: &str,
        payload_json: &str,
    ) -> Result<String, MandrillStatus> {
        let desc = self.get_relation_descriptor(resource_kind, relation_name)?;
        let Some(rel_def) = desc.definition() else {
            return Err(MandrillStatus::InvalidConfig);
        };
        let root: Value =
            serde_json::from_str(payload_json).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some(obj) = root.as_object() else {
            return Err(MandrillStatus::InvalidArg);
        };
        let save_mode = get_str(obj, "save_mode");
        let rows = obj
            .get("rows")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let mut issues: Vec<Value> = Vec::new();

        if !save_mode.is_empty()
            && !rel_def.editor.save_mode.is_empty()
            && save_mode != rel_def.editor.save_mode
        {
            issues.push(json!({
                "row": Value::Null,
                "field": "save_mode",
                "code": "invalid_save_mode",
                "message": format!("expected save_mode `{}`", rel_def.editor.save_mode),
            }));
        }

        let mut kept_count: i64 = 0;
        for (idx, rv) in rows.iter().enumerate() {
            let row_idx = i64::try_from(idx).unwrap_or(0);
            let Some(ro) = rv.as_object() else {
                issues.push(json!({
                    "row": row_idx,
                    "field": "row",
                    "code": "invalid_row",
                    "message": "relation row must be an object",
                }));
                continue;
            };
            let op = get_str(ro, "operation");
            if !op.is_empty() && !desc.allows(&op) {
                issues.push(json!({
                    "row": row_idx,
                    "field": "operation",
                    "code": "operation_not_allowed",
                    "message": format!("relation `{relation_name}` does not allow operation `{op}`"),
                }));
            }
            let is_removal = !rel_def.editor.removal_operation.is_empty()
                && op == rel_def.editor.removal_operation;
            let token = get_str(ro, "selection");
            if let Err(err) = parse_relation_selection(&desc, &token) {
                issues.push(json!({
                    "row": row_idx,
                    "field": "selection",
                    "code": "invalid_selection",
                    "message": err.message(),
                }));
            } else if !is_removal {
                kept_count += 1;
            }
        }

        let single_card = matches!(
            rel_def.cardinality.as_str(),
            "one_to_one" | "belongs_to" | "has_one" | "many_to_one"
        );
        if single_card && kept_count > 1 {
            issues.push(json!({
                "row": Value::Null,
                "field": relation_name,
                "code": "cardinality_exceeded",
                "message": format!("relation `{relation_name}` allows at most 1 target"),
            }));
        }
        if !rel_def.optional && kept_count == 0 {
            issues.push(json!({
                "row": Value::Null,
                "field": relation_name,
                "code": "required",
                "message": format!("relation `{relation_name}` is required"),
            }));
        }
        if let Some(min_rows) = rel_def.editor.minimum
            && kept_count < min_rows
        {
            issues.push(json!({
                "row": Value::Null,
                "field": relation_name,
                "code": "below_minimum",
                "message": format!("relation `{relation_name}` requires at least {min_rows} row(s)"),
            }));
        }
        if let Some(max_rows) = rel_def.editor.maximum
            && kept_count > max_rows
        {
            issues.push(json!({
                "row": Value::Null,
                "field": relation_name,
                "code": "above_maximum",
                "message": format!("relation `{relation_name}` allows at most {max_rows} row(s)"),
            }));
        }

        Ok(json!({
            "valid": issues.is_empty(),
            "kept_count": kept_count,
            "issues": issues,
        })
        .to_string())
    }

    /// Validate a JSON payload against a built-in `effect_cms::validation` contract selector.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] if `selector` is unknown.
    pub(crate) fn validate_builtin_contract_json(
        &self,
        selector: &str,
        payload_json: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let sel = selector.trim();
        if !is_builtin_contract_selector(sel) {
            return Err(MandrillStatus::InvalidArg);
        }
        let payload_bound = payload_json.len().max(1);
        let nz = |n: usize| NonZeroUsize::new(n.max(1)).ok_or(MandrillStatus::InternalDefect);
        let policy = SchemaPolicy {
            parse: ParsePolicy {
                limits: ParseLimits {
                    bytes: nz(payload_bound)?,
                    depth: nz(64)?,
                    nodes: nz(payload_bound)?,
                    collection: nz(payload_bound)?,
                    issues: nz(128)?,
                },
                errors: SchemaErrorMode::Accumulate,
                unknown_fields: UnknownFields::Reject,
                duplicate_fields: DuplicateFields::Reject,
            },
            json_depth: nz(64)?,
            string_length: nz(payload_bound)?,
            integer_digits: nz(32)?,
            pattern_steps: nz(payload_bound.saturating_mul(16))?,
        };
        match validate_builtin_contract_serialized(sel, payload_json, policy) {
            Ok(()) => Ok(json!({ "valid": true, "issues": [] }).to_string()),
            Err(err) => {
                let issues: Vec<Value> = err
                    .issues()
                    .iter()
                    .map(|i| {
                        json!({
                            "code": i.code.as_str(),
                            "path": i.path,
                            "field": i.field,
                            "message": i.message,
                        })
                    })
                    .collect();
                // Also surface schema-issue projection helper cleanly when `issues` is empty.
                let final_issues = if issues.is_empty() {
                    let _ = builtin_contract_issues;
                    vec![json!({
                        "code": "invalid_request",
                        "path": "",
                        "field": "",
                        "message": err.to_string(),
                    })]
                } else {
                    issues
                };
                Ok(json!({ "valid": false, "issues": final_issues }).to_string())
            }
        }
    }

    /// Resolve mode-filtered submit actions for a registered resource (automatically appending
    /// `translate` when `def.widgets` is non-empty, matching `effect_cms::commands`).
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] if `resource_kind` is unregistered.
    pub(crate) fn resolve_actions_json(
        &self,
        resource_kind: &str,
        mode: &str,
        locale: &str,
    ) -> Result<String, MandrillStatus> {
        let def = self.get_definition(resource_kind)?;
        let mut raw_actions: Vec<ResourceAction> = if def.actions.is_empty() {
            vec![
                ResourceAction::new("create"),
                ResourceAction::new("update"),
                ResourceAction::new("delete"),
            ]
        } else {
            def.actions.to_vec()
        };
        if !def.widgets.is_empty()
            && !raw_actions
                .iter()
                .any(|a| a.as_str() == RESOURCE_ACTION_TRANSLATE)
        {
            raw_actions.push(ResourceAction::new(RESOURCE_ACTION_TRANSLATE));
        }
        let vms: Vec<SubmitActionVM> = raw_actions
            .into_iter()
            .map(|a| {
                let lbl = self.translate_key_value(locale, &format!("common.{}", a.as_str()));
                SubmitActionVM {
                    action: a,
                    label: lbl,
                }
            })
            .collect();
        let filtered = filter_submit_actions(vms, &ResourceViewMode::new(mode.trim()));
        let out: Vec<Value> = filtered
            .iter()
            .map(|a| json!({ "action": a.action.as_str(), "label": a.label }))
            .collect();
        Ok(Value::Array(out).to_string())
    }

    // -----------------------------------------------------------------------
    // 5. `temporal`: timezone, datetime, durations, short dates, temporal_status
    // -----------------------------------------------------------------------

    /// Validate an IANA time-zone identifier via `effect_cms::temporal::TemporalZone::iana`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] if `zone_name` is blank or unknown.
    pub(crate) fn validate_timezone(&self, zone_name: &str) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let zone = TemporalZone::iana(zone_name.trim()).ok_or(MandrillStatus::InvalidArg)?;
        Ok(zone.name().to_owned())
    }

    /// Normalize form date/time + IANA zone into stored `(utc_rfc3339, canonical_iana_zone)`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] when required fields are missing or invalid.
    pub(crate) fn normalize_datetime(
        &self,
        raw_date_time: &str,
        raw_time_zone: &str,
    ) -> Result<(String, String), MandrillStatus> {
        self.check_active()?;
        let (utc_text, canonical_zone, code) =
            normalize_date_time_form_values(raw_date_time, raw_time_zone);
        if code != DATE_TIME_VALIDATION_VALID {
            return Err(MandrillStatus::InvalidArg);
        }
        Ok((utc_text, canonical_zone))
    }

    /// Format a UNIX timestamp (seconds) in an explicit IANA time zone.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on unknown IANA zone.
    pub(crate) fn format_unix_timestamp(
        &self,
        unix_secs: i64,
        iana_zone: &str,
        include_time: bool,
        iso_date: bool,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let zone = TemporalZone::iana(iana_zone.trim()).ok_or(MandrillStatus::InvalidArg)?;
        if iso_date {
            Ok(format_date_iso(unix_secs, &zone))
        } else if include_time {
            Ok(format_date_time(unix_secs, &zone))
        } else {
            Ok(format_date(unix_secs, &zone))
        }
    }

    /// Format a stored date/time string localized for `iana_zone`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on unknown IANA zone or empty `date_time`.
    pub(crate) fn format_localized_datetime(
        &self,
        date_time: &str,
        iana_zone: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        if date_time.trim().is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let zone = TemporalZone::iana(iana_zone.trim()).ok_or(MandrillStatus::InvalidArg)?;
        Ok(format_localized_date_time_ctx(
            &BackgroundContext,
            date_time,
            zone.name(),
        ))
    }

    /// Format a stored date/time string as a localized short date via `format_localized_date_short_ctx`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on unknown IANA zone or empty `date_time`.
    pub(crate) fn format_localized_date_short(
        &self,
        date_time: &str,
        iana_zone: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        if date_time.trim().is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let zone = TemporalZone::iana(iana_zone.trim()).ok_or(MandrillStatus::InvalidArg)?;
        Ok(format_localized_date_short_ctx(
            &BackgroundContext,
            date_time,
            zone.name(),
        ))
    }

    /// Parse, normalize, break down, and format a duration expression via `effect_cms::temporal::duration`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] if the duration string is invalid.
    pub(crate) fn normalize_duration_json(&self, raw_value: &str) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let trimmed = raw_value.trim();
        let minutes = parse_duration_minutes(trimmed).ok_or(MandrillStatus::InvalidArg)?;
        let normalized = normalize_duration_value(trimmed).unwrap_or_default();
        let parts = breakdown_duration(minutes);
        let formatted = format_duration(&BackgroundContext::default(), &normalized);
        Ok(json!({
            "minutes": minutes,
            "normalized": normalized,
            "formatted": formatted,
            "days": parts.days,
            "hours": parts.hours,
            "rem_minutes": parts.minutes,
        })
        .to_string())
    }

    /// Classify an event/item schedule as `"upcoming"`, `"ongoing"`, or `"past"` via
    /// `effect_cms::temporal::temporal_status_at`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on empty/unparseable `start_rfc3339`.
    pub(crate) fn compute_temporal_status(
        &self,
        start_rfc3339: &str,
        duration_raw: &str,
        now_unix_secs: i64,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let now_dt = DateTime::<Utc>::from_timestamp(now_unix_secs, 0)
            .ok_or(MandrillStatus::InvalidArg)?;
        let now_inst = TemporalInstant::new(now_dt, TemporalZone::utc());
        let status = temporal_status_at(start_rfc3339.trim(), duration_raw.trim(), &now_inst)
            .ok_or(MandrillStatus::InvalidArg)?;
        Ok(status.to_owned())
    }

    // -----------------------------------------------------------------------
    // 6. `seo`: canonical URLs, full `SEOProps`, JSON-LD, filtered SEO, sitemaps & index
    // -----------------------------------------------------------------------

    /// Build a validated canonical URL from `origin`, `path`, and ordered query parameters.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] if `origin` does not start with `http://` or `https://`.
    pub(crate) fn build_canonical_url(
        &self,
        origin: &str,
        path: &str,
        query_pairs: &[(String, String)],
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let clean_origin = normalize_http_origin(origin)?;
        let clean_path = normalize_url_path(path);
        let mut out = format!("{clean_origin}{clean_path}");
        let mut first = true;
        for (k, v) in query_pairs {
            let key = k.trim();
            if key.is_empty() {
                continue;
            }
            out.push(if first { '?' } else { '&' });
            first = false;
            let _ = write!(
                out,
                "{}={}",
                utf8_percent_encode(key, QUERY_ENCODE_SET),
                utf8_percent_encode(v.trim(), QUERY_ENCODE_SET)
            );
        }
        Ok(out)
    }

    /// Build ordered `effect_cms::seo::Hreflang` alternates plus `x-default` for `locales`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on invalid origin or empty `locales`.
    pub(crate) fn build_hreflangs(
        &self,
        origin: &str,
        locales: &[String],
        default_locale: &str,
        path_suffix: &str,
    ) -> Result<Vec<Hreflang>, MandrillStatus> {
        self.check_active()?;
        let clean_origin = normalize_http_origin(origin)?;
        let suffix = path_suffix.trim_start_matches('/');
        let mut out = Vec::with_capacity(locales.len().saturating_add(1));
        for loc in locales {
            let tag = loc.trim();
            if tag.is_empty() {
                continue;
            }
            let url = if suffix.is_empty() {
                format!("{clean_origin}/{tag}")
            } else {
                format!("{clean_origin}/{tag}/{suffix}")
            };
            out.push(Hreflang {
                lang: tag.to_owned(),
                url,
            });
        }
        if out.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let def = default_locale.trim();
        if !def.is_empty() {
            let default_url = if suffix.is_empty() {
                format!("{clean_origin}/{def}")
            } else {
                format!("{clean_origin}/{def}/{suffix}")
            };
            out.push(Hreflang {
                lang: String::from("x-default"),
                url: default_url,
            });
        }
        Ok(out)
    }

    /// Render `effect_cms::seo::seo_head(props)` strictly via `effect_html`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::ProtocolError`] if HTML rendering fails.
    pub(crate) fn render_seo_head_html(&self, props: &SEOProps) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let fragment = seo_head(props);
        render_html_to_string(&fragment).map_err(|_| MandrillStatus::ProtocolError)
    }

    /// Render full `effect_cms::seo::SEOProps` from a JSON document (canonical URL, `og_image`,
    /// `page_type`, `locale`, `site_name`, `robots`, `keywords`, `twitter_card`, `jsonld_blocks`,
    /// `hreflangs`, `extra_meta`, `open_graph_meta`, `twitter_meta`).
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on bad JSON or [`MandrillStatus::ProtocolError`] on render error.
    pub(crate) fn render_seo_head_full_json(&self, props_json: &str) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let root: Value =
            serde_json::from_str(props_json).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some(obj) = root.as_object() else {
            return Err(MandrillStatus::InvalidArg);
        };
        let props = SEOProps {
            title: get_str(obj, "title"),
            description: get_str(obj, "description"),
            url: get_str(obj, "url"),
            image: get_str(obj, "image"),
            page_type: get_str(obj, "page_type"),
            locale: get_str(obj, "locale"),
            site_name: get_str(obj, "site_name"),
            robots: get_str(obj, "robots"),
            keywords: parse_string_array(obj, "keywords"),
            twitter_card: get_str(obj, "twitter_card"),
            jsonld_blocks: parse_string_array(obj, "jsonld_blocks"),
            hreflangs: obj
                .get("hreflangs")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(Value::as_object)
                        .map(|h| Hreflang {
                            lang: get_str(h, "lang"),
                            url: get_str(h, "url"),
                        })
                        .collect()
                })
                .unwrap_or_default(),
            extra_meta: parse_meta_tags(obj, "extra_meta"),
            open_graph_meta: parse_meta_tags(obj, "open_graph_meta"),
            twitter_meta: parse_meta_tags(obj, "twitter_meta"),
        };
        self.render_seo_head_html(&props)
    }

    /// Build Schema.org JSON-LD (`object`, `collection`, `item_list`, `collection_blocks`, `video`)
    /// via `effect_cms::seo::structured`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on invalid mode or JSON.
    pub(crate) fn build_json_ld(&self, kind: &str, payload_json: &str) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let root: Value =
            serde_json::from_str(payload_json).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some(obj) = root.as_object() else {
            return Err(MandrillStatus::InvalidArg);
        };
        match kind.trim() {
            "object" => {
                let schema_type = get_str(obj, "schema_type");
                let props = obj
                    .get("props")
                    .and_then(Value::as_object)
                    .cloned()
                    .unwrap_or_default();
                let video = obj.get("video").and_then(Value::as_object).map(parse_video);
                let trim_string = obj
                    .get("trim_string")
                    .and_then(Value::as_bool)
                    .unwrap_or(true);
                Ok(schema_object_json_ld(SchemaObjectJSONLDInput {
                    schema_type,
                    props,
                    video,
                    trim_string,
                }))
            }
            "collection" => Ok(collection_page_json_ld(
                &get_str(obj, "name"),
                &get_str(obj, "description"),
                &get_str(obj, "url"),
                obj.get("count").and_then(Value::as_i64).unwrap_or(0),
            )),
            "item_list" => {
                let entries = parse_item_list_entries(obj);
                Ok(item_list_json_ld(&get_str(obj, "name"), &get_str(obj, "url"), &entries))
            }
            "collection_blocks" => {
                let entries = parse_item_list_entries(obj);
                let blocks = collection_list_json_ld_blocks(
                    &get_str(obj, "name"),
                    &get_str(obj, "description"),
                    &get_str(obj, "url"),
                    obj.get("count").and_then(Value::as_i64).unwrap_or(0),
                    &entries,
                );
                Ok(serde_json::to_string(&blocks).unwrap_or_else(|_| String::from("[]")))
            }
            "video" => {
                let v = parse_video(obj);
                let ld = video_object_json_ld(Some(&v));
                let og = video_open_graph_meta(Some(&v));
                let tw_card = video_twitter_card(Some(&v));
                let tw_meta = video_twitter_meta(Some(&v));
                Ok(json!({
                    "json_ld": ld,
                    "twitter_card": tw_card,
                    "open_graph_meta": og,
                    "twitter_meta": tw_meta,
                })
                .to_string())
            }
            _ => Err(MandrillStatus::InvalidArg),
        }
    }

    /// Compute filtered-list SEO policy (robots `index,follow` vs `noindex,follow`, canonical URL,
    /// hreflangs) strictly honoring the registered `ResourceSEODefinition`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] or [`MandrillStatus::InvalidArg`].
    pub(crate) fn compute_filtered_list_seo_json(
        &self,
        resource_kind: &str,
        payload_json: &str,
    ) -> Result<String, MandrillStatus> {
        let def = self.get_definition(resource_kind)?;
        let root: Value =
            serde_json::from_str(payload_json).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some(obj) = root.as_object() else {
            return Err(MandrillStatus::InvalidArg);
        };
        let origin = get_str(obj, "origin");
        let path = get_str(obj, "path");
        let has_filters = obj
            .get("has_filters")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let indexable = if has_filters {
            def.seo.indexable_filtered_list
        } else {
            def.seo.indexable_list
        };
        let robots = if indexable {
            "index,follow"
        } else {
            "noindex,follow"
        };
        let query_pairs: Vec<(String, String)> = if indexable {
            obj.get("query")
                .and_then(Value::as_object)
                .map(|m| {
                    m.iter()
                        .filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_owned())))
                        .collect()
                })
                .unwrap_or_default()
        } else {
            Vec::new()
        };
        let canonical = self.build_canonical_url(&origin, &path, &query_pairs)?;
        let locales = parse_string_array(obj, "locales");
        let default_locale = get_str(obj, "default_locale");
        let hreflangs = if locales.is_empty() {
            Vec::new()
        } else {
            self.build_hreflangs(&origin, &locales, &default_locale, &path)?
        };
        Ok(json!({
            "indexable": indexable,
            "robots": robots,
            "canonical_url": canonical,
            "page_type": def.seo.page_type.as_str(),
            "hreflangs": hreflangs.iter().map(|h| json!({"lang": h.lang, "url": h.url})).collect::<Vec<_>>(),
        })
        .to_string())
    }

    /// Build a strictly XML-escaped Sitemap 0.9 document (`<urlset>`) with optional `changefreq`,
    /// `priority`, and `xhtml:link` hreflang alternates.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on non-HTTP(S) URLs, invalid `changefreq`, or
    /// out-of-range priority.
    pub(crate) fn build_sitemap_xml(
        &self,
        entries: &[CmsSitemapEntryInput],
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let has_alternates = entries.iter().any(|e| !e.alternates.is_empty());
        let mut xml = String::new();
        xml.push_str("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
        if has_alternates {
            xml.push_str(
                "<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\" \
                 xmlns:xhtml=\"http://www.w3.org/1999/xhtml\">\n",
            );
        } else {
            xml.push_str("<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n");
        }

        for entry in entries {
            let loc = entry.loc.trim();
            if !(loc.starts_with("http://") || loc.starts_with("https://")) {
                return Err(MandrillStatus::InvalidArg);
            }
            xml.push_str("  <url>\n    <loc>");
            push_xml_escaped(&mut xml, loc);
            xml.push_str("</loc>\n");

            if let Some(raw_lastmod) = &entry.lastmod {
                let norm = normalize_sitemap_lastmod(raw_lastmod);
                if !norm.is_empty() {
                    xml.push_str("    <lastmod>");
                    push_xml_escaped(&mut xml, &norm);
                    xml.push_str("</lastmod>\n");
                }
            }
            if let Some(raw_freq) = &entry.changefreq {
                let freq = raw_freq.trim();
                if !freq.is_empty() {
                    if !matches!(
                        freq,
                        "always" | "hourly" | "daily" | "weekly" | "monthly" | "yearly" | "never"
                    ) {
                        return Err(MandrillStatus::InvalidArg);
                    }
                    xml.push_str("    <changefreq>");
                    xml.push_str(freq);
                    xml.push_str("</changefreq>\n");
                }
            }
            if let Some(prio) = entry.priority {
                if !prio.is_finite() || !(0.0..=1.0).contains(&prio) {
                    return Err(MandrillStatus::InvalidArg);
                }
                let _ = writeln!(xml, "    <priority>{prio:.1}</priority>");
            }
            for alt in &entry.alternates {
                let lang = alt.lang.trim();
                let href = alt.url.trim();
                if lang.is_empty() || !(href.starts_with("http://") || href.starts_with("https://"))
                {
                    return Err(MandrillStatus::InvalidArg);
                }
                xml.push_str("    <xhtml:link rel=\"alternate\" hreflang=\"");
                push_xml_escaped(&mut xml, lang);
                xml.push_str("\" href=\"");
                push_xml_escaped(&mut xml, href);
                xml.push_str("\"/>\n");
            }
            xml.push_str("  </url>\n");
        }
        xml.push_str("</urlset>\n");
        Ok(xml)
    }

    /// Build a rich Sitemap 0.9 XML document from JSON entries carrying per-URL `loc`, `lastmod`,
    /// `changefreq`, `priority`, and `alternates`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on invalid JSON or entry attributes.
    pub(crate) fn build_sitemap_entries_json_xml(
        &self,
        entries_json: &str,
    ) -> Result<String, MandrillStatus> {
        let raw: Value =
            serde_json::from_str(entries_json).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some(arr) = raw.as_array() else {
            return Err(MandrillStatus::InvalidArg);
        };
        let mut entries = Vec::with_capacity(arr.len());
        for v in arr {
            let Some(o) = v.as_object() else {
                return Err(MandrillStatus::InvalidArg);
            };
            let alternates = o
                .get("alternates")
                .and_then(Value::as_array)
                .map(|al| {
                    al.iter()
                        .filter_map(Value::as_object)
                        .map(|h| Hreflang {
                            lang: get_str(h, "lang"),
                            url: get_str(h, "url"),
                        })
                        .collect()
                })
                .unwrap_or_default();
            entries.push(CmsSitemapEntryInput {
                loc: get_str(o, "loc"),
                lastmod: o.get("lastmod").and_then(Value::as_str).map(str::to_owned),
                changefreq: o
                    .get("changefreq")
                    .and_then(Value::as_str)
                    .map(str::to_owned),
                priority: o.get("priority").and_then(Value::as_f64),
                alternates,
            });
        }
        self.build_sitemap_xml(&entries)
    }

    /// Build a Sitemap Index (`<sitemapindex>`) across all registered SEO-enabled CMS resources
    /// using `effect_cms::seo::write_sitemap_index` (and optional origin prefix).
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] or [`MandrillStatus::ProtocolError`] on failure.
    pub(crate) fn build_sitemap_index_xml(
        &self,
        origin: &str,
        max_entries: usize,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let clean_origin = normalize_http_origin(origin)?;
        let cap = NonZeroUsize::new(max_entries).ok_or(MandrillStatus::InvalidArg)?;
        let specs = self.list_resources()?;
        let mut xml = String::new();
        xml.push_str("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
        xml.push_str("<sitemapindex xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n");
        let mut count = 0usize;
        for spec in &specs {
            if count >= cap.get() {
                break;
            }
            if let Ok(def) = self.get_definition(&spec.kind)
                && def.sitemap.enabled
            {
                let route_path = if def.sitemap.route_name.is_empty() {
                    format!("/sitemap-{}.xml", spec.kind)
                } else {
                    normalize_url_path(&def.sitemap.route_name)
                };
                xml.push_str("  <sitemap>\n    <loc>");
                push_xml_escaped(&mut xml, &format!("{clean_origin}{route_path}"));
                xml.push_str("</loc>\n  </sitemap>\n");
                count += 1;
            }
        }
        xml.push_str("</sitemapindex>\n");
        Ok(xml)
    }
}

/// Render a single `[[callout ...]]`, `[[cta ...]]`, or `[[link ...]]` token via `effect_cms::content::presentation`.
fn render_single_shortcode(
    token_body: &str,
    link_targets: &HashMap<String, (String, String)>,
) -> Result<String, MandrillStatus> {
    let mut parts = token_body.splitn(2, char::is_whitespace);
    let name = parts.next().unwrap_or("").trim().to_ascii_lowercase();
    let args_raw = parts.next().unwrap_or("").trim();
    let args = parse_shortcode_attrs(args_raw);
    let node = match name.as_str() {
        "callout" => render_callout_shortcode_html(
            args.get("tone").map_or("", String::as_str),
            args.get("title").map_or("", String::as_str),
            args.get("body").map_or("", String::as_str),
        ),
        "cta" => render_cta_shortcode_html(
            args.get("title").map_or("", String::as_str),
            args.get("body").map_or("", String::as_str),
            args.get("href").map_or("", String::as_str),
            args.get("label").map_or("", String::as_str),
        ),
        "link" => {
            let key = args
                .get("ref")
                .or_else(|| args.get("slug"))
                .or_else(|| args.get("id"))
                .map_or("", String::as_str);
            let (def_label, def_href) = link_targets
                .get(key)
                .map_or(("", ""), |(l, h)| (l.as_str(), h.as_str()));
            let href = args
                .get("href")
                .map(String::as_str)
                .filter(|s| !s.is_empty())
                .unwrap_or(def_href);
            let label = args
                .get("label")
                .map(String::as_str)
                .filter(|s| !s.is_empty())
                .unwrap_or(def_label);
            render_shortcode_link_html(label, href)
        }
        _ => return Ok(format!("[[{token_body}]]")),
    };
    render_html_to_string(&node).map_err(|_| MandrillStatus::ProtocolError)
}

/// Parse `key="value"` or `key=value` attributes inside a shortcode token.
fn parse_shortcode_attrs(input: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    let bytes = input.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        let k_start = i;
        while i < bytes.len() && bytes[i] != b'=' && !bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        let key = input[k_start..i].trim().to_ascii_lowercase();
        if key.is_empty() || i >= bytes.len() || bytes[i] != b'=' {
            while i < bytes.len() && !bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            continue;
        }
        i += 1; // skip '='
        let val = if i < bytes.len() && bytes[i] == b'"' {
            i += 1;
            let v_start = i;
            while i < bytes.len() && bytes[i] != b'"' {
                i += 1;
            }
            let s = input[v_start..i].to_owned();
            if i < bytes.len() {
                i += 1;
            }
            s
        } else {
            let v_start = i;
            while i < bytes.len() && !bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            input[v_start..i].to_owned()
        };
        out.insert(key, val);
    }
    out
}

fn get_str(obj: &Map<String, Value>, key: &str) -> String {
    obj.get(key)
        .and_then(Value::as_str)
        .map(|s| s.trim().to_owned())
        .unwrap_or_default()
}

fn parse_string_array(obj: &Map<String, Value>, key: &str) -> Vec<String> {
    obj.get(key)
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty())
                .collect()
        })
        .unwrap_or_default()
}

fn parse_meta_tags(obj: &Map<String, Value>, key: &str) -> Vec<MetaTag> {
    obj.get(key)
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_object)
                .map(|m| MetaTag {
                    name: get_str(m, "name"),
                    property: get_str(m, "property"),
                    content: get_str(m, "content"),
                })
                .collect()
        })
        .unwrap_or_default()
}

fn parse_video(obj: &Map<String, Value>) -> StructuredVideo {
    StructuredVideo {
        title: get_str(obj, "title"),
        description: get_str(obj, "description"),
        url: get_str(obj, "url"),
        thumbnail_url: get_str(obj, "thumbnail_url"),
        published_at: get_str(obj, "published_at"),
        duration_seconds: obj.get("duration_seconds").and_then(Value::as_i64).unwrap_or(0),
        width: obj.get("width").and_then(Value::as_i64).unwrap_or(0),
        height: obj.get("height").and_then(Value::as_i64).unwrap_or(0),
    }
}

fn parse_item_list_entries(obj: &Map<String, Value>) -> Vec<ItemListEntry> {
    obj.get("entries")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_object)
                .map(|e| ItemListEntry {
                    position: e.get("position").and_then(Value::as_i64).unwrap_or(0),
                    url: get_str(e, "url"),
                    name: get_str(e, "name"),
                })
                .collect()
        })
        .unwrap_or_default()
}

/// Validate and normalize an HTTP(S) origin (`http://host[:port]` or `https://host[:port]`).
fn normalize_http_origin(origin: &str) -> Result<String, MandrillStatus> {
    let trimmed = origin.trim().trim_end_matches('/');
    let rest = trimmed
        .strip_prefix("https://")
        .or_else(|| trimmed.strip_prefix("http://"))
        .ok_or(MandrillStatus::InvalidArg)?;
    if rest.is_empty() || rest.contains('/') || rest.contains('?') || rest.contains('#') {
        return Err(MandrillStatus::InvalidArg);
    }
    Ok(trimmed.to_owned())
}

/// Normalize a URL path to always begin with `/` and collapse empty paths to `/`.
#[must_use]
fn normalize_url_path(path: &str) -> String {
    let trimmed = path.trim();
    if trimmed.is_empty() || trimmed == "/" {
        String::from("/")
    } else if trimmed.starts_with('/') {
        trimmed.to_owned()
    } else {
        format!("/{trimmed}")
    }
}

/// XML-escape text content or attribute value per XML 1.0 specification.
fn push_xml_escaped(dst: &mut String, input: &str) {
    for ch in input.chars() {
        match ch {
            '&' => dst.push_str("&amp;"),
            '<' => dst.push_str("&lt;"),
            '>' => dst.push_str("&gt;"),
            '"' => dst.push_str("&quot;"),
            '\'' => dst.push_str("&apos;"),
            _ => dst.push(ch),
        }
    }
}
