//! Structured data: schema.org nodes, item lists, video objects and JSON text.
//!
//! The owner supplies the generic collection schema document, the item-list document
//! with its item positions, the caller-provided schema type and property rules, the
//! video object with its optional members, and the Open Graph/Twitter metadata that
//! accompanies a structured video.
//!
//! # Details
//!
//! - A schema object always carries `@context` and `@type`. Property keys are
//!   trimmed; blank keys and absent values are skipped. When string trimming is
//!   requested, string values are trimmed and blank values are skipped.
//! - [`schema_object_json_ld_from_map`] keeps the caller's map as the published map:
//!   it adds the schema context when absent and adds the video object when one is
//!   supplied, and the caller observes those members afterwards.
//! - [`item_list_json_ld`] skips an entry with both a blank URL and a blank name. A
//!   non-positive position becomes the item's current one-based position among the
//!   emitted items.
//! - A video object exists only when a video with a non-blank URL is supplied. Its
//!   thumbnail, upload date and duration members are added only when present or
//!   positive.
//! - The video Twitter card is `player` for a video with a non-blank URL and
//!   `summary_large_image` otherwise.
//!
//! # JSON text
//!
//! Documents are serialized by the workspace JSON facility with the object keys in
//! sorted order and with HTML-sensitive characters in string values escaped as
//! `\u003c`, `\u003e`, `\u0026` and the two JavaScript line separators. The result is
//! JSON text bound for a script element; it is data, not authored markup.

use effect::memory::{Buffer, MemoryError};
use serde::{Serialize, ser::SerializeSeq};
use serde_json::{Map, Value, ser::Formatter};
use std::num::{NonZeroU8, NonZeroUsize};

use crate::byte_text::BufferWriter;

/// One rendered meta tag.
#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize)]
pub struct MetaTag {
    /// The `name` attribute value.
    #[serde(rename = "Name")]
    pub name: String,
    /// The `property` attribute value.
    #[serde(rename = "Property")]
    pub property: String,
    /// The `content` attribute value.
    #[serde(rename = "Content")]
    pub content: String,
}

/// The structured facts of one video.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct StructuredVideo {
    /// The video title.
    pub title: String,
    /// The video description.
    pub description: String,
    /// The video URL used for content and embedding.
    pub url: String,
    /// The thumbnail URL.
    pub thumbnail_url: String,
    /// The publication value.
    pub published_at: String,
    /// The duration in seconds.
    pub duration_seconds: i64,
    /// The player width.
    pub width: i64,
    /// The player height.
    pub height: i64,
}

/// One item-list entry.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct ItemListEntry {
    /// The declared one-based position; a non-positive value derives one.
    pub position: i64,
    /// The entry URL.
    pub url: String,
    /// The entry name.
    pub name: String,
}

/// Describes one schema object document.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SchemaObjectJSONLDInput {
    /// The schema.org type.
    pub schema_type: String,
    /// The caller-provided properties.
    pub props: Map<String, Value>,
    /// The structured video, when the object has one.
    pub video: Option<StructuredVideo>,
    /// Whether string property values are trimmed and blank values skipped.
    pub trim_string: bool,
}

/// Row-to-entry builder callback returning `(entry, include)` for each indexed input row.
type ItemListEntryBuilder<'a, Row> = dyn Fn(usize, &Row) -> (ItemListEntry, bool) + 'a;

/// Build item-list entries, preserving each row's original one-based position.
///
/// Absent rows or an absent build callback produce no entries. A refused row is
/// skipped, and an entry's non-positive position becomes the row's one-based index.
#[must_use]
pub fn build_item_list_entries<Row>(
    rows: &[Row],
    build: Option<&ItemListEntryBuilder<'_, Row>>,
) -> Vec<ItemListEntry> {
    let Some(build) = build else {
        return Vec::new();
    };
    if rows.is_empty() {
        return Vec::new();
    }
    let mut entries = Vec::with_capacity(rows.len());
    for (index, row) in rows.iter().enumerate() {
        let (mut entry, ok) = build(index, row);
        if !ok {
            continue;
        }
        if entry.position <= 0
            && let Some(one_based) = index.checked_add(1).and_then(|pos| i64::try_from(pos).ok())
        {
            entry.position = one_based;
        }
        entries.push(entry);
    }
    entries
}

