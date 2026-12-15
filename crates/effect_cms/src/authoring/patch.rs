//! Authoring signal patches and their Datastar SSE framing.
//!
//! The patch builders preserve the source map assignments in order: unavailable,
//! status and failure patches, the ready patch with its submit-error clearing and
//! per-field values, and the JSON fallback used when a payload cannot be encoded.
//!
//! The response is authored through the native reply contract: SSE framing is the
//! Datastar event text (`event: datastar-patch-signals`, one `data: signals` line
//! per normalized payload line, a terminating blank line), and the source's SSE
//! headers are applied as the final response fields. The source wrote directly to
//! `net/http`'s writer; native transport delivery and its failures belong to the
//! reply/host boundary, so these builders return a completed reply rather than
//! exposing a writer callback.

use std::collections::BTreeMap;
use std::num::NonZeroUsize;

use effect::{JsonWriter, JsonWriterPolicy, SchemaIssue, SchemaIssueKind, memory::MemoryError};
use effect_server::{Reply, reply};
use http::{HeaderName, HeaderValue, header};
use serde::Serialize;

use super::contracts::{AuthoringTranslationPatchOptions, AuthoringTranslationSignals};
use crate::forms::LocalizedAuthoringSignals;

/// One signal-patch value.
#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(untagged)]
pub enum TranslationSignalValue {
    /// A boolean signal.
    Bool(
        /// Boolean value sent to the client.
        bool,
    ),
    /// A text signal.
    Text(
        /// Text value sent to the client.
        String,
    ),
}

/// One signal patch keyed by the consumer's signal names.
pub type AuthoringTranslationPatch = BTreeMap<String, TranslationSignalValue>;

/// The source's SSE media type.
const SSE_CONTENT_TYPE: &str = "text/event-stream";

/// The unavailable patch.
#[must_use]
pub fn authoring_translation_unavailable_patch(
    signals: &AuthoringTranslationSignals,
    status_text: &str,
) -> AuthoringTranslationPatch {
    let mut patch = AuthoringTranslationPatch::new();
    patch.insert(
        signals.translation_available.clone(),
        TranslationSignalValue::Bool(false),
    );
    patch.insert(
        signals.translating.clone(),
        TranslationSignalValue::Bool(false),
    );
    patch.insert(
        signals.status_text.clone(),
        TranslationSignalValue::Text(status_text.to_owned()),
    );
    patch
}

/// The status-only patch.
#[must_use]
pub fn authoring_translation_status_patch(
    signals: &AuthoringTranslationSignals,
    status_text: &str,
) -> AuthoringTranslationPatch {
    let mut patch = AuthoringTranslationPatch::new();
    patch.insert(
        signals.translating.clone(),
        TranslationSignalValue::Bool(false),
    );
    patch.insert(
        signals.status_text.clone(),
        TranslationSignalValue::Text(status_text.to_owned()),
    );
    patch
}

/// The failure patch: the failed status plus the cleared submit-error signals.
#[must_use]
pub fn authoring_translation_failure_patch(
    options: &AuthoringTranslationPatchOptions,
) -> AuthoringTranslationPatch {
    let mut patch =
        authoring_translation_status_patch(&options.signals, options.failed_status_text.as_str());
    if !options.submit_error_open_signal.trim().is_empty() {
        patch.insert(
            options.submit_error_open_signal.clone(),
            TranslationSignalValue::Bool(false),
        );
    }
    if !options.submit_error_text_signal.trim().is_empty() {
        patch.insert(
            options.submit_error_text_signal.clone(),
            TranslationSignalValue::Text(String::new()),
        );
    }
    patch
}

/// The localized-to-authoring signal projection.
#[must_use]
pub fn authoring_translation_signals_from_localized(
    signals: &LocalizedAuthoringSignals,
) -> AuthoringTranslationSignals {
    AuthoringTranslationSignals {
        widget_key: signals.widget_key.clone(),
        translation_available: signals.translation_available.clone(),
        translating: signals.translating.clone(),
        status_text: signals.status_text.clone(),
    }
}

