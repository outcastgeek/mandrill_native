//! Media assets: asset/form/list values, consumer store contracts, preparation
//! options, normalization and the default media resource declaration.
//!
//! # Consumer-owned persistence
//!
//! [`MediaAssetStore`] and [`ContentMediaAttachmentStore`] are consumer-supplied
//! capabilities. Their methods return lazy effects; the CMS never creates a table,
//! SQL statement, schema, migration, pool, connection, backend or storage lifecycle.
//!
//! # Nullability and mutation
//!
//! A single-asset lookup is nullable and a list result may be absent. Create and
//! update receive a shared mutable asset handle, so the consumer store can assign an
//! identity or fields that remain visible after the effect completes, without a
//! borrowed reference crossing an asynchronous boundary.
//!
//! # Scope
//!
//! This foundation owns records, vocabularies, normalization, record preparation and
//! default definitions. Media forms, routes, runtime flows, presentation and demo
//! behavior are later production work. No HTML is produced here.
//!
//! The owner also projects stored asset and attachment records into presented
//! attachment items and exposes the store-backed owner attachment listing and
//! replacement adapters. Those adapters invoke the media attachment workflow over
//! the supplied stores; they open no store of their own.

use crate::commands::InputBytes;
use std::sync::Arc;

use crate::content::PreparedCmsContent;
use effect::memory::MemoryError;
use effect::{Effect, effect, effect_sync, effect_try_sync};

use crate::attachments::{MediaAttachmentFormItem, MediaAttachmentStoreRecord, media_shortcode};

use super::attachmentflow::{
    MediaAttachmentAssetLoader, MediaAttachmentItemBuilder, MediaAttachmentItemLoader,
    MediaAttachmentListOptions, MediaAttachmentReplaceOptions, MediaAttachmentRowBuilder,
    MediaAttachmentRowLister, MediaAttachmentRowReplacer, PreparedAttachmentReplaceOptions,
    PreparedAttachmentRowBuilder, PreparedAttachmentRowReplacer, PreparedAttachmentRows,
    list_media_attachment_form_items, list_prepared_admitted,
    list_prepared_media_attachment_form_items, replace_media_attachments_from_request,
    replace_prepared_media_attachments_from_request, reserve_attachment_list,
};

/// The default media resource declaration.
mod definition;
/// Media asset form input parsing and defaults.
mod form;
/// Media asset records, preparation options and consumer store contracts.
mod model;
pub(crate) use model::checked_media_capture;
/// Media asset normalization and form/record preparation.
mod normalize;
/// URL components needed by media classification and provider inference.
mod url;

pub use self::definition::{
    MediaResourceDefinitionOptions, default_media_resource_dashboard_actions,
    default_media_resource_filters, default_media_resource_form_definition,
    default_media_resource_list_definition, new_media_resource_definition,
};
pub(crate) use self::form::media_request_form;
pub use self::form::{
    default_media_asset_form_input, media_asset_form_input_from_form,
    media_asset_form_input_from_prepared_form, media_asset_form_input_from_prepared_request,
    media_asset_form_input_from_record, media_asset_form_input_from_request,
};
pub use self::model::{
    ContentMediaAttachmentStore, MEDIA_KIND_DOCUMENT, MEDIA_KIND_IMAGE, MEDIA_KIND_VIDEO,
    MEDIA_SORT_ALPHA, MEDIA_SORT_NEWEST, MEDIA_SORT_OLDEST, MEDIA_SOURCE_KIND_EMBED,
    MEDIA_SOURCE_KIND_REMOTE, MEDIA_SOURCE_KIND_UPLOAD, MEDIA_STATUS_ARCHIVED, MEDIA_STATUS_DRAFT,
    MEDIA_STATUS_READY, MediaAssetEditUrl, MediaAssetFormInput, MediaAssetIdGenerator,
    MediaAssetListResult, MediaAssetNowUnix, MediaAssetRecord, MediaAssetStore,
    MediaAssetURLResolver, MediaStoreAttachmentOptions, PreparedMediaAttachmentStoreRecord,
};
pub use self::normalize::{
    apply_media_asset_form_record, media_looks_renderable_as_image, normalize_media_asset_ids,
    normalize_media_asset_store_record, normalize_media_kind, normalize_media_provider_name,
    normalize_media_query, normalize_media_source_kind, normalize_media_status,
    parse_optional_positive_int, parse_positive_int,
    prepare_media_attachment_store_records_for_replace, prepare_record_for_create,
    prepare_record_for_update, record_from_form, resolve_media_asset_form_provider,
    resolve_media_provider, validate_media_asset_url,
};
pub(crate) use self::normalize::{prepare_record_for_create_sync, prepare_record_for_update_sync};