/// Build one schema object document.
///
/// The context and the caller's trimmed schema type are always present. Every
/// property is read without changing the caller's map.
#[must_use]
pub fn schema_object_json_ld(input: SchemaObjectJSONLDInput) -> String {
    let mut data = Map::new();
    data.insert(
        "@context".to_owned(),
        Value::String("https://schema.org".to_owned()),
    );
    data.insert(
        "@type".to_owned(),
        Value::String(input.schema_type.trim().to_owned()),
    );
    for (key, value) in input.props {
        let key = key.trim();
        if key.is_empty() || value.is_null() {
            continue;
        }
        if input.trim_string
            && let Value::String(raw) = &value
        {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                continue;
            }
            data.insert(key.to_owned(), Value::String(trimmed.to_owned()));
            continue;
        }
        data.insert(key.to_owned(), value);
    }
    schema_object_json_ld_from_map(&mut data, input.video.as_ref())
}

/// Build one collection page document.
#[must_use]
pub fn collection_page_json_ld(name: &str, description: &str, url: &str, count: i64) -> String {
    json_ld_serializable(&CollectionPageRef {
        context: "https://schema.org",
        kind: "CollectionPage",
        description: description.trim(),
        name: name.trim(),
        number_of_items: count,
        url: url.trim(),
    })
}

/// Build one item-list document.
#[must_use]
pub fn item_list_json_ld(name: &str, url: &str, entries: &[ItemListEntry]) -> String {
    json_ld_serializable(&ItemListRef {
        context: "https://schema.org",
        kind: "ItemList",
        items: ItemsRef(entries),
        name: name.trim(),
        url: url.trim(),
    })
}

/// Build the collection-page and item-list documents in that order.
#[must_use]
pub fn collection_list_json_ld_blocks(
    name: &str,
    description: &str,
    url: &str,
    count: i64,
    entries: &[ItemListEntry],
) -> Vec<String> {
    vec![
        collection_page_json_ld(name, description, url, count),
        item_list_json_ld(name, url, entries),
    ]
}

/// Add the schema context and video object to the caller's map and serialize it.
///
/// The caller's map keeps the added members. The video member is added only when a
/// video with a non-blank URL is supplied.
#[must_use]
pub fn schema_object_json_ld_from_map(
    data: &mut Map<String, Value>,
    video: Option<&StructuredVideo>,
) -> String {
    if !data.contains_key("@context") {
        data.insert(
            "@context".to_owned(),
            Value::String("https://schema.org".to_owned()),
        );
    }
    if let Some(video_data) = video_object_json_ld(video) {
        data.insert("video".to_owned(), Value::Object(video_data));
    }
    json_ld(data)
}

/// Build one typed schema node.
///
/// The node always carries the trimmed type. Property keys are trimmed; blank keys,
/// absent values and blank string values are skipped.
#[must_use]
pub fn schema_typed_node(schema_type: &str, props: &Map<String, Value>) -> Map<String, Value> {
    let mut node = Map::new();
    node.insert(
        "@type".to_owned(),
        Value::String(schema_type.trim().to_owned()),
    );
    for (key, value) in props {
        let key = key.trim();
        if key.is_empty() || value.is_null() {
            continue;
        }
        if let Value::String(raw) = value {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                continue;
            }
            node.insert(key.to_owned(), Value::String(trimmed.to_owned()));
            continue;
        }
        node.insert(key.to_owned(), value.clone());
    }
    node
}

