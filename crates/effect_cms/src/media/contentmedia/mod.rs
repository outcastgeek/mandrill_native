//! Stored content-media values and pure transformations.
//!
//! The owner declares the JSON shapes written into stored content fields and derives
//! the hero image/video and stored media-item list from presented attachment rows.
//! It performs no I/O, owns no store and produces no HTML.

use serde::ser::SerializeStruct;
use serde::{Deserialize, Serialize, Serializer};

/// Ordered updates for stored media JSON objects.
mod decode;
/// The selected storage for stored media decoding.
mod prepared;

pub use prepared::{
    MediaDecodeLimits, PreparedContentMedia, PreparedContentVideo, PreparedMediaDecoder,
    PreparedMediaError, write_content_media_json, write_content_video_json,
};

use crate::attachments::{MediaAttachmentFormItem, normalize_media_attachment_role};
use crate::commands::InputBytes;

const MEDIA_KIND_IMAGE: &str = "image";
const MEDIA_KIND_VIDEO: &str = "video";
const MEDIA_KIND_DOCUMENT: &str = "document";

/// The stored video provider.
#[derive(Clone, Debug, Default, Deserialize, Serialize)]
pub struct ContentVideoProvider {
    /// Provider name.
    #[serde(default)]
    pub name: InputBytes,
    /// Provider base URL.
    #[serde(default, rename = "base-url")]
    pub base_url: String,
}

/// The stored video metadata.
#[derive(Clone, Debug, Default, Deserialize)]
pub struct ContentVideoMetadata {
    /// Description.
    #[serde(default)]
    pub description: InputBytes,
    /// Thumbnail URL.
    #[serde(default)]
    pub thumbnail: InputBytes,
    /// Duration.
    #[serde(default)]
    pub duration: i64,
    /// Width.
    #[serde(default)]
    pub width: i64,
    /// Height.
    #[serde(default)]
    pub height: i64,
    /// Provider identity.
    #[serde(default, rename = "provider-id")]
    pub provider_id: String,
    /// Provider URL.
    #[serde(default, rename = "provider-url")]
    pub provider_url: String,
    /// Publication time.
    #[serde(default, rename = "published-at")]
    pub published_at: String,
}

impl Serialize for ContentVideoMetadata {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        let has_description = !self.description.is_empty();
        let has_thumbnail = !self.thumbnail.is_empty();
        let has_duration = self.duration != 0;
        let has_width = self.width != 0;
        let has_height = self.height != 0;
        let has_provider_id = !self.provider_id.is_empty();
        let has_provider_url = !self.provider_url.is_empty();
        let has_published_at = !self.published_at.is_empty();
        let field_count = usize::from(has_description)
            + usize::from(has_thumbnail)
            + usize::from(has_duration)
            + usize::from(has_width)
            + usize::from(has_height)
            + usize::from(has_provider_id)
            + usize::from(has_provider_url)
            + usize::from(has_published_at);
        let mut state = serializer.serialize_struct("ContentVideoMetadata", field_count)?;
        if has_description {
            state.serialize_field("description", &self.description)?;
        } else {
            state.skip_field("description")?;
        }
        if has_thumbnail {
            state.serialize_field("thumbnail", &self.thumbnail)?;
        } else {
            state.skip_field("thumbnail")?;
        }
        if has_duration {
            state.serialize_field("duration", &self.duration)?;
        } else {
            state.skip_field("duration")?;
        }
        if has_width {
            state.serialize_field("width", &self.width)?;
        } else {
            state.skip_field("width")?;
        }
        if has_height {
            state.serialize_field("height", &self.height)?;
        } else {
            state.skip_field("height")?;
        }
        if has_provider_id {
            state.serialize_field("provider-id", &self.provider_id)?;
        } else {
            state.skip_field("provider-id")?;
        }
        if has_provider_url {
            state.serialize_field("provider-url", &self.provider_url)?;
        } else {
            state.skip_field("provider-url")?;
        }
        if has_published_at {
            state.serialize_field("published-at", &self.published_at)?;
        } else {
            state.skip_field("published-at")?;
        }
        state.end()
    }
}

/// The stored hero video.
#[derive(Clone, Debug, Default, Deserialize, Serialize)]
pub struct ContentVideo {
    /// Asset identity.
    #[serde(default)]
    pub id: InputBytes,
    /// Title.
    #[serde(default)]
    pub title: InputBytes,
    /// Source URL.
    #[serde(default)]
    pub url: InputBytes,
    /// Provider.
    #[serde(default)]
    pub provider: ContentVideoProvider,
    /// Metadata.
    #[serde(default)]
    pub metadata: ContentVideoMetadata,
    /// Series.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub series: String,
    /// Tags.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
}

