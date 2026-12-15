//! Ordered updates for stored media JSON objects.

use super::{ContentMediaItem, ContentVideo, ContentVideoMetadata, ContentVideoProvider};
use serde::de::{DeserializeSeed, IgnoredAny, MapAccess, SeqAccess, Visitor};
use std::fmt;

/// Folds a short stored key into scratch space for matching, or returns an empty key when it cannot fit.
fn field_key<'a>(key: &str, storage: &'a mut [u8; 16]) -> &'a str {
    let mut length = 0;
    for character in key.chars() {
        let byte = match character {
            '\u{212a}' => b'k',
            '\u{017f}' => b's',
            ascii if ascii.is_ascii() => {
                let Ok(byte) = u8::try_from(u32::from(ascii)) else {
                    return "";
                };
                byte.to_ascii_lowercase()
            }
            _ => return "",
        };
        let Some(destination) = storage.get_mut(length) else {
            return "";
        };
        *destination = byte;
        length += 1;
    }
    storage
        .get(..length)
        .and_then(|key| std::str::from_utf8(key).ok())
        .map_or("", |value| value)
}

/// A destination that accepts ordered updates from a stored JSON object.
trait Object {
    /// Applies recognized entries in wire order, leaving absent entries untouched.
    fn read_map<'de, M: MapAccess<'de>>(&mut self, map: M) -> Result<(), M::Error>;
}

/// Deserializes an optional object directly into an existing destination.
struct ObjectSeed<'a, T>(
    /// Destination whose members receive non-null updates.
    &'a mut T,
);
impl<'de, T: Object> DeserializeSeed<'de> for ObjectSeed<'_, T> {
    /// The destination receives updates in place instead of returning a replacement.
    type Value = ();
    /// Dispatches a null or object value to the in-place visitor.
    fn deserialize<D: serde::Deserializer<'de>>(self, decoder: D) -> Result<(), D::Error> {
        decoder.deserialize_option(self)
    }
}
impl<'de, T: Object> Visitor<'de> for ObjectSeed<'_, T> {
    /// Deserialization updates the borrowed destination in place.
    type Value = ();
    /// Reports the optional stored media object accepted by this visitor.
    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("a stored media object or null")
    }
    /// Leaves the destination unchanged for a null object.
    fn visit_none<E: serde::de::Error>(self) -> Result<(), E> {
        Ok(())
    }
    /// Reads the present value as a JSON map.
    fn visit_some<D: serde::Deserializer<'de>>(self, decoder: D) -> Result<(), D::Error> {
        decoder.deserialize_map(self)
    }
    /// Applies the object's recognized members to the destination.
    fn visit_map<M: MapAccess<'de>>(self, map: M) -> Result<(), M::Error> {
        self.0.read_map(map)
    }
}

/// Builds a map reader that applies non-null members in order and consumes unknown entries.
macro_rules! object_fields {
    ($object:ty, {$($key:literal => $field:ident : $value:ty),* $(,)?}) => {
        impl Object for $object {
            fn read_map<'de, M: MapAccess<'de>>(&mut self, mut map: M) -> Result<(), M::Error> {
                while let Some(key) = map.next_key::<String>()? {
                    match field_key(&key, &mut [0; 16]) {
                        $($key => if let Some(value) = map.next_value::<Option<$value>>()? {
                            self.$field = value;
                        },)*
                        _ => { map.next_value::<IgnoredAny>()?; }
                    }
                }
                Ok(())
            }
        }
    };
}