/// Build one video object node.
///
/// An absent video or a video with a blank URL yields no node. The thumbnail, upload
/// date and duration members are added only when present or positive.
#[must_use]
pub fn video_object_json_ld(video: Option<&StructuredVideo>) -> Option<Map<String, Value>> {
    let video = video?;
    let url = video.url.trim();
    if url.is_empty() {
        return None;
    }
    let mut data = Map::new();
    data.insert("@type".to_owned(), Value::String("VideoObject".to_owned()));
    data.insert(
        "name".to_owned(),
        Value::String(video.title.trim().to_owned()),
    );
    data.insert(
        "description".to_owned(),
        Value::String(video.description.trim().to_owned()),
    );
    data.insert("contentUrl".to_owned(), Value::String(url.to_owned()));
    data.insert("embedUrl".to_owned(), Value::String(url.to_owned()));
    let thumbnail = video.thumbnail_url.trim();
    if !thumbnail.is_empty() {
        data.insert(
            "thumbnailUrl".to_owned(),
            Value::String(thumbnail.to_owned()),
        );
    }
    let published = video.published_at.trim();
    if !published.is_empty() {
        data.insert("uploadDate".to_owned(), Value::String(published.to_owned()));
    }
    if video.duration_seconds > 0 {
        data.insert(
            "duration".to_owned(),
            Value::String(format!("PT{}S", video.duration_seconds)),
        );
    }
    Some(data)
}

/// Build the Open Graph video metadata.
///
/// An absent video or a video with a blank URL yields no tags. A positive duration
/// adds its duration tag after the video tag.
#[must_use]
pub fn video_open_graph_meta(video: Option<&StructuredVideo>) -> Vec<MetaTag> {
    let Some(video) = video else {
        return Vec::new();
    };
    let url = video.url.trim();
    if url.is_empty() {
        return Vec::new();
    }
    let mut tags = vec![MetaTag {
        property: "og:video".to_owned(),
        content: url.to_owned(),
        ..MetaTag::default()
    }];
    if video.duration_seconds > 0 {
        tags.push(MetaTag {
            property: "og:video:duration".to_owned(),
            content: video.duration_seconds.to_string(),
            ..MetaTag::default()
        });
    }
    tags
}

/// Resolve the video Twitter card type.
#[must_use]
pub fn video_twitter_card(video: Option<&StructuredVideo>) -> String {
    let Some(video) = video else {
        return "summary_large_image".to_owned();
    };
    if video.url.trim().is_empty() {
        return "summary_large_image".to_owned();
    }
    "player".to_owned()
}

/// Build the Twitter player metadata.
///
/// An absent video or a video with a blank URL yields no tags. Positive width and
/// height add their tags after the player tag.
#[must_use]
pub fn video_twitter_meta(video: Option<&StructuredVideo>) -> Vec<MetaTag> {
    let Some(video) = video else {
        return Vec::new();
    };
    let url = video.url.trim();
    if url.is_empty() {
        return Vec::new();
    }
    let mut tags = vec![MetaTag {
        name: "twitter:player".to_owned(),
        content: url.to_owned(),
        ..MetaTag::default()
    }];
    if video.width > 0 {
        tags.push(MetaTag {
            name: "twitter:player:width".to_owned(),
            content: video.width.to_string(),
            ..MetaTag::default()
        });
    }
    if video.height > 0 {
        tags.push(MetaTag {
            name: "twitter:player:height".to_owned(),
            content: video.height.to_string(),
            ..MetaTag::default()
        });
    }
    tags
}

/// Serialize one JSON object as compact JSON text.
#[must_use]
pub fn json_ld(data: &Map<String, Value>) -> String {
    json_ld_serializable(data)
}

/// Serialize any `Serialize` JSON-LD document into an HTML-safe compact JSON string.
fn json_ld_serializable(document: &impl Serialize) -> String {
    let mut buffer = Vec::new();
    let mut serializer = serde_json::Serializer::with_formatter(&mut buffer, HtmlSafeFormatter);
    match document.serialize(&mut serializer) {
        Ok(()) => String::from_utf8(buffer).unwrap_or_else(|_| String::new()),
        Err(_) => String::new(),
    }
}

