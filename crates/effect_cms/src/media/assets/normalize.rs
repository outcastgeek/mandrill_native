//! Media asset normalization and form/record preparation.

use crate::commands::InputBytes;
use crate::media::MediaError;
use crate::validation::trim_unicode_whitespace;
use std::collections::HashSet;

use effect::{Effect, effect_try_sync};

use crate::attachments::{MediaAttachmentStoreRecord, normalize_media_attachment_role};

use super::super::surface::MediaQuery;
use super::model::{
    MEDIA_KIND_DOCUMENT, MEDIA_KIND_IMAGE, MEDIA_KIND_VIDEO, MEDIA_SORT_ALPHA, MEDIA_SORT_NEWEST,
    MEDIA_SORT_OLDEST, MEDIA_SOURCE_KIND_EMBED, MEDIA_SOURCE_KIND_REMOTE, MEDIA_SOURCE_KIND_UPLOAD,
    MEDIA_STATUS_ARCHIVED, MEDIA_STATUS_DRAFT, MEDIA_STATUS_READY, MediaAssetFormInput,
    MediaAssetIdGenerator, MediaAssetNowUnix, MediaAssetRecord, PreparedMediaAttachmentStoreRecord,
};

const NON_IMAGE_EXTENSIONS: &[&str] = &[
    ".pdf", ".doc", ".docx", ".ppt", ".pptx", ".xls", ".xlsx", ".csv", ".txt", ".mp4", ".webm",
    ".mov", ".m4v", ".avi", ".mkv", ".m3u8",
];

/// Normalize a provider name.
#[must_use]
pub fn normalize_media_provider_name(provider: &str) -> String {
    provider.trim().to_lowercase()
}

/// Normalize a media kind, defaulting to image.
#[must_use]
pub fn normalize_media_kind(raw: impl AsRef<[u8]>) -> String {
    match crate::byte_text::lowercase(trim_unicode_whitespace(raw.as_ref())).as_str() {
        MEDIA_KIND_VIDEO => MEDIA_KIND_VIDEO.to_owned(),
        MEDIA_KIND_DOCUMENT => MEDIA_KIND_DOCUMENT.to_owned(),
        _ => MEDIA_KIND_IMAGE.to_owned(),
    }
}

/// Normalize a media source kind, defaulting to remote.
#[must_use]
pub fn normalize_media_source_kind(raw: impl AsRef<[u8]>) -> String {
    match crate::byte_text::lowercase(trim_unicode_whitespace(raw.as_ref())).as_str() {
        MEDIA_SOURCE_KIND_UPLOAD => MEDIA_SOURCE_KIND_UPLOAD.to_owned(),
        MEDIA_SOURCE_KIND_EMBED => MEDIA_SOURCE_KIND_EMBED.to_owned(),
        _ => MEDIA_SOURCE_KIND_REMOTE.to_owned(),
    }
}

/// Normalize a media status, defaulting to draft.
#[must_use]
pub fn normalize_media_status(raw: impl AsRef<[u8]>) -> String {
    match crate::byte_text::lowercase(trim_unicode_whitespace(raw.as_ref())).as_str() {
        MEDIA_STATUS_READY => MEDIA_STATUS_READY.to_owned(),
        MEDIA_STATUS_ARCHIVED => MEDIA_STATUS_ARCHIVED.to_owned(),
        _ => MEDIA_STATUS_DRAFT.to_owned(),
    }
}

/// Parse an optional positive integer.
#[must_use]
pub fn parse_optional_positive_int(raw: impl AsRef<[u8]>) -> Option<i64> {
    std::str::from_utf8(trim_unicode_whitespace(raw.as_ref()))
        .ok()?
        .parse::<i64>()
        .ok()
        .filter(|value| *value > 0)
}

/// Parse a positive integer, or zero.
#[must_use]
pub fn parse_positive_int(raw: &str) -> i64 {
    parse_optional_positive_int(raw).unwrap_or(0)
}