object_fields!(ContentVideoProvider, {
    "name" => name: crate::commands::InputBytes,
    "base-url" => base_url: String,
});
object_fields!(ContentVideoMetadata, {
    "description" => description: crate::commands::InputBytes,
    "thumbnail" => thumbnail: crate::commands::InputBytes,
    "duration" => duration: i64,
    "width" => width: i64,
    "height" => height: i64,
    "provider-id" => provider_id: String,
    "provider-url" => provider_url: String,
    "published-at" => published_at: String,
});
object_fields!(ContentMediaItem, {
    "id" => id: crate::commands::InputBytes,
    "role" => role: String,
    "type" => kind: String,
    "url" => url: crate::commands::InputBytes,
    "thumbnail" => thumbnail: crate::commands::InputBytes,
    "alt" => alt: crate::commands::InputBytes,
    "title" => title: crate::commands::InputBytes,
    "description" => description: crate::commands::InputBytes,
    "provider" => provider: crate::commands::InputBytes,
    "duration" => duration: i64,
    "width" => width: i64,
    "height" => height: i64,
});

/// Updates a video together with its nested provider, metadata and tags.
struct VideoReader<'a> {
    /// Video updated in place as recognized members arrive.
    video: &'a mut ContentVideo,
    /// Optional admission limit for the video tag sequence.
    tags: Option<&'a mut TagBudget>,
}

/// Tracks the maximum tag count and identifies capacity failures to the outer decoder.
struct TagBudget {
    /// Maximum number of tag entries admitted from a sequence.
    limit: usize,
    /// Whether the input contained an entry beyond the admitted tag count.
    full: bool,
}

impl Object for VideoReader<'_> {
    /// Applies top-level video members and trims reused tag slots to the decoded length.
    fn read_map<'de, M: MapAccess<'de>>(&mut self, mut map: M) -> Result<(), M::Error> {
        let mut tags_length = self.video.tags.len();
        while let Some(key) = map.next_key::<String>()? {
            match field_key(&key, &mut [0; 16]) {
                "id" => {
                    if let Some(value) = map.next_value()? {
                        self.video.id = value;
                    }
                }
                "title" => {
                    if let Some(value) = map.next_value()? {
                        self.video.title = value;
                    }
                }
                "url" => {
                    if let Some(value) = map.next_value()? {
                        self.video.url = value;
                    }
                }
                "series" => {
                    if let Some(value) = map.next_value()? {
                        self.video.series = value;
                    }
                }
                "provider" => map.next_value_seed(ObjectSeed(&mut self.video.provider))?,
                "metadata" => map.next_value_seed(ObjectSeed(&mut self.video.metadata))?,
                "tags" => map.next_value_seed(TagsSeed {
                    values: &mut self.video.tags,
                    length: &mut tags_length,
                    budget: self.tags.as_deref_mut(),
                })?,
                _ => {
                    map.next_value::<IgnoredAny>()?;
                }
            }
        }
        self.video.tags.truncate(tags_length);
        Ok(())
    }
}

/// Fills or reuses video tag slots while tracking the new logical end.
struct TagsSeed<'a> {
    /// Tag vector whose existing slots may be reused by later updates.
    values: &'a mut Vec<String>,
    /// Logical tag count to apply after decoding the containing video.
    length: &'a mut usize,
    /// Optional budget that rejects excess tags before growing the vector.
    budget: Option<&'a mut TagBudget>,
}
impl<'de> DeserializeSeed<'de> for TagsSeed<'_> {
    /// The decoded sequence is written to the borrowed tag slots.
    type Value = ();
    /// Dispatches a null or string array to the in-place tag visitor.
    fn deserialize<D: serde::Deserializer<'de>>(self, decoder: D) -> Result<(), D::Error> {
        decoder.deserialize_option(self)
    }
}
impl<'de> Visitor<'de> for TagsSeed<'_> {
    /// The visitor updates the tag slots rather than returning a new list.
    type Value = ();
    /// Reports the accepted shape when a tag value cannot be read.
    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("a string array or null")
    }
    /// Clears the reusable tag slots and the logical count for null.
    fn visit_none<E: serde::de::Error>(self) -> Result<(), E> {
        self.values.clear();
        *self.length = 0;
        Ok(())
    }
    /// Reads the present value as a sequence of optional strings.
    fn visit_some<D: serde::Deserializer<'de>>(self, decoder: D) -> Result<(), D::Error> {
        decoder.deserialize_seq(self)
    }
    /// Reuses the existing slots, enforcing tag capacity before accepting another item.
    fn visit_seq<S: SeqAccess<'de>>(mut self, mut sequence: S) -> Result<(), S::Error> {
        let mut length = 0;
        loop {
            if let Some(budget) = self.budget.as_deref_mut()
                && length == budget.limit
            {
                if sequence.next_element::<IgnoredAny>()?.is_some() {
                    budget.full = true;
                    return Err(serde::de::Error::custom("prepared media tag capacity"));
                }
                break;
            }
            let Some(value) = sequence.next_element::<Option<String>>()? else {
                break;
            };
            if length == self.values.len() {
                self.values.push(String::new());
            }
            if let Some(value) = value {
                let destination = self
                    .values
                    .get_mut(length)
                    .ok_or_else(|| serde::de::Error::custom("media tag position"))?;
                *destination = value;
            }
            length += 1;
        }
        if length == 0 {
            self.values.clear();
        }
        *self.length = length;
        Ok(())
    }
}