/// Explicit structural bounds for writing caller-provided JSON-LD.
#[derive(Clone, Copy)]
pub struct JsonLdLimits {
    /// Maximum number of values, including the root object.
    pub nodes: NonZeroUsize,
    /// Maximum nesting depth, with the root at depth one.
    pub depth: NonZeroU8,
}

/// Failure to write a complete JSON-LD document.
#[derive(Debug)]
pub enum JsonLdWriteError {
    /// The selected prepared storage could not hold the document.
    Memory(
        /// Memory refusal while writing the structured data.
        MemoryError,
    ),
    /// A structural bound was exceeded during traversal.
    StructureLimit,
    /// The serializer could not encode the structured data.
    Encoding(
        /// Original JSON serializer error.
        serde_json::Error,
    ),
}

impl std::fmt::Display for JsonLdWriteError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Memory(error) => write!(formatter, "{error}"),
            Self::StructureLimit => formatter.write_str("JSON-LD structure exceeds its limit"),
            Self::Encoding(error) => write!(formatter, "{error}"),
        }
    }
}

impl std::error::Error for JsonLdWriteError {}

/// Write a borrowed JSON-LD object with the existing HTML-safe escapes.
///
/// # Errors
/// Returns a structure-limit, encoding or output-capacity error. A write failure restores the original output prefix.
pub fn write_json_ld(
    data: &Map<String, Value>,
    limits: JsonLdLimits,
    output: &mut Buffer<'_>,
) -> Result<(), JsonLdWriteError> {
    let mut remaining = limits.nodes.get() - 1;
    for value in data.values() {
        check_json_value(value, limits.depth.get() - 1, &mut remaining)?;
    }
    write_json_document(data, output)
}

/// Recursively verify node count and nesting depth bounds on a caller-supplied JSON value.
fn check_json_value(
    value: &Value,
    levels: u8,
    remaining: &mut usize,
) -> Result<(), JsonLdWriteError> {
    if levels == 0 || *remaining == 0 {
        return Err(JsonLdWriteError::StructureLimit);
    }
    *remaining -= 1;
    match value {
        Value::Array(values) => {
            for child in values {
                check_json_value(child, levels - 1, remaining)?;
            }
        }
        Value::Object(values) => {
            for child in values.values() {
                check_json_value(child, levels - 1, remaining)?;
            }
        }
        Value::Null | Value::Bool(_) | Value::Number(_) | Value::String(_) => {}
    }
    Ok(())
}

/// Serialize a JSON-LD document into a prepared buffer, rolling back on failure.
fn write_json_document(
    document: &impl Serialize,
    output: &mut Buffer<'_>,
) -> Result<(), JsonLdWriteError> {
    let start = output.len();
    let mut output = std::mem::DropGuard::new(output, move |output| output.truncate(start));
    {
        let mut writer = BufferWriter::new(&mut output);
        let mut serializer = serde_json::Serializer::with_formatter(&mut writer, HtmlSafeFormatter);
        document.serialize(&mut serializer).map_err(|error| {
            writer
                .memory_error()
                .map_or(JsonLdWriteError::Encoding(error), JsonLdWriteError::Memory)
        })?;
    }
    let _ = std::mem::DropGuard::dismiss(output);
    Ok(())
}

/// Write item-list JSON-LD in the established key order without collecting an item array.
///
/// # Errors
/// Returns a structure-limit, encoding or output-capacity error. A write failure restores the original output prefix.
pub fn write_item_list_json_ld(
    name: &str,
    url: &str,
    entries: &[ItemListEntry],
    maximum_entries: NonZeroUsize,
    output: &mut Buffer<'_>,
) -> Result<(), JsonLdWriteError> {
    if entries.len() > maximum_entries.get() {
        return Err(JsonLdWriteError::StructureLimit);
    }
    write_json_document(
        &ItemListRef {
            context: "https://schema.org",
            kind: "ItemList",
            items: ItemsRef(entries),
            name: name.trim(),
            url: url.trim(),
        },
        output,
    )
}