/// Project shortcode assets in their stored order.
///
/// # Errors
/// Returns [`crate::media::MediaError::Overflow`] if an item index exceeds `i64::MAX`.
pub fn media_shortcode_items_from_result(
    result: Option<&MediaAssetListResult>,
    role: &str,
    image_kind: &str,
    resolve: Option<&MediaAssetURLResolver>,
    edit_url: &(dyn Fn(&MediaAssetRecord) -> String + Send + Sync),
) -> Result<Vec<MediaAttachmentFormItem>, crate::media::MediaError> {
    let Some(result) = result else {
        return Ok(Vec::new());
    };
    let mut items = Vec::with_capacity(result.items.len());
    for (index, asset) in result.items.iter().enumerate() {
        let id = asset.id.trim();
        if id.is_empty() {
            continue;
        }
        let record = MediaAttachmentStoreRecord {
            id: id.to_owned().into(),
            media_asset_id: id.to_owned().into(),
            role: role.to_owned().into(),
            ..MediaAttachmentStoreRecord::default()
        };
        if let Some(item) = media_attachment_form_item_from_records(
            index,
            asset,
            &record,
            &edit_url(asset),
            image_kind,
            resolve,
        )? {
            items.push(item);
        }
    }
    Ok(items)
}

/// Resolve an asset's primary URL.
///
/// A nonblank CDN URL wins; otherwise the source URL is passed through the optional
/// resolver and trimmed. With no resolver the trimmed source URL is returned.
#[must_use]
pub fn media_asset_primary_url(
    asset: &MediaAssetRecord,
    resolve: Option<&MediaAssetURLResolver>,
) -> InputBytes {
    let cdn_url = asset.cdn_url.trim();
    if !cdn_url.is_empty() {
        return cdn_url;
    }
    resolve_media_asset_url(resolve, &asset.url)
}

/// Resolve an asset's thumbnail URL.
///
/// A nonblank thumbnail that resolves to an image URL wins. Otherwise an asset whose
/// trimmed kind matches the supplied image kind (ASCII case-insensitive) uses its
/// primary URL; every other asset has no thumbnail.
#[must_use]
pub fn media_asset_thumbnail_url(
    asset: &MediaAssetRecord,
    image_kind: &str,
    resolve: Option<&MediaAssetURLResolver>,
) -> InputBytes {
    let thumbnail_url = asset.thumbnail_url.trim();
    if !thumbnail_url.is_empty() {
        let thumbnail = resolve_media_asset_url(resolve, &thumbnail_url);
        if media_looks_renderable_as_image(&thumbnail) {
            return thumbnail;
        }
    }
    if asset.kind.trim().eq_ignore_ascii_case(image_kind.trim()) {
        return media_asset_primary_url(asset, resolve);
    }
    InputBytes::default()
}

/// Resolve an asset's preview URL.
///
/// The thumbnail URL wins when it is nonblank; otherwise an asset whose trimmed kind
/// matches the supplied image kind uses its primary URL, and every other asset has no
/// preview URL.
#[must_use]
pub fn media_asset_preview_url(
    asset: &MediaAssetRecord,
    image_kind: &str,
    resolve: Option<&MediaAssetURLResolver>,
) -> InputBytes {
    let preview = media_asset_thumbnail_url(asset, image_kind, resolve);
    if !preview.is_empty() {
        return preview;
    }
    if asset.kind.trim().eq_ignore_ascii_case(image_kind.trim()) {
        return media_asset_primary_url(asset, resolve);
    }
    InputBytes::default()
}

