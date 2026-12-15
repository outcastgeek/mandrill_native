//! Content text, tag, slug and JSON helpers.
//!
//! The owner supplies pointer/optional strings, tag list decoding and encoding, slug
//! derivation, delimited value splitting, the keyed text-object helpers, the paired
//! delimited JSON helpers and the HTML sanitizer entry point (whose policy and engine
//! are the private `sanitize` module).
//!
//! Details that are easy to lose:
//!
//! - `TagsFromJSON` accepts only a JSON array of strings (or `null`); an empty
//!   array, a malformed document, a non-array document and an array holding a
//!   non-string, non-`null` element all yield no tags. A `null` element is the zero
//!   string, so `[null,"x"]` decodes to
//!   `["","x"]`.
//! - `TagsToJSON` returns `[]` for blank input and encodes the delimited values in
//!   their source order.
//! - JSON output follows the JSON encoder's sorted-key, compact form:
//!   strings escape `"`, `\`, the control characters, `<`, `>`, `&` (as
//!   `\u003c`, `\u003e`, `\u0026`) and `U+2028`/`U+2029`, and object members are
//!   written in sorted key order. `TagsToJSON`, `JSONTextObjectPointer` and
//!   `DelimitedJSONTextPairs` all produce the same bytes.
//! - `Slugify` lowercases, collapses every run of characters outside `[a-z0-9]`
//!   into one `-`, trims leading and trailing separators, and rejects slugs that
//!   exceed the caller-supplied maximum length rather than truncating silently.
//! - `SplitDelimitedValues` splits on newline, carriage return, comma and semicolon
//!   and drops blank values.
//! - `JSONTextObjectValue` and `JSONTextPairValues` return blank values (never an
//!   error) for a malformed document. A `null` member or record slot decodes to the
//!   zero string/empty record instead of rejecting the
//!   document, and a paired record whose two keys are equal keeps the second value,
//!   because a map assignment overwrites the first.
//! - `DelimitedJSONTextPairs` pairs values by index, keeps the later values of the
//!   longer list, skips an index where both values are blank and returns `[]` when
//!   no record survives.
//!
//! Every function here is pure. The HTML sanitizer's policy, URL component adapter
//! and native tokenizer/serializer boundaries are documented in `sanitize`.

use std::collections::BTreeMap;
use std::fmt;
use std::num::NonZeroUsize;

use super::sanitize::sanitize_html as sanitize_with_content_policy;

/// Typed error returned when a derived slug exceeds the caller-configured character limit.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SlugTooLongError {
    /// Caller-configured maximum length in ASCII slug characters.
    pub limit: NonZeroUsize,
}

impl fmt::Display for SlugTooLongError {
    /// Render a concise diagnostic identifying the violated slug length limit.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            formatter,
            "slug exceeds maximum length of {} characters",
            self.limit
        )
    }
}

impl std::error::Error for SlugTooLongError {}

/// Dereference an optional string, or the empty string.
#[must_use]
pub fn ptr_or_empty(value: Option<&str>) -> String {
    value.map_or_else(String::new, str::to_owned)
}

/// Dereference a trimmed optional string, or the empty string.
#[must_use]
pub fn string_value(value: Option<&str>) -> String {
    ptr_or_empty(value).trim().to_owned()
}

/// Wrap a non-blank trimmed string, or no value.
#[must_use]
pub fn optional_string(value: &str) -> Option<String> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_owned())
    }
}

/// Decode a stored tag list.
///
/// `null`, an empty array, a malformed document, a non-array document and an array
/// holding an incompatible element all yield no tags. A `null` element is the zero
/// string, so it is kept as the empty string rather than rejecting the document.
#[must_use]
pub fn tags_from_json(tags_json: &str) -> Vec<String> {
    if tags_json.is_empty() || tags_json == "[]" {
        return Vec::new();
    }
    let Some(document) = crate::json_text::normalize_json_string_tokens(tags_json.as_bytes())
    else {
        return Vec::new();
    };
    match serde_json::from_slice::<Option<Vec<Option<String>>>>(&document) {
        Ok(Some(tags)) => {
            let mut decoded = Vec::with_capacity(tags.len());
            for tag in tags {
                if let Some(text) = tag {
                    decoded.push(text);
                } else {
                    decoded.push(String::new());
                }
            }
            decoded
        }
        Ok(None) | Err(_) => Vec::new(),
    }
}

/// Render a stored tag list for display, comma-and-space separated.
#[must_use]
pub fn tags_to_string(tags_json: &str) -> String {
    tags_from_json(tags_json).join(", ")
}