/// Borrowed `CollectionPage` JSON-LD serialization view.
#[derive(Serialize)]
struct CollectionPageRef<'a> {
    /// Schema.org context URI.
    #[serde(rename = "@context")]
    context: &'static str,
    /// Schema.org node type (`CollectionPage`).
    #[serde(rename = "@type")]
    kind: &'static str,
    /// Trimmed collection description.
    description: &'a str,
    /// Trimmed collection name.
    name: &'a str,
    /// Total item count in the collection.
    #[serde(rename = "numberOfItems")]
    number_of_items: i64,
    /// Trimmed canonical collection URL.
    url: &'a str,
}

/// Borrowed `ItemList` JSON-LD serialization view.
#[derive(Serialize)]
struct ItemListRef<'a> {
    /// Schema.org context URI.
    #[serde(rename = "@context")]
    context: &'static str,
    /// Schema.org node type (`ItemList`).
    #[serde(rename = "@type")]
    kind: &'static str,
    /// Streaming sequence of non-blank `ListItem` entries.
    #[serde(rename = "itemListElement")]
    items: ItemsRef<'a>,
    /// Trimmed item-list name.
    name: &'a str,
    /// Trimmed item-list URL.
    url: &'a str,
}

/// Borrowed slice wrapper serializing filtered `ItemListEntry` values without allocating a vector.
struct ItemsRef<'a>(
    /// Candidate item-list entries streamed in order.
    &'a [ItemListEntry],
);

impl Serialize for ItemsRef<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut output = serializer.serialize_seq(None)?;
        let mut position = 0i64;
        for entry in self.0 {
            let url = entry.url.trim();
            let name = entry.name.trim();
            if url.is_empty() && name.is_empty() {
                continue;
            }
            position = position.saturating_add(1);
            let item = ItemRef {
                kind: "ListItem",
                name,
                url,
                position: if entry.position > 0 {
                    entry.position
                } else {
                    position
                },
            };
            output.serialize_element(&item)?;
        }
        output.end()
    }
}

/// Borrowed `ListItem` JSON-LD serialization view.
#[derive(Serialize)]
struct ItemRef<'a> {
    /// Schema.org item type (`ListItem`).
    #[serde(rename = "@type")]
    kind: &'static str,
    /// Trimmed item name.
    name: &'a str,
    /// Positive 1-based list position.
    position: i64,
    /// Trimmed item URL.
    url: &'a str,
}

/// A JSON formatter that escapes HTML-sensitive string characters.
///
/// The escaped forms are the `\u003c`, `\u003e`, `\u0026`, `\u2028` and `\u2029`
/// sequences, which keep the JSON text safe to embed in an HTML script element
/// without changing its decoded value.
struct HtmlSafeFormatter;

impl Formatter for HtmlSafeFormatter {
    fn write_string_fragment<W>(&mut self, writer: &mut W, fragment: &str) -> std::io::Result<()>
    where
        W: ?Sized + std::io::Write,
    {
        let mut start = 0_usize;
        for (index, character) in fragment.char_indices() {
            let escaped = match character {
                '<' => Some("\\u003c"),
                '>' => Some("\\u003e"),
                '&' => Some("\\u0026"),
                '\u{2028}' => Some("\\u2028"),
                '\u{2029}' => Some("\\u2029"),
                _ => None,
            };
            let Some(escaped) = escaped else {
                continue;
            };
            if let Some(slice) = fragment.get(start..index) {
                writer.write_all(slice.as_bytes())?;
            }
            writer.write_all(escaped.as_bytes())?;
            start = index + character.len_utf8();
        }
        if let Some(slice) = fragment.get(start..) {
            writer.write_all(slice.as_bytes())?;
        }
        Ok(())
    }
}