/// One stored content-media item.
#[derive(Clone, Debug, Default, Deserialize)]
pub struct ContentMediaItem {
    /// Asset identity.
    #[serde(default)]
    pub id: InputBytes,
    /// Attachment role.
    #[serde(default)]
    pub role: String,
    /// Media kind.
    #[serde(default, rename = "type")]
    pub kind: String,
    /// Source URL.
    #[serde(default)]
    pub url: InputBytes,
    /// Thumbnail URL.
    #[serde(default)]
    pub thumbnail: InputBytes,
    /// Alternative text.
    #[serde(default)]
    pub alt: InputBytes,
    /// Title.
    #[serde(default)]
    pub title: InputBytes,
    /// Description.
    #[serde(default)]
    pub description: InputBytes,
    /// Provider.
    #[serde(default)]
    pub provider: InputBytes,
    /// Duration.
    #[serde(default)]
    pub duration: i64,
    /// Width.
    #[serde(default)]
    pub width: i64,
    /// Height.
    #[serde(default)]
    pub height: i64,
}

impl Serialize for ContentMediaItem {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        let has_id = !self.id.is_empty();
        let has_role = !self.role.is_empty();
        let has_thumbnail = !self.thumbnail.is_empty();
        let has_alt = !self.alt.is_empty();
        let has_title = !self.title.is_empty();
        let has_description = !self.description.is_empty();
        let has_provider = !self.provider.is_empty();
        let has_duration = self.duration != 0;
        let has_width = self.width != 0;
        let has_height = self.height != 0;
        let field_count = 2
            + usize::from(has_id)
            + usize::from(has_role)
            + usize::from(has_thumbnail)
            + usize::from(has_alt)
            + usize::from(has_title)
            + usize::from(has_description)
            + usize::from(has_provider)
            + usize::from(has_duration)
            + usize::from(has_width)
            + usize::from(has_height);
        let mut state = serializer.serialize_struct("ContentMediaItem", field_count)?;
        if has_id {
            state.serialize_field("id", &self.id)?;
        } else {
            state.skip_field("id")?;
        }
        if has_role {
            state.serialize_field("role", &self.role)?;
        } else {
            state.skip_field("role")?;
        }
        state.serialize_field("type", &self.kind)?;
        state.serialize_field("url", &self.url)?;
        if has_thumbnail {
            state.serialize_field("thumbnail", &self.thumbnail)?;
        } else {
            state.skip_field("thumbnail")?;
        }
        if has_alt {
            state.serialize_field("alt", &self.alt)?;
        } else {
            state.skip_field("alt")?;
        }
        if has_title {
            state.serialize_field("title", &self.title)?;
        } else {
            state.skip_field("title")?;
        }
        if has_description {
            state.serialize_field("description", &self.description)?;
        } else {
            state.skip_field("description")?;
        }
        if has_provider {
            state.serialize_field("provider", &self.provider)?;
        } else {
            state.skip_field("provider")?;
        }
        if has_duration {
            state.serialize_field("duration", &self.duration)?;
        } else {
            state.skip_field("duration")?;
        }
        if has_width {
            state.serialize_field("width", &self.width)?;
        } else {
            state.skip_field("width")?;
        }
        if has_height {
            state.serialize_field("height", &self.height)?;
        } else {
            state.skip_field("height")?;
        }
        state.end()
    }
}

/// Marshal stored media items.
///
/// # Errors
///
/// Returns the JSON serialization failure.
pub fn marshal_content_media_json(items: &[ContentMediaItem]) -> Result<String, serde_json::Error> {
    if items.is_empty() {
        return Ok("[]".to_owned());
    }
    encoded_json(items)
}

/// Parse a stored hero video.
///
/// # Errors
///
/// Returns the JSON parse failure.
pub fn parse_content_video_json(
    raw: Option<&str>,
) -> Result<Option<ContentVideo>, serde_json::Error> {
    parse_content_video_json_bytes(raw.map(str::as_bytes))
}