/// Resolve an asset's display name.
///
/// The trimmed title wins, then the trimmed provider name, then the trimmed source
/// URL.
#[must_use]
pub fn media_asset_display_name(asset: &MediaAssetRecord) -> InputBytes {
    first_non_blank(&[
        asset.title.clone(),
        asset.provider.clone(),
        asset.url.clone(),
    ])
}

/// Build one presented attachment item from an asset and an attachment row.
///
/// A blank trimmed asset identity yields `Ok(None)`. Every text field is trimmed, the
/// resolved URLs use the supplied resolver, the title and alternative text use the
/// existing first-nonblank precedence, and the shortcode text is derived from the
/// asset identity and stored role. A blank row identity receives
/// `<asset identity>-<index>` as its form key.
///
/// # Errors
/// Returns [`crate::media::MediaError::Overflow`] if `index` exceeds `i64::MAX`.
pub fn media_attachment_form_item_from_records(
    index: usize,
    asset: &MediaAssetRecord,
    attachment: &MediaAttachmentStoreRecord,
    edit_url: &str,
    image_kind: &str,
    resolve: Option<&MediaAssetURLResolver>,
) -> Result<Option<MediaAttachmentFormItem>, crate::media::MediaError> {
    if asset.id.trim().is_empty() {
        return Ok(None);
    }
    let position = i64::try_from(index)
        .map_err(|_| crate::media::MediaError::Overflow("attachment position"))?;
    let mut item = MediaAttachmentFormItem {
        key: attachment.id.trim(),
        position,
        asset_id: asset.id.trim().to_owned().into(),
        kind: asset.kind.trim().to_owned(),
        role: attachment.role.trim(),
        status: asset.status.trim().to_owned(),
        title: first_non_blank(&[
            asset.title.clone(),
            attachment.title_override.clone(),
            media_asset_display_name(asset),
        ]),
        description: asset.description.trim(),
        provider: asset.provider.trim(),
        url: asset.url.trim(),
        thumbnail_url: asset.thumbnail_url.trim(),
        resolved_url: media_asset_primary_url(asset, resolve),
        resolved_thumbnail: media_asset_thumbnail_url(asset, image_kind, resolve),
        alt: first_non_blank(&[attachment.alt_override.clone(), asset.alt.clone()]),
        title_override: attachment.title_override.trim(),
        caption: attachment.caption.trim(),
        alt_override: attachment.alt_override.trim(),
        shortcode: media_shortcode(&asset.id, &attachment.role),
        edit_url: edit_url.trim().to_owned(),
    };
    if item.key.is_empty() {
        item.key = InputBytes::from([asset.id.as_bytes(), format!("-{index}").as_bytes()].concat());
    }
    Ok(Some(item))
}

/// List one owner's stored attachments as presented items.
///
/// A blank owner identity or an absent asset or attachment store yields an empty
/// result. Otherwise the owner's rows are listed, converted to attachment records,
/// resolved by identity and projected through
/// [`media_attachment_form_item_from_records`]. Rows whose conversion is absent,
/// whose trimmed asset identity is blank, or whose asset is absent from the lookup
/// are skipped rather than failing the listing.
pub fn list_media_attachment_form_items_from_store<E, R>(
    options: &MediaStoreAttachmentOptions<E, R>,
) -> Effect<Vec<MediaAttachmentFormItem>, E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    if options.assets.is_none()
        || options.attachments.is_none()
        || options.owner_content_id.is_empty()
    {
        return effect_sync! { body: Vec::new };
    }
    match store_list_options(options) {
        Ok(options) => list_media_attachment_form_items(options),
        Err(error) => effect::effect_die! {defect:effect::Defect::from(error),},
    }
}

fn store_list_options<E, R>(
    options: &MediaStoreAttachmentOptions<E, R>,
) -> Result<
    MediaAttachmentListOptions<MediaAssetRecord, MediaAttachmentStoreRecord, E, R>,
    MemoryError,