/// Normalize and deduplicate asset identities, preserving first occurrence order.
#[must_use]
pub fn normalize_media_asset_ids(ids: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut normalized = Vec::with_capacity(ids.len());
    for id in ids {
        let id = id.trim();
        if id.is_empty() || !seen.insert(id.to_owned()) {
            continue;
        }
        normalized.push(id.to_owned());
    }
    normalized
}

/// Normalize and validate a media query.
///
/// # Errors
/// Returns [`MediaError::InvalidPageSize`] when `query.limit <= 0`, or
/// [`MediaError::NegativeOffset`] when `query.offset < 0`.
pub fn normalize_media_query(mut query: MediaQuery) -> Result<MediaQuery, MediaError> {
    if query.limit <= 0 {
        return Err(MediaError::InvalidPageSize(query.limit));
    }
    if query.offset < 0 {
        return Err(MediaError::NegativeOffset(query.offset));
    }
    query.kind = query.kind.trim();
    query.status = query.status.trim();
    query.search = query.search.trim();
    query.sort = crate::byte_text::lowercase(query.sort.trim().as_bytes()).into();
    if query.sort != MEDIA_SORT_OLDEST && query.sort != MEDIA_SORT_ALPHA {
        query.sort = MEDIA_SORT_NEWEST.into();
    }
    Ok(query)
}

/// Resolve the provider for one form input.
#[must_use]
pub fn resolve_media_asset_form_provider(input: &MediaAssetFormInput) -> InputBytes {
    resolve_media_provider(&input.provider, &input.url, &input.source_kind, &input.kind)
}

/// Resolve a provider from an explicit provider value and source URL.
#[must_use]
pub fn resolve_media_provider(
    provider: &InputBytes,
    raw_url: &InputBytes,
    source_kind: &str,
    kind: &str,
) -> InputBytes {
    let provider = provider.trim();
    if !provider.is_empty() {
        return provider;
    }
    if raw_url.trim().is_empty() {
        return InputBytes::default();
    }
    let Some(parsed) = super::url::parse(raw_url.trim().as_bytes()) else {
        return InputBytes::default();
    };
    let host = crate::byte_text::lowercase(trim_unicode_whitespace(&parsed.host));
    let host = host.trim_prefix("www.");
    if host == "youtu.be" || host.contains("youtube.com") {
        return "YouTube".to_owned().into();
    }
    if host.contains("vimeo.com") {
        return "Vimeo".to_owned().into();
    }
    if host.contains("cloudflarestream.com") || host.contains("videodelivery.net") {
        return "Cloudflare Stream".to_owned().into();
    }
    if host.is_empty() {
        return InputBytes::default();
    }
    if source_kind
        .trim()
        .eq_ignore_ascii_case(MEDIA_SOURCE_KIND_EMBED)
        || kind.trim().eq_ignore_ascii_case(MEDIA_KIND_VIDEO)
    {
        return capitalize_first_host_label(host);
    }
    InputBytes::default()
}

fn capitalize_first_host_label(host: &str) -> InputBytes {
    let label = host.split('.').next().map_or(&[][..], str::as_bytes);
    let Some((first, rest)) = label.split_first() else {
        return InputBytes::default();
    };
    let mut capitalized = crate::byte_text::encoding_text(std::slice::from_ref(first))
        .chars()
        .map(|character| character.to_uppercase().next().unwrap_or(character))
        .collect::<String>()
        .into_bytes();
    capitalized.extend_from_slice(rest);
    capitalized.into()
}

/// Whether a media URL is renderable as an image.
///
/// A blank value is false. A case-insensitive `data:image/` prefix is true. A URL
/// that cannot be parsed falls back to true. Path and fragment escapes are validated;
/// query escape text is left untouched. Otherwise the percent-decoded path extension decides: known document and
/// video extensions are false; known image extensions and unknown or empty
/// extensions are true. Query and fragment text is excluded, a literal `+` stays a
/// plus in the path, and relative paths are accepted.
#[must_use]
pub fn media_looks_renderable_as_image(raw: impl AsRef<[u8]>) -> bool {
    let raw = trim_unicode_whitespace(raw.as_ref());
    if raw.is_empty() {
        return false;
    }
    if raw
        .get(..11)
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case(b"data:image/"))
    {
        return true;
    }
    let Some(parsed) = super::url::parse(raw) else {
        return true;
    };
    let extension = path_extension(&parsed.path);
    !has_extension(&extension, NON_IMAGE_EXTENSIONS)
}