/// Parse a stored hero video from its original JSON bytes.
///
/// # Errors
///
/// Returns the JSON parse failure.
pub fn parse_content_video_json_bytes(
    raw: Option<&[u8]>,
) -> Result<Option<ContentVideo>, serde_json::Error> {
    let Some(raw) = raw else {
        return Ok(None);
    };
    if crate::validation::trim_unicode_whitespace(raw).is_empty() {
        return Ok(None);
    }
    decode::video(raw).map(Some)
}

/// Parse stored media items, retaining the original JSON bytes at the boundary.
///
/// # Errors
///
/// Returns the JSON parse failure.
pub fn parse_content_media_json(
    raw: impl AsRef<[u8]>,
) -> Result<Option<Vec<ContentMediaItem>>, serde_json::Error> {
    let raw = raw.as_ref();
    if crate::validation::trim_unicode_whitespace(raw).is_empty() {
        return Ok(None);
    }
    decode::items(raw)
}

/// Marshal a stored hero video.
///
/// # Errors
///
/// Returns the JSON serialization failure.
pub fn marshal_content_video_json(
    video: Option<&ContentVideo>,
) -> Result<Option<String>, serde_json::Error> {
    video.map(encoded_json).transpose()
}

fn encoded_json<T: Serialize + ?Sized>(value: &T) -> Result<String, serde_json::Error> {
    let mut bytes = Vec::new();
    prepared::encode_json(value, &mut bytes)?;
    String::from_utf8(bytes).map_err(|error| {
        serde_json::Error::io(std::io::Error::new(std::io::ErrorKind::InvalidData, error))
    })
}

/// Derive the hero image and video from presented attachment rows.
#[must_use]
pub fn content_video_from_attachment_items(
    items: &[MediaAttachmentFormItem],
) -> (InputBytes, Option<ContentVideo>) {
    let mut image = InputBytes::default();
    let mut video = None;
    for item in items {
        if normalize_media_kind(&item.kind) == MEDIA_KIND_IMAGE && image.is_empty() {
            image = first_non_blank(&[item.url.clone(), item.resolved_url.clone()]);
        }
        if normalize_media_kind(&item.kind) == MEDIA_KIND_VIDEO && video.is_none() {
            video = Some(ContentVideo {
                id: item.asset_id.clone(),
                title: first_non_blank(&[item.title_override.clone(), item.title.clone()]),
                url: first_non_blank(&[item.url.clone(), item.resolved_url.clone()]),
                provider: ContentVideoProvider {
                    name: normalize_media_provider_name(&item.provider),
                    base_url: String::new(),
                },
                metadata: ContentVideoMetadata {
                    description: item.description.clone(),
                    thumbnail: first_non_blank(&[
                        item.thumbnail_url.clone(),
                        item.resolved_thumbnail.clone(),
                    ]),
                    ..ContentVideoMetadata::default()
                },
                ..ContentVideo::default()
            });
        }
    }
    (image, video)
}

/// Derive stored media items from presented attachment rows.
#[must_use]
pub fn content_media_items_from_attachment_items(
    items: &[MediaAttachmentFormItem],
) -> Vec<ContentMediaItem> {
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        out.push(ContentMediaItem {
            id: item.asset_id.trim(),
            role: normalize_media_attachment_role(&item.role),
            kind: item.kind.clone(),
            url: first_non_blank(&[item.url.clone(), item.resolved_url.clone()]),
            thumbnail: first_non_blank(&[
                item.thumbnail_url.clone(),
                item.resolved_thumbnail.clone(),
            ]),
            alt: first_non_blank(&[item.alt_override.clone(), item.alt.clone()]),
            title: first_non_blank(&[item.title_override.clone(), item.title.clone()]),
            description: item.description.clone(),
            provider: normalize_media_provider_name(&item.provider),
            ..ContentMediaItem::default()
        });
    }
    out
}

fn normalize_media_kind(raw: &str) -> String {
    match raw.trim().to_lowercase().as_str() {
        MEDIA_KIND_VIDEO => MEDIA_KIND_VIDEO.to_owned(),
        MEDIA_KIND_DOCUMENT => MEDIA_KIND_DOCUMENT.to_owned(),
        _ => MEDIA_KIND_IMAGE.to_owned(),
    }
}

fn normalize_media_provider_name(provider: &InputBytes) -> InputBytes {
    crate::byte_text::lowercase(provider.trim().as_bytes()).into()
}

fn first_non_blank(values: &[InputBytes]) -> InputBytes {
    values
        .iter()
        .map(InputBytes::trim)
        .find(|v| !v.is_empty())
        .unwrap_or_default()
}