>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let kind = options.owner_type.clone();
    let owner = options.owner_content_id.clone();
    let list_rows = options.attachments.as_ref().map(|attachments| {
        let attachments = attachments.clone();
        Arc::new(move || attachments.list_by_owner(kind.clone(), owner.clone()))
            as MediaAttachmentRowLister<MediaAttachmentStoreRecord, E, R>
    });
    let load_assets_by_id = options.assets.as_ref().map(|assets| {
        let assets = assets.clone();
        Arc::new(move |ids| assets.get_by_ids(ids))
            as MediaAttachmentAssetLoader<MediaAssetRecord, E, R>
    });
    Ok(MediaAttachmentListOptions {
        owner_content_id: options.owner_content_id.clone(),
        list_rows,
        row_record: Some(Arc::new(|row| {
            (!row.media_asset_id.is_empty()).then_some(row)
        })),
        load_assets_by_id,
        build_item: Some(store_media_attachment_item_builder(options)?),
    })
}

/// List the owner's attachments with the grouped CMS workspace and existing stores.
pub fn list_prepared_media_attachment_form_items_from_store<E, R>(
    options: &MediaStoreAttachmentOptions<E, R>,
    memory: &PreparedCmsContent,
    on_memory: impl Fn(MemoryError) -> E + Send + Sync + 'static,
) -> Effect<PreparedAttachmentRows<MediaAttachmentFormItem>, E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let options = match store_list_options(options) {
        Ok(options) => options,
        Err(error) => return effect::effect_fail! {error:on_memory(error),},
    };
    list_prepared_media_attachment_form_items(
        options,
        memory.attachment_records.clone(),
        memory.attachment_items.clone(),
        memory.attachment_metadata,
        on_memory,
    )
}

/// Replace one owner's stored attachments from the request form selection.
///
/// An absent asset or attachment store yields an empty result without reading the
/// request. Otherwise every collected input becomes one stored attachment record,
/// the records replace the owner's rows in one store call (including an empty
/// batch), and a successful replacement loads the owner's presented items through
/// [`list_media_attachment_form_items_from_store`]. A replacement or final-load
/// failure is returned unchanged. The caller supplies an initialized form when one
/// exists; this workflow does not parse the request.
pub fn replace_media_attachments_from_store_request<E, R>(
    options: &MediaStoreAttachmentOptions<E, R>,
) -> Effect<Vec<MediaAttachmentFormItem>, E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let (Some(_assets), Some(attachments)) = (options.assets.clone(), options.attachments.clone())
    else {
        return effect_sync! { body: Vec::new };
    };
    let owner_type = options.owner_type.clone();
    let owner_content_id = options.owner_content_id.clone();
    let replace_rows: MediaAttachmentRowReplacer<MediaAttachmentStoreRecord, E, R> =
        Arc::new(move |rows| {
            attachments.replace_by_owner(owner_type.clone(), owner_content_id.clone(), rows)
        });
    let build_row: MediaAttachmentRowBuilder<MediaAttachmentStoreRecord> = Arc::new(|input| {
        Some(MediaAttachmentStoreRecord {
            id: InputBytes::default(),
            media_asset_id: input.asset_id,
            role: input.role,
            title_override: input.title_override,
            caption: input.caption,
            alt_override: input.alt_override,
        })
    });
    let list_options = match options.try_clone() {
        Ok(options) => options,
        Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
    };
    let load_replaced_items: MediaAttachmentItemLoader<E, R> =
        Arc::new(move || list_media_attachment_form_items_from_store(&list_options));
    replace_media_attachments_from_request(MediaAttachmentReplaceOptions {
        request: match options
            .request
            .as_ref()
            .map(effect_server::Request::try_clone)
            .transpose()
        {
            Ok(request) => request,
            Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
        },
        form: options.form.clone(),
        normalize_role: options.normalize_role.clone(),
        build_row: Some(build_row),
        replace_rows: Some(replace_rows),
        load_replaced_items: Some(load_replaced_items),
    })
}