fn path_extension(path: &[u8]) -> Vec<u8> {
    let Some(name) = path.rsplit(|byte| *byte == b'/').next() else {
        return Vec::new();
    };
    let Some(index) = name.iter().rposition(|byte| *byte == b'.') else {
        return Vec::new();
    };
    name.iter().skip(index).copied().collect()
}

fn has_extension(extension: &[u8], candidates: &[&str]) -> bool {
    candidates
        .iter()
        .any(|candidate| extension.eq_ignore_ascii_case(candidate.as_bytes()))
}

/// Validate a media asset URL, returning the supplied message for a blank URL.
#[must_use]
pub fn validate_media_asset_url(input: &MediaAssetFormInput, message: &str) -> String {
    if input.url.trim().is_empty() {
        return message.trim().to_owned();
    }
    String::new()
}

/// Apply one form input to a record created by the supplied creator identity.
#[must_use]
pub fn record_from_form(input: &MediaAssetFormInput, created_by: &str) -> MediaAssetRecord {
    let record = MediaAssetRecord {
        created_by: created_by.trim().to_owned(),
        ..MediaAssetRecord::default()
    };
    apply_media_asset_form_record(record, input)
}

/// Apply one form input to an existing record.
#[must_use]
pub fn apply_media_asset_form_record(
    mut record: MediaAssetRecord,
    input: &MediaAssetFormInput,
) -> MediaAssetRecord {
    record.kind = normalize_media_kind(&input.kind);
    record.source_kind = normalize_media_source_kind(&input.source_kind);
    record.status = normalize_media_status(&input.status);
    record.url = input.url.trim();
    record.provider = resolve_media_asset_form_provider(input);
    record.title = input.title.trim();
    record.description = input.description.trim();
    record.thumbnail_url = input.thumbnail_url.trim();
    record.alt = input.alt.trim();
    record.duration.clone_from(&input.duration);
    record
}

/// Prepare a record for creation.
///
/// The caller-supplied identity generator runs only when the normalized identity is blank,
/// and the caller-supplied Unix-time source runs once after normalization.
///
/// Fails with [`MediaError::MissingIdGenerator`] if an identity is needed and the generator
/// returns a blank string, or [`MediaError::MissingClock`] if the clock returns a non-positive timestamp.
pub fn prepare_record_for_create<R: Send + Sync + 'static>(
    record: MediaAssetRecord,
    new_id: &MediaAssetIdGenerator,
    now_unix: &MediaAssetNowUnix,
) -> Effect<MediaAssetRecord, MediaError, R> {
    let new_id = new_id.clone();
    let now_unix = now_unix.clone();
    effect_try_sync! { body: move || prepare_record_for_create_sync(record.clone(), &new_id, &now_unix) }
}

/// Synchronously normalize a record for creation using explicit identity and clock capabilities.
pub fn prepare_record_for_create_sync(
    record: MediaAssetRecord,
    new_id: &MediaAssetIdGenerator,
    now_unix: &MediaAssetNowUnix,
) -> Result<MediaAssetRecord, MediaError> {
    let mut record = normalize_media_asset_store_record(record);
    if record.id.is_empty() {
        record.id = media_store_new_id(new_id)?;
    }
    let now = media_store_now(now_unix)?;
    if record.created_at <= 0 {
        record.created_at = now;
    }
    if record.updated_at <= 0 {
        record.updated_at = now;
    }
    Ok(record)
}

/// Prepare a record for update using the caller-supplied Unix-time source.
///
/// Fails with [`MediaError::MissingClock`] if the clock returns a non-positive timestamp.
pub fn prepare_record_for_update<R: Send + Sync + 'static>(
    record: MediaAssetRecord,
    now_unix: &MediaAssetNowUnix,
) -> Effect<MediaAssetRecord, MediaError, R> {
    let now_unix = now_unix.clone();
    effect_try_sync! { body: move || prepare_record_for_update_sync(record.clone(), &now_unix) }
}