/// Reads an optional stored media list into an owned vector.
struct ItemsSeed<'a>(
    /// Result slot left empty for a null document.
    &'a mut Option<Vec<ContentMediaItem>>,
);
impl<'de> DeserializeSeed<'de> for ItemsSeed<'_> {
    /// The decoded media array is published through the borrowed result slot.
    type Value = ();
    /// Reads the optional stored media collection.
    fn deserialize<D: serde::Deserializer<'de>>(self, decoder: D) -> Result<(), D::Error> {
        decoder.deserialize_option(self)
    }
}
impl<'de> Visitor<'de> for ItemsSeed<'_> {
    /// The visitor writes the decoded list to the result slot.
    type Value = ();
    /// Reports the accepted stored media list shape.
    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("a stored media array or null")
    }
    /// Leaves the result slot unchanged for null.
    fn visit_none<E: serde::de::Error>(self) -> Result<(), E> {
        Ok(())
    }
    /// Dispatches a present media collection to the sequence visitor.
    fn visit_some<D: serde::Deserializer<'de>>(self, decoder: D) -> Result<(), D::Error> {
        decoder.deserialize_seq(self)
    }
    /// Builds media items in wire order, defaulting fields of null entries.
    fn visit_seq<S: SeqAccess<'de>>(self, mut sequence: S) -> Result<(), S::Error> {
        let mut items = Vec::new();
        loop {
            let mut item = ContentMediaItem::default();
            if sequence.next_element_seed(ObjectSeed(&mut item))?.is_none() {
                break;
            }
            items.push(item);
        }
        *self.0 = Some(items);
        Ok(())
    }
}

/// Normalizes legacy JSON string tokens and integer negative zeros before decoding.
fn document(raw: &[u8]) -> Vec<u8> {
    let repaired =
        crate::json_text::normalize_json_string_tokens(raw).unwrap_or_else(|| raw.to_vec());
    crate::json_text::normalize_integer_negative_zero(&repaired)
}

/// Normalizes and decodes one stored video document.
pub(super) fn video(raw: &[u8]) -> Result<ContentVideo, serde_json::Error> {
    let document = document(raw);
    video_document(&document)
}

/// Decodes a normalized video object and rejects trailing JSON content.
pub(super) fn video_document(document: &[u8]) -> Result<ContentVideo, serde_json::Error> {
    let mut decoder = serde_json::Deserializer::from_slice(document);
    let mut video = ContentVideo::default();
    ObjectSeed(&mut VideoReader {
        video: &mut video,
        tags: None,
    })
    .deserialize(&mut decoder)?;
    decoder.end()?;
    Ok(video)
}