/// Encode delimited tags as a stored JSON tag list.
///
/// Blank input stores `[]`; otherwise the delimited values are encoded in source
/// order.
#[must_use]
pub fn tags_to_json(raw: &str) -> String {
    if raw.trim().is_empty() {
        return "[]".to_owned();
    }
    let mut encoded = String::with_capacity(raw.len());
    encoded.push('[');
    let mut first = true;
    for tag in raw
        .split(['\n', '\r', ',', ';'])
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        if !first {
            encoded.push(',');
        }
        first = false;
        push_json_string(&mut encoded, tag);
    }
    encoded.push(']');
    encoded
}

/// Sanitize author-supplied HTML with the content policy.
#[must_use]
pub fn sanitize_html(html: &str) -> String {
    sanitize_with_content_policy(html)
}

/// Derive a stable slug from a title under an explicit caller-supplied character limit.
///
/// # Errors
/// Returns [`SlugTooLongError`] when the derived slug exceeds `max_chars` characters.
pub fn slugify(title: &str, max_chars: NonZeroUsize) -> Result<String, SlugTooLongError> {
    let mut slug = String::new();
    let mut separator_pending = false;
    for character in title.chars() {
        for lowered in character.to_lowercase().take(1) {
            if lowered.is_ascii_lowercase() || lowered.is_ascii_digit() {
                let needs_separator = separator_pending && !slug.is_empty();
                let added = 1usize + usize::from(needs_separator);
                let next_len = slug
                    .len()
                    .checked_add(added)
                    .ok_or(SlugTooLongError { limit: max_chars })?;
                if next_len > max_chars.get() {
                    return Err(SlugTooLongError { limit: max_chars });
                }
                if needs_separator {
                    slug.push('-');
                }
                separator_pending = false;
                slug.push(lowered);
            } else {
                separator_pending = true;
            }
        }
    }
    Ok(slug)
}

/// Build a filename from a slug and an extension.
///
/// A blank slug falls back to the trimmed fallback; an extension gains a leading
/// `.` when it has none.
#[must_use]
pub fn slug_filename(slug: &str, extension: &str, fallback: &str) -> String {
    let slug = slug.trim();
    if slug.is_empty() {
        return fallback.trim().to_owned();
    }
    let extension = extension.trim();
    let needs_dot = !extension.is_empty() && !extension.starts_with('.');
    let mut filename = String::with_capacity(slug.len() + extension.len() + usize::from(needs_dot));
    filename.push_str(slug);
    if extension.is_empty() {
        return filename;
    }
    if needs_dot {
        filename.push('.');
    }
    filename.push_str(extension);
    filename
}

/// Split newline-, comma- and semicolon-separated values.
#[must_use]
pub fn split_delimited_values(raw: &str) -> Vec<String> {
    raw.split(['\n', '\r', ',', ';'])
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
        .collect()
}

/// Encode one keyed text object.
///
/// A blank value or key yields no document.
#[must_use]
pub fn json_text_object_pointer(raw: &str, key: &str) -> Option<String> {
    let raw = raw.trim();
    let key = key.trim();
    if raw.is_empty() || key.is_empty() {
        return None;
    }
    let mut encoded = String::from("{");
    push_json_string(&mut encoded, key);
    encoded.push(':');
    push_json_string(&mut encoded, raw);
    encoded.push('}');
    Some(encoded)
}

/// Decode one keyed text object.
///
/// A `null` member is the zero string, so it decodes to the empty value instead of
/// rejecting the document; a genuinely incompatible member type still rejects it.
#[must_use]
pub fn json_text_object_value(raw: &str, key: &str) -> String {
    let raw = raw.trim();
    let key = key.trim();
    if raw.is_empty() || key.is_empty() {
        return String::new();
    }
    let Some(document) = crate::json_text::normalize_json_string_tokens(raw.as_bytes()) else {
        return String::new();
    };
    serde_json::from_slice::<BTreeMap<String, Option<String>>>(&document).map_or_else(
        |_| String::new(),
        |payload| {
            payload
                .get(key)
                .and_then(std::option::Option::as_deref)
                .map_or_else(String::new, |value| value.trim().to_owned())
        },
    )
}