/// Synchronously normalize a record for update using an explicit clock capability.
pub fn prepare_record_for_update_sync(
    record: MediaAssetRecord,
    now_unix: &MediaAssetNowUnix,
) -> Result<MediaAssetRecord, MediaError> {
    let mut record = normalize_media_asset_store_record(record);
    record.updated_at = media_store_now(now_unix)?;
    Ok(record)
}

/// Normalize one stored asset record.
#[must_use]
pub fn normalize_media_asset_store_record(mut record: MediaAssetRecord) -> MediaAssetRecord {
    record.id = record.id.trim().to_owned();
    record.kind = normalize_media_kind(&record.kind);
    record.source_kind = normalize_media_source_kind(&record.source_kind);
    record.status = normalize_media_status(&record.status);
    record.url = record.url.trim();
    record.cdn_url = record.cdn_url.trim();
    record.provider = record.provider.trim();
    record.title = record.title.trim();
    record.description = record.description.trim();
    record.thumbnail_url = record.thumbnail_url.trim();
    record.alt = record.alt.trim();
    record.created_by = record.created_by.trim().to_owned();
    record
}

/// Prepare attachment rows for replacement.
///
/// Rows without an asset identity are skipped. Each kept row gets a trimmed
/// identity (using `new_id` when blank), a normalized role, trimmed overrides,
/// its original index as position, and the same creation/update time from `now_unix`.
///
/// Fails with [`MediaError::MissingIdGenerator`], [`MediaError::MissingClock`], or
/// [`MediaError::Overflow`] if an index cannot fit in `i64`.
pub fn prepare_media_attachment_store_records_for_replace<R: Send + Sync + 'static>(
    items: &[MediaAttachmentStoreRecord],
    new_id: &MediaAssetIdGenerator,
    now_unix: &MediaAssetNowUnix,
) -> Effect<Vec<PreparedMediaAttachmentStoreRecord>, MediaError, R> {
    let items = items.to_vec();
    let new_id = new_id.clone();
    let now_unix = now_unix.clone();
    effect_try_sync! { body: move || prepare_attachment_records_inner(&items, &new_id, &now_unix) }
}

fn prepare_attachment_records_inner(
    items: &[MediaAttachmentStoreRecord],
    new_id: &MediaAssetIdGenerator,
    now_unix: &MediaAssetNowUnix,
) -> Result<Vec<PreparedMediaAttachmentStoreRecord>, MediaError> {
    if items.is_empty() {
        return Ok(Vec::new());
    }
    let now = media_store_now(now_unix)?;
    let mut prepared = Vec::with_capacity(items.len());
    for (index, item) in items.iter().enumerate() {
        let mut item = item.clone();
        item.media_asset_id = item.media_asset_id.trim();
        if item.media_asset_id.is_empty() {
            continue;
        }
        item.id = item.id.trim();
        if item.id.is_empty() {
            item.id = media_store_new_id(new_id)?.into();
        }
        item.role = normalize_media_attachment_role(&item.role).into();
        item.title_override = item.title_override.trim();
        item.caption = item.caption.trim();
        item.alt_override = item.alt_override.trim();
        let position =
            i64::try_from(index).map_err(|_| MediaError::Overflow("attachment position"))?;
        prepared.push(PreparedMediaAttachmentStoreRecord {
            record: item,
            position,
            created_at: now,
            updated_at: now,
        });
    }
    Ok(prepared)
}

/// Generate and trim a non-empty asset or attachment identity using the consumer generator.
fn media_store_new_id(new_id: &MediaAssetIdGenerator) -> Result<String, MediaError> {
    let id = new_id().trim().to_owned();
    if id.is_empty() {
        Err(MediaError::MissingIdGenerator)
    } else {
        Ok(id)
    }
}

/// Read a strictly positive Unix timestamp in seconds from the consumer clock capability.
fn media_store_now(now_unix: &MediaAssetNowUnix) -> Result<i64, MediaError> {
    let now = now_unix();
    if now > 0 {
        Ok(now)
    } else {
        Err(MediaError::MissingClock)
    }
}