/// Compute the exact encoded byte length of one Datastar signal-patch event.
fn datastar_signal_patch_len(mut signals: &str) -> usize {
    const HEADER: &str = "event: datastar-patch-signals\n";
    const LINE_PREFIX: &str = "data: signals ";
    let mut len = HEADER.len() + 1;
    loop {
        let (line, separator) = signals
            .find(['\r', '\n'])
            .map_or((signals, ""), |end| signals.split_at(end));
        len = len
            .saturating_add(LINE_PREFIX.len())
            .saturating_add(line.len())
            .saturating_add(1);
        if separator.is_empty() {
            break;
        }
        let Some(rest) = separator
            .strip_prefix("\r\n")
            .or_else(|| separator.strip_prefix(['\r', '\n']))
        else {
            break;
        };
        signals = rest;
    }
    len
}

/// Encode one Datastar signal-patch event.
///
/// Line endings are normalized to LF and every payload line receives the
/// `data: signals ` prefix, matching the source event formatter.
fn datastar_signal_patch_event(mut signals: &str) -> String {
    let mut event = String::with_capacity(datastar_signal_patch_len(signals));
    event.push_str("event: datastar-patch-signals\n");
    loop {
        let (line, separator) = signals
            .find(['\r', '\n'])
            .map_or((signals, ""), |end| signals.split_at(end));
        event.push_str("data: signals ");
        event.push_str(line);
        event.push('\n');
        if separator.is_empty() {
            break;
        }
        let Some(rest) = separator
            .strip_prefix("\r\n")
            .or_else(|| separator.strip_prefix(['\r', '\n']))
        else {
            break;
        };
        signals = rest;
    }
    event.push('\n');
    event
}

/// Compute the exact UTF-8 byte length emitted by [`JsonWriter::string`] for one string.
fn json_quoted_bytes(value: &str) -> Option<usize> {
    let mut bytes = 2_usize;
    for character in value.chars() {
        let encoded = match character {
            '"' | '\\' | '\n' | '\r' | '\t' => 2,
            c if c <= '\u{001f}' => 6,
            c => c.len_utf8(),
        };
        bytes = bytes.checked_add(encoded)?;
    }
    Some(bytes)
}

/// Exact byte length of one JSON boolean token (`true` or `false`).
const fn json_bool_bytes(value: bool) -> usize {
    if value { 4 } else { 5 }
}

/// Encode a flat signal patch map using [`JsonWriter`] with exact byte and depth bounds.
fn encode_patch_json(payload: &AuthoringTranslationPatch) -> Result<String, SchemaIssue> {
    let overflow = || SchemaIssue::new(SchemaIssueKind::Memory(MemoryError::ArithmeticOverflow));
    let mut exact = 2_usize;
    for (index, (key, value)) in payload.iter().enumerate() {
        if index > 0 {
            exact = exact.checked_add(1).ok_or_else(overflow)?;
        }
        let key_bytes = json_quoted_bytes(key).ok_or_else(overflow)?;
        let value_bytes = match value {
            TranslationSignalValue::Bool(flag) => json_bool_bytes(*flag),
            TranslationSignalValue::Text(text) => json_quoted_bytes(text).ok_or_else(overflow)?,
        };
        exact = exact
            .checked_add(key_bytes)
            .and_then(|n| n.checked_add(1))
            .and_then(|n| n.checked_add(value_bytes))
            .ok_or_else(overflow)?;
    }
    let bytes = NonZeroUsize::new(exact).ok_or_else(overflow)?;
    let depth = NonZeroUsize::MIN.saturating_add(1);
    let mut writer = JsonWriter::new(JsonWriterPolicy { bytes, depth });
    writer.begin_object()?;
    for (key, value) in payload {
        writer.property(key)?;
        match value {
            TranslationSignalValue::Bool(flag) => writer.boolean(*flag)?,
            TranslationSignalValue::Text(text) => writer.string(text)?,
        }
    }
    writer.end_object()?;
    let encoded = writer.finish()?;
    String::from_utf8(encoded)
        .map_err(|_| SchemaIssue::new(SchemaIssueKind::Memory(MemoryError::UnsupportedRunContract)))
}