/// Reserve all local replacement and presentation storage before calling the existing stores.
pub fn replace_prepared_media_attachments_from_store_request<E, R>(
    options: &MediaStoreAttachmentOptions<E, R>,
    memory: &PreparedCmsContent,
    on_memory: impl Fn(MemoryError) -> E + Send + Sync + 'static,
) -> Effect<PreparedAttachmentRows<MediaAttachmentFormItem>, E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let (Some(_assets), Some(attachments)) = (options.assets.clone(), options.attachments.clone())
    else {
        return list_prepared_media_attachment_form_items_from_store(options, memory, on_memory);
    };
    let on_memory = Arc::new(on_memory);
    let kind = options.owner_type.clone();
    let owner = options.owner_content_id.clone();
    let replace: PreparedAttachmentRowReplacer<MediaAttachmentStoreRecord, E, R> =
        Arc::new(move |rows| {
            let rows = effect_sync! { once; body: move || rows, };
            let attachments = attachments.clone();
            let kind = kind.clone();
            let owner = owner.clone();
            effect! {
                let rows = rows.clone();
                let attachments = attachments.clone();
                let kind = kind.clone();
                let owner = owner.clone();
                let mut rows = rows?;
                attachments.replace_by_owner(kind, owner, rows.take_consumer_rows())?;
                drop(rows);
            }
        });
    let build: PreparedAttachmentRowBuilder<MediaAttachmentStoreRecord> = Arc::new(|row| {
        Some(MediaAttachmentStoreRecord {
            id: InputBytes::default(),
            media_asset_id: InputBytes::from(row.asset_id),
            role: InputBytes::from(row.role),
            title_override: InputBytes::from(row.title_override),
            caption: InputBytes::from(row.caption),
            alt_override: InputBytes::from(row.alt_override),
        })
    });
    let replace_error = on_memory.clone();
    let replace = replace_prepared_media_attachments_from_request(
        PreparedAttachmentReplaceOptions {
            request: match options
                .request
                .as_ref()
                .map(effect_server::Request::try_clone)
                .transpose()
            {
                Ok(request) => request,
                Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
            },
            form: options.form.clone(),
            normalize_role: options.normalize_role.clone(),
            inputs: memory.attachments.clone(),
            rows: memory.attachment_replacements.clone(),
            build_row: Some(build),
            replace_rows: Some(replace),
            load_replaced_items: None,
        },
        move |error| replace_error(error),
    );
    let records = memory.attachment_records.clone();
    let items = memory.attachment_items.clone();
    let list_error = on_memory.clone();
    let admit = effect_try_sync! {
        body: move || reserve_attachment_list(&records, &items),
        on_error: move |error| list_error(error),
    };
    let list = match store_list_options(options) {
        Ok(options) => options,
        Err(error) => return effect::effect_fail! {error:on_memory(error),},
    };
    let metadata_bytes = memory.attachment_metadata;
    effect! {
        let admit = admit.clone();
        let replace = replace.clone();
        let list = list.clone();
        let on_memory = on_memory.clone();
        let batch = admit?;
        let _ = replace?;
        let batch = effect_sync! { once; body: move || batch, };
        list_prepared_admitted(list, batch, metadata_bytes, on_memory)?
    }
}

/// Resolve one asset URL through the optional resolver and trim the result.
fn resolve_media_asset_url(
    resolve: Option<&MediaAssetURLResolver>,
    raw: &InputBytes,
) -> InputBytes {
    let raw = raw.trim();
    match resolve {
        Some(resolve) => resolve(raw.as_bytes()).trim(),
        None => raw,
    }
}

/// Build the store-backed presented-item builder for one option set.
fn store_media_attachment_item_builder<E, R>(
    options: &MediaStoreAttachmentOptions<E, R>,
) -> Result<MediaAttachmentItemBuilder<MediaAssetRecord>, MemoryError>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let request = options
        .request
        .as_ref()
        .map(effect_server::Request::try_clone)
        .transpose()?;
    let edit_url = options.edit_url.clone();
    let image_kind = options.image_kind.clone();
    let resolve_url = options.resolve_url.clone();
    Ok(Arc::new(move |index, asset, record| {
        let edit = edit_url
            .as_ref()
            .map_or_else(String::new, |edit_url| edit_url(request.as_ref(), &asset));
        media_attachment_form_item_from_records(
            index,
            &asset,
            &record,
            &edit,
            &image_kind,
            resolve_url.as_ref(),
        )
    }))
}