/// Encode paired delimited values as a JSON record list.
///
/// Values are paired by index; an index whose two values are both blank is skipped
/// and the result is `[]` when no record survives or both keys are blank.
#[must_use]
pub fn delimited_json_text_pairs(
    first_raw: &str,
    second_raw: &str,
    first_key: &str,
    second_key: &str,
) -> String {
    let first_key = first_key.trim();
    let second_key = second_key.trim();
    if first_key.is_empty() && second_key.is_empty() {
        return "[]".to_owned();
    }
    let first_values: Vec<&str> = first_raw
        .split(['\n', '\r', ',', ';'])
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .collect();
    let second_values: Vec<&str> = second_raw
        .split(['\n', '\r', ',', ';'])
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .collect();
    let pair_count = if first_values.len() >= second_values.len() {
        first_values.len()
    } else {
        second_values.len()
    };
    if pair_count == 0 {
        return "[]".to_owned();
    }
    let mut encoded = String::new();
    encoded.push('[');
    for index in 0..pair_count {
        if index > 0 {
            encoded.push(',');
        }
        let first = (!first_key.is_empty())
            .then(|| first_values.get(index).copied())
            .flatten()
            .filter(|value| !value.is_empty());
        let second = (!second_key.is_empty())
            .then(|| second_values.get(index).copied())
            .flatten()
            .filter(|value| !value.is_empty());
        encoded.push('{');
        // Match map insertion semantics in sorted key order: equal keys keep the second value.
        match (first, second) {
            (None, None) => {}
            (Some(first), None) => push_json_pair(&mut encoded, first_key, first),
            (None, Some(second)) => push_json_pair(&mut encoded, second_key, second),
            (Some(first), Some(second)) => match first_key.cmp(second_key) {
                std::cmp::Ordering::Equal => push_json_pair(&mut encoded, second_key, second),
                std::cmp::Ordering::Less => {
                    push_json_pair(&mut encoded, first_key, first);
                    encoded.push(',');
                    push_json_pair(&mut encoded, second_key, second);
                }
                std::cmp::Ordering::Greater => {
                    push_json_pair(&mut encoded, second_key, second);
                    encoded.push(',');
                    push_json_pair(&mut encoded, first_key, first);
                }
            },
        }
        encoded.push('}');
    }
    encoded.push(']');
    encoded
}

/// Decode paired JSON text values.
///
/// The first and second values of every record are trimmed, blanks are dropped and
/// each side is returned newline-separated. A malformed document yields two blank
/// values.
#[must_use]
pub fn json_text_pair_values(raw: &str, first_key: &str, second_key: &str) -> (String, String) {
    let raw = raw.trim();
    let first_key = first_key.trim();
    let second_key = second_key.trim();
    if raw.is_empty() || (first_key.is_empty() && second_key.is_empty()) {
        return (String::new(), String::new());
    }
    let Some(document) = crate::json_text::normalize_json_string_tokens(raw.as_bytes()) else {
        return (String::new(), String::new());
    };
    let Ok(payload) =
        serde_json::from_slice::<Vec<Option<BTreeMap<String, Option<String>>>>>(&document)
    else {
        return (String::new(), String::new());
    };
    let mut first_values: Vec<String> = Vec::new();
    let mut second_values: Vec<String> = Vec::new();
    for item in payload.into_iter().flatten() {
        if !first_key.is_empty()
            && let Some(value) = item.get(first_key).and_then(std::option::Option::as_deref)
        {
            let value = value.trim();
            if !value.is_empty() {
                first_values.push(value.to_owned());
            }
        }
        if !second_key.is_empty()
            && let Some(value) = item.get(second_key).and_then(std::option::Option::as_deref)
        {
            let value = value.trim();
            if !value.is_empty() {
                second_values.push(value.to_owned());
            }
        }
    }
    (first_values.join("\n"), second_values.join("\n"))
}

/// Append one JSON object member.
fn push_json_pair(encoded: &mut String, key: &str, value: &str) {
    push_json_string(encoded, key);
    encoded.push(':');
    push_json_string(encoded, value);
}

/// Append one JSON-encoded string.
///
/// The encoder escapes the quote and the reverse solidus, uses the short forms for
/// newline, carriage return and tab, `\u00XX` for the remaining control characters,
/// and escapes `<`, `>`, `&` and the two JavaScript line separators so the output is
/// safe to embed in HTML.
fn push_json_string(encoded: &mut String, value: &str) {
    encoded.push('"');
    for character in value.chars() {
        match character {
            '"' => encoded.push_str("\\\""),
            '\\' => encoded.push_str("\\\\"),
            '\n' => encoded.push_str("\\n"),
            '\r' => encoded.push_str("\\r"),
            '\t' => encoded.push_str("\\t"),
            '\u{0008}' => encoded.push_str("\\b"),
            '\u{000c}' => encoded.push_str("\\f"),
            '<' => encoded.push_str("\\u003c"),
            '>' => encoded.push_str("\\u003e"),
            '&' => encoded.push_str("\\u0026"),
            '\u{2028}' => encoded.push_str("\\u2028"),
            '\u{2029}' => encoded.push_str("\\u2029"),
            other if u32::from(other) < 0x20 => {
                let code = u32::from(other);
                encoded.push_str("\\u00");
                if let Ok(byte) = u8::try_from(code) {
                    push_lower_hex_byte(encoded, byte);
                }
            }
            other => encoded.push(other),
        }
    }
    encoded.push('"');
}

/// Append one byte as two lowercase hexadecimal digits.
fn push_lower_hex_byte(encoded: &mut String, byte: u8) {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let high = usize::from(byte >> 4);
    let low = usize::from(byte & 0x0f);
    if let Some(digit) = DIGITS.get(high) {
        encoded.push(char::from(*digit));
    }
    if let Some(digit) = DIGITS.get(low) {
        encoded.push(char::from(*digit));
    }
}