/// Encode a single- or two-entry status patch in sorted key order via [`JsonWriter`].
fn encode_status_patch_json(
    translating_key: &str,
    status_text_key: &str,
    status_text: &str,
) -> Result<String, SchemaIssue> {
    let overflow = || SchemaIssue::new(SchemaIssueKind::Memory(MemoryError::ArithmeticOverflow));
    let status_key_bytes = json_quoted_bytes(status_text_key).ok_or_else(overflow)?;
    let status_val_bytes = json_quoted_bytes(status_text).ok_or_else(overflow)?;
    let status_entry = status_key_bytes
        .checked_add(1)
        .and_then(|n| n.checked_add(status_val_bytes))
        .ok_or_else(overflow)?;
    let exact = if translating_key == status_text_key {
        2_usize.checked_add(status_entry).ok_or_else(overflow)?
    } else {
        let translating_key_bytes = json_quoted_bytes(translating_key).ok_or_else(overflow)?;
        let translating_entry = translating_key_bytes
            .checked_add(1)
            .and_then(|n| n.checked_add(json_bool_bytes(false)))
            .ok_or_else(overflow)?;
        2_usize
            .checked_add(status_entry)
            .and_then(|n| n.checked_add(1))
            .and_then(|n| n.checked_add(translating_entry))
            .ok_or_else(overflow)?
    };
    let bytes = NonZeroUsize::new(exact).ok_or_else(overflow)?;
    let depth = NonZeroUsize::MIN.saturating_add(1);
    let mut writer = JsonWriter::new(JsonWriterPolicy { bytes, depth });
    writer.begin_object()?;
    match translating_key.cmp(status_text_key) {
        std::cmp::Ordering::Equal => {
            writer.property(status_text_key)?;
            writer.string(status_text)?;
        }
        std::cmp::Ordering::Less => {
            writer.property(translating_key)?;
            writer.boolean(false)?;
            writer.property(status_text_key)?;
            writer.string(status_text)?;
        }
        std::cmp::Ordering::Greater => {
            writer.property(status_text_key)?;
            writer.string(status_text)?;
            writer.property(translating_key)?;
            writer.boolean(false)?;
        }
    }
    writer.end_object()?;
    let encoded = writer.finish()?;
    String::from_utf8(encoded)
        .map_err(|_| SchemaIssue::new(SchemaIssueKind::Memory(MemoryError::UnsupportedRunContract)))
}

/// Build an SSE reply from an already-encoded signal JSON payload.
fn signal_patch_reply<E, R>(signals_json: &str) -> Reply<E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let event = datastar_signal_patch_event(signals_json);
    reply! {
        header(
            header::CONTENT_TYPE,
            HeaderValue::from_static(SSE_CONTENT_TYPE)
        );
        header(
            header::CACHE_CONTROL,
            HeaderValue::from_static("no-cache")
        );
        header(header::CONNECTION, HeaderValue::from_static("keep-alive"));
        header(
            HeaderName::from_static("x-accel-buffering"),
            HeaderValue::from_static("no")
        );
        text(event);
    }
}

/// Write one signal patch as a completed SSE reply.
///
/// The source's marshal-failure fallback keeps the supplied signal JSON; its write
/// failure is retained by native reply delivery rather than reported from here.
#[must_use]
pub fn write_signal_patch<E, R>(
    payload: &AuthoringTranslationPatch,
    fallback_signals_json: &str,
) -> Reply<E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    encode_patch_json(payload).map_or_else(
        |_| signal_patch_reply(fallback_signals_json),
        |json| signal_patch_reply(&json),
    )
}

/// The fallback signals JSON for the status patch.
///
/// # Errors
///
/// Returns [`SchemaIssue`] if the serialized signal payload exceeds representable JSON writer bounds.
pub fn authoring_translation_fallback_signals_json(
    signals: &AuthoringTranslationSignals,
    status_text: &str,
) -> Result<String, SchemaIssue> {
    encode_status_patch_json(
        signals.translating.as_str(),
        signals.status_text.as_str(),
        status_text,
    )
}

/// Write one authoring translation signal patch as a completed SSE reply.
///
/// # Errors
///
/// Returns [`SchemaIssue`] if both the primary patch and fallback status patch fail JSON encoding.
pub fn write_authoring_translation_signal_patch<E, R>(
    payload: &AuthoringTranslationPatch,
    signals: &AuthoringTranslationSignals,
    fallback_status_text: &str,
) -> Result<Reply<E, R>, SchemaIssue>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let json = match encode_patch_json(payload) {
        Ok(json) => json,
        Err(_) => authoring_translation_fallback_signals_json(signals, fallback_status_text)?,
    };
    Ok(signal_patch_reply(&json))
}
