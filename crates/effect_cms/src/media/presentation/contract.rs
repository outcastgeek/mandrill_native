//! Media contract payload projections.

use super::view_text;

use std::collections::BTreeMap;

use crate::attachments::normalize_media_attachment_role;
use crate::media::contentmedia::{ContentMediaItem, ContentVideo};

/// Project one stored hero video into the content contract map.
#[must_use]
pub fn contract_video_value(
    video: Option<&ContentVideo>,
) -> Option<BTreeMap<String, serde_json::Value>> {
    let video = video?;
    let mut value = BTreeMap::new();
    value.insert(
        "id".to_owned(),
        serde_json::Value::String(view_text(video.id.trim())),
    );
    value.insert(
        "title".to_owned(),
        serde_json::Value::String(view_text(video.title.trim())),
    );
    value.insert(
        "url".to_owned(),
        serde_json::Value::String(view_text(video.url.trim())),
    );
    let mut provider = serde_json::Map::new();
    provider.insert(
        "name".to_owned(),
        serde_json::Value::String(view_text(video.provider.name.trim())),
    );
    provider.insert(
        "base-url".to_owned(),
        serde_json::Value::String(video.provider.base_url.trim().to_owned()),
    );
    value.insert("provider".to_owned(), serde_json::Value::Object(provider));
    let mut metadata = serde_json::Map::new();
    let description = video.metadata.description.trim();
    if !description.is_empty() {
        metadata.insert(
            "description".to_owned(),
            serde_json::Value::String(view_text(description)),
        );
    }
    let thumbnail = video.metadata.thumbnail.trim();
    if !thumbnail.is_empty() {
        metadata.insert(
            "thumbnail".to_owned(),
            serde_json::Value::String(view_text(thumbnail)),
        );
    }
    if video.metadata.duration > 0 {
        metadata.insert(
            "duration".to_owned(),
            serde_json::Value::Number(video.metadata.duration.into()),
        );
    }
    let provider_id = video.metadata.provider_id.trim();
    if !provider_id.is_empty() {
        metadata.insert(
            "provider-id".to_owned(),
            serde_json::Value::String(provider_id.to_owned()),
        );
    }
    let provider_url = video.metadata.provider_url.trim();
    if !provider_url.is_empty() {
        metadata.insert(
            "provider-url".to_owned(),
            serde_json::Value::String(provider_url.to_owned()),
        );
    }
    let published_at = video.metadata.published_at.trim();
    if !published_at.is_empty() {
        metadata.insert(
            "published-at".to_owned(),
            serde_json::Value::String(published_at.to_owned()),
        );
    }
    if video.metadata.width > 0 {
        metadata.insert(
            "width".to_owned(),
            serde_json::Value::Number(video.metadata.width.into()),
        );
    }
    if video.metadata.height > 0 {
        metadata.insert(
            "height".to_owned(),
            serde_json::Value::Number(video.metadata.height.into()),
        );
    }
    value.insert("metadata".to_owned(), serde_json::Value::Object(metadata));
    Some(value)
}

/// Project stored media items into the content contract list.
#[must_use]
pub fn contract_media_items_value(
    items: &[ContentMediaItem],
) -> Option<Vec<BTreeMap<String, serde_json::Value>>> {
    if items.is_empty() {
        return None;
    }
    let mut values = Vec::with_capacity(items.len());
    for item in items {
        let mut entry = BTreeMap::new();
        entry.insert(
            "type".to_owned(),
            serde_json::Value::String(item.kind.trim().to_owned()),
        );
        entry.insert(
            "url".to_owned(),
            serde_json::Value::String(view_text(item.url.trim())),
        );
        insert_string(&mut entry, "id", &item.id);
        if !item.role.trim().is_empty() {
            entry.insert(
                "role".to_owned(),
                serde_json::Value::String(normalize_media_attachment_role(&item.role)),
            );
        }
        insert_string(&mut entry, "thumbnail", &item.thumbnail);
        insert_string(&mut entry, "alt", &item.alt);
        insert_string(&mut entry, "title", &item.title);
        insert_string(&mut entry, "description", &item.description);
        let provider = crate::byte_text::lowercase(item.provider.trim().as_bytes());
        if !provider.is_empty() {
            entry.insert("provider".to_owned(), serde_json::Value::String(provider));
        }
        insert_number(&mut entry, "duration", item.duration);
        insert_number(&mut entry, "width", item.width);
        insert_number(&mut entry, "height", item.height);
        values.push(entry);
    }
    Some(values)
}

fn insert_string(
    entry: &mut BTreeMap<String, serde_json::Value>,
    key: &str,
    value: impl AsRef<[u8]>,
) {
    let value = crate::validation::trim_unicode_whitespace(value.as_ref());
    if !value.is_empty() {
        entry.insert(key.to_owned(), serde_json::Value::String(view_text(value)));
    }
}

fn insert_number(entry: &mut BTreeMap<String, serde_json::Value>, key: &str, value: i64) {
    if value > 0 {
        entry.insert(key.to_owned(), serde_json::Value::Number(value.into()));
    }
}