fn first_non_blank(values: &[InputBytes]) -> InputBytes {
    values
        .iter()
        .map(InputBytes::trim)
        .find(|v| !v.is_empty())
        .unwrap_or_else(InputBytes::default)
}

/// Check whether a character counts as a word character for shortcode boundaries.
fn is_shortcode_word_char(character: char) -> bool {
    character.is_alphanumeric() || character == '_'
}

/// Extract the last quoted `id="..."` value inside a `[media ...]` shortcode body.
fn extract_media_shortcode_id(body: &str) -> Option<&str> {
    let bytes = body.as_bytes();
    let mut found = None;
    let mut offset = 0usize;
    while offset + 4 <= bytes.len() {
        let is_id_attr = bytes
            .get(offset..offset + 4)
            .is_some_and(|window| window.eq_ignore_ascii_case(b"id=\""));
        if is_id_attr {
            let preceded_by_word = body
                .get(..offset)
                .and_then(|prefix| prefix.chars().next_back())
                .is_none_or(is_shortcode_word_char);
            if !preceded_by_word {
                let value_start = offset + 4;
                if let Some(rel_end) = body.get(value_start..).and_then(|rest| rest.find('"')) {
                    let value = body.get(value_start..value_start + rel_end)?;
                    if !value.is_empty() {
                        found = Some(value);
                    }
                }
            }
        }
        offset += 1;
    }
    found
}

/// Collect asset identities embedded in media shortcodes.
#[must_use]
pub fn media_shortcode_asset_ids(content: &str) -> std::collections::BTreeSet<String> {
    const PREFIX: &[u8] = b"[media";
    let bytes = content.as_bytes();
    let mut ids = std::collections::BTreeSet::new();
    let mut cursor = 0usize;
    while let Some(rel_open) = bytes
        .get(cursor..)
        .and_then(|rest| rest.iter().position(|byte| *byte == b'['))
    {
        let open = cursor + rel_open;
        let body_start = open + PREFIX.len();
        let matches_prefix = bytes
            .get(open..body_start)
            .is_some_and(|head| head.eq_ignore_ascii_case(PREFIX));
        if !matches_prefix {
            cursor = open + 1;
            continue;
        }
        let Some(rel_close) = bytes
            .get(body_start..)
            .and_then(|rest| rest.iter().position(|byte| *byte == b']'))
        else {
            break;
        };
        let close = body_start + rel_close;
        if let Some(body) = content.get(body_start..close)
            && let Some(raw_id) = extract_media_shortcode_id(body)
        {
            let trimmed = raw_id.trim();
            if !trimmed.is_empty() {
                ids.insert(trimmed.to_owned());
            }
        }
        cursor = close + 1;
    }
    ids
}
/// Render the full-width embedded media shortcode.
#[must_use]
pub fn embedded_media_shortcode(asset_id: &str) -> String {
    let asset_id = asset_id.trim();
    if asset_id.is_empty() {
        String::new()
    } else {
        format!(r#"[media id="{asset_id}" size="full" align="none"]"#)
    }
}

/// Resolve the root query field of a valid media action URL.
pub(crate) fn media_action_url_root_id(raw: &str) -> String {
    let raw = raw.trim();
    if url::parse(raw.as_bytes()).is_none() {
        return String::new();
    }
    let query = raw
        .split('#')
        .next()
        .map_or("", |value| value)
        .split_once('?')
        .map_or("", |(_, query)| query);
    let values = effect_server::decode_url_encoded_pairs_partial(query.as_bytes());
    values
        .values
        .get(b"root_id".as_slice())
        .and_then(|values| values.first())
        .map_or_default(|value| {
            crate::byte_text::encoding_text(crate::validation::trim_unicode_whitespace(value))
        })
}

pub(crate) fn media_url_is_valid(raw: &str) -> bool {
    url::parse(raw.as_bytes()).is_some()
}