/// Decodes video metadata while enforcing the caller's tag limit.
pub(super) fn bounded_video_document(
    document: &[u8],
    maximum_tags: usize,
) -> Result<ContentVideo, super::PreparedMediaError> {
    let mut decoder = serde_json::Deserializer::from_slice(document);
    let mut video = ContentVideo::default();
    let mut tags = TagBudget {
        limit: maximum_tags,
        full: false,
    };
    let result = ObjectSeed(&mut VideoReader {
        video: &mut video,
        tags: Some(&mut tags),
    })
    .deserialize(&mut decoder);
    if tags.full {
        return Err(super::PreparedMediaError::Memory(
            effect::memory::MemoryError::NoSlot,
        ));
    }
    result.map_err(super::PreparedMediaError::Json)?;
    decoder.end().map_err(super::PreparedMediaError::Json)?;
    Ok(video)
}

/// Normalizes and decodes an optional media item list.
pub(super) fn items(raw: &[u8]) -> Result<Option<Vec<ContentMediaItem>>, serde_json::Error> {
    let document = document(raw);
    let mut decoder = serde_json::Deserializer::from_slice(&document);
    let mut items = None;
    ItemsSeed(&mut items).deserialize(&mut decoder)?;
    decoder.end()?;
    Ok(items)
}

/// Decodes an optional media list directly into bounded item storage.
struct FixedItems<'a, 'memory> {
    /// Prepared item vector that receives decoded records in wire order.
    output: &'a mut effect::memory::FixedVector<'memory, ContentMediaItem>,
    /// Capacity flag used to distinguish overflow from invalid JSON.
    full: &'a mut bool,
}
impl<'de> DeserializeSeed<'de> for FixedItems<'_, '_> {
    /// Indicates whether an array was present.
    type Value = bool;

    /// Dispatches the bounded item decoder across null and present values.
    fn deserialize<D: serde::Deserializer<'de>>(self, decoder: D) -> Result<bool, D::Error> {
        decoder.deserialize_option(self)
    }
}
impl<'de> Visitor<'de> for FixedItems<'_, '_> {
    /// True when a list was present, even if it contained no items.
    type Value = bool;

    /// Reports the optional bounded list shape accepted by this visitor.
    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("a bounded stored media array or null")
    }

    /// Returns absence for null and leaves the prepared vector untouched.
    fn visit_none<E: serde::de::Error>(self) -> Result<bool, E> {
        Ok(false)
    }

    /// Reads present media items as an array.
    fn visit_some<D: serde::Deserializer<'de>>(self, decoder: D) -> Result<bool, D::Error> {
        decoder.deserialize_seq(self)
    }

    /// Consumes records up to capacity and checks for overflow before publishing success.
    fn visit_seq<S: SeqAccess<'de>>(self, mut sequence: S) -> Result<bool, S::Error> {
        while self.output.len() < self.output.capacity() {
            let mut item = ContentMediaItem::default();
            if sequence.next_element_seed(ObjectSeed(&mut item))?.is_none() {
                return Ok(true);
            }
            self.output.push(item).map_err(|_| {
                *self.full = true;
                serde::de::Error::custom("prepared media item capacity")
            })?;
        }
        if sequence.next_element::<IgnoredAny>()?.is_some() {
            *self.full = true;
            return Err(serde::de::Error::custom("prepared media item capacity"));
        }
        Ok(true)
    }
}

/// Decodes a media item array into prepared storage and distinguishes capacity from JSON errors.
pub(super) fn fixed_items(
    document: &[u8],
    output: &mut effect::memory::FixedVector<'_, ContentMediaItem>,
) -> Result<bool, super::PreparedMediaError> {
    let mut decoder = serde_json::Deserializer::from_slice(document);
    let mut full = false;
    let result = FixedItems {
        output,
        full: &mut full,
    }
    .deserialize(&mut decoder);
    if full {
        return Err(super::PreparedMediaError::Memory(
            effect::memory::MemoryError::NoSlot,
        ));
    }
    let present = result.map_err(super::PreparedMediaError::Json)?;
    decoder.end().map_err(super::PreparedMediaError::Json)?;
    Ok(present)
}
