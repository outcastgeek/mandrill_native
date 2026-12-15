//! The authoring translation workflow.
//!
//! This module owns field/target normalization, the request/provider JSON field
//! parser with its fence trimming and invalid-escape repair, the per-target
//! concurrency with per-target deadlines, and the ready/no-op/failure signal-patch
//! projection.
//!
//! The translator callback is supplied by the consumer. Every target starts its own
//! child effect; the first expected failure cancels the remaining children and is
//! returned unchanged in [`AuthoringTranslationError::Translator`]. A target's
//! deadline cancels and joins that child and reports
//! [`AuthoringTranslationError::Timeout`]. Request cancellation interrupts the
//! whole program through the effect's own channel; defects and finalization
//! failures keep their own channels.
//!
//! The source's runtime identity checks are replaced by ownership: the normalized
//! input and its execution owner are private values consumed by one execution, so a
//! forged or replayed stage cannot be constructed through the public contract.

use std::collections::BTreeMap;
/// Exercise the JSON escape repair and fence trimming helpers.
#[cfg(test)]
mod parser_tests;
use std::num::NonZeroUsize;
use std::time::Duration;

use effect::{
    Effect, HasClock, HasTaskSpawner, effect_for_each_concurrent, effect_map, effect_map_error,
    effect_sync, effect_timeout,
};
use effect_server::Request;
use serde::Deserialize;

use super::contracts::AuthoringLanguageNormalizerRef;
use super::contracts::{
    AuthoringTranslationError, AuthoringTranslationField, AuthoringTranslationInput,
    AuthoringTranslationPatchOptions, AuthoringTranslationRequest, AuthoringTranslationResult,
    AuthoringTranslator,
};
use super::patch::{
    AuthoringTranslationPatch, TranslationSignalValue, authoring_translation_status_patch,
};
use crate::commands::InputBytes;
use crate::definitions::SharedList;

/// The one normalized translation input.
struct NormalizedTranslation<T, R>
where
    T: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Trimmed authoring scope.
    scope: InputBytes,
    /// Normalized source language.
    source: InputBytes,
    /// Normalized deduplicated target languages excluding the source language.
    targets: Vec<InputBytes>,
    /// Shared normalized non-blank fields.
    fields: SharedList<AuthoringTranslationField>,
    /// Optional consumer translator callback.
    translator: Option<AuthoringTranslator<T, R>>,
}

/// Normalize one authoring language through the caller's normalizer.
#[must_use]
pub fn normalize_authoring_language(
    lang: &InputBytes,
    normalize: Option<AuthoringLanguageNormalizerRef<'_>>,
) -> InputBytes {
    normalize.map_or_else(|| lang.clone(), |f| f(lang)).trim()
}

/// Normalize the target languages.
///
/// The source language and each candidate are normalized; empty candidates and
/// candidates equal to the source language are skipped, and the first occurrence of
/// a normalized target is kept.
#[must_use]
pub fn normalize_target_languages(
    source_language: &InputBytes,
    candidates: &[InputBytes],
    normalize: Option<AuthoringLanguageNormalizerRef<'_>>,
) -> Vec<InputBytes> {
    let source = normalize_authoring_language(source_language, normalize);
    let mut targets = Vec::with_capacity(candidates.len());
    for candidate in candidates {
        let normalized = normalize_authoring_language(candidate, normalize);
        if normalized.is_empty() || normalized == source || targets.contains(&normalized) {
            continue;
        }
        targets.push(normalized);
    }
    targets
}

/// Normalize the requested fields.
///
/// A blank name or a blank (after trimming) value removes the field; otherwise the
/// name and format are trimmed and the value is retained exactly as supplied.
#[must_use]
pub fn normalize_authoring_fields(
    fields: &[AuthoringTranslationField],
) -> Vec<AuthoringTranslationField> {
    let mut normalized = Vec::with_capacity(fields.len());
    let Ok(()) = write_normalized_fields(fields, |field| {
        normalized.push(field);
        Ok::<_, std::convert::Infallible>(())
    });
    normalized
}

/// Stream normalized non-blank fields to the caller-supplied sink.
pub(super) fn write_normalized_fields<E>(
    fields: &[AuthoringTranslationField],
    mut write: impl FnMut(AuthoringTranslationField) -> Result<(), E>,
) -> Result<(), E> {
    for field in fields {
        let name = field.name.trim();
        if name.is_empty()
            || crate::validation::trim_unicode_whitespace(field.value.as_bytes()).is_empty()
        {
            continue;
        }
        write(AuthoringTranslationField {
            name,
            value: field.value.clone(),
            format: field.format.trim(),
        })?;
    }
    Ok(())
}

/// The normalized field-format lookup.
#[must_use]
pub fn authoring_field_format_map(
    fields: &[AuthoringTranslationField],
) -> BTreeMap<InputBytes, InputBytes> {
    let mut formats = BTreeMap::new();
    for field in fields {
        let name = field.name.trim();
        if name.is_empty() {
            continue;
        }
        formats.insert(name, field.format.trim());
    }
    formats
}

/// The provider fields response.
#[derive(Default, Deserialize)]
struct AuthoringTranslationFieldsResponse {
    /// Optional translated field values keyed by field name.
    #[serde(default)]
    fields: Option<BTreeMap<InputBytes, InputBytes>>,
}

/// Parse the provider's field JSON after fence trimming and escape repair.
///
/// # Errors
///
/// Returns the JSON reader's syntax/type error unchanged.
pub fn parse_authoring_translation_fields_json(
    raw: &str,
) -> Result<BTreeMap<InputBytes, InputBytes>, serde_json::Error> {
    let trimmed = trim_authoring_json_fence(raw);
    let repaired = fix_invalid_json_escapes(trimmed.as_bytes());
    let response: AuthoringTranslationFieldsResponse = serde_json::from_slice(&repaired)?;
    Ok(response.fields.unwrap_or_default())
}

/// Trim one Markdown JSON fence, matching the source's prefix/suffix order.
fn trim_authoring_json_fence(raw: &str) -> &str {
    raw.trim()
        .trim_prefix("```json")
        .trim_prefix("```")
        .trim_suffix("```")
        .trim()
}

/// Repair backslash escapes that JSON does not recognize inside strings.
///
/// Recognized escapes are retained; a backslash followed by any other byte is
/// doubled so the JSON reader sees a literal backslash followed by that byte. A
/// trailing backslash is left for the JSON reader to reject.
fn invalid_json_escape_positions(data: &[u8]) -> impl Iterator<Item = usize> + '_ {
    let mut in_string = false;
    let mut index = 0_usize;
    std::iter::from_fn(move || {
        while let Some(byte) = data.get(index) {
            if !in_string {
                if *byte == b'"' {
                    in_string = true;
                }
                index += 1;
                continue;
            }
            if *byte == b'\\' {
                let Some(next) = data.get(index + 1) else {
                    index += 1;
                    continue;
                };
                match *next {
                    b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't' => {
                        index += 2;
                    }
                    b'u' => {
                        index += 2;
                        for _ in 0..4 {
                            if data.get(index).is_none() {
                                break;
                            }
                            index += 1;
                        }
                    }
                    _ => {
                        let invalid = index;
                        index += 2;
                        return Some(invalid);
                    }
                }
                continue;
            }
            if *byte == b'"' {
                in_string = false;
            }
            index += 1;
        }
        None
    })
}

/// Duplicate unrecognized backslash escapes in JSON string tokens with exact output capacity.
fn fix_invalid_json_escapes(data: &[u8]) -> std::borrow::Cow<'_, [u8]> {
    let extra = invalid_json_escape_positions(data).count();
    if extra == 0 {
        return std::borrow::Cow::Borrowed(data);
    }
    let mut result = Vec::with_capacity(data.len().saturating_add(extra));
    let mut positions = invalid_json_escape_positions(data).peekable();
    for (index, byte) in data.iter().enumerate() {
        if positions.peek().is_some_and(|invalid| *invalid == index) {
            result.push(b'\\');
            let _ = positions.next();
        }
        result.push(*byte);
    }
    std::borrow::Cow::Owned(result)
}

/// Error raised while repairing or decoding translated fields in a prepared buffer.
pub(super) enum PreparedFieldParseError {
    /// Prepared repair buffer refused capacity or range access.
    Memory(
        /// Memory error from the prepared repair buffer.
        effect::memory::MemoryError,
    ),
    /// Repaired provider output was not valid JSON.
    Json(
        /// Original JSON decoding error.
        serde_json::Error,
    ),
}

/// The provider path reserves this repair buffer before its HTTP acquisition.
/// Each invalid escape adds one byte, so twice the response bound suffices.
pub(super) fn parse_authoring_translation_fields_prepared(
    raw: &str,
    repair: &mut effect::memory::Buffer<'static>,
) -> Result<BTreeMap<InputBytes, InputBytes>, PreparedFieldParseError> {
    let data = trim_authoring_json_fence(raw).as_bytes();
    let mut positions = invalid_json_escape_positions(data);
    let Some(first) = positions.next() else {
        let response: AuthoringTranslationFieldsResponse =
            serde_json::from_slice(data).map_err(PreparedFieldParseError::Json)?;
        return Ok(response.fields.unwrap_or_default());
    };
    repair.clear();
    let mut copied = 0;
    for index in std::iter::once(first).chain(positions) {
        repair
            .extend_from_slice(
                data.get(copied..index)
                    .ok_or(PreparedFieldParseError::Memory(
                        effect::memory::MemoryError::InvalidRange,
                    ))?,
            )
            .map_err(PreparedFieldParseError::Memory)?;
        repair
            .extend_from_slice(b"\\")
            .map_err(PreparedFieldParseError::Memory)?;
        copied = index;
    }
    repair
        .extend_from_slice(data.get(copied..).ok_or(PreparedFieldParseError::Memory(
            effect::memory::MemoryError::InvalidRange,
        ))?)
        .map_err(PreparedFieldParseError::Memory)?;
    let response: AuthoringTranslationFieldsResponse =
        serde_json::from_slice(repair.as_slice()).map_err(PreparedFieldParseError::Json)?;
    Ok(response.fields.unwrap_or_default())
}

/// Retained construction storage and scoped execution for concurrent translation targets.
struct TranslationScopeAuthority<T: Send + 'static, R: Send + Sync + 'static> {
    /// Effect construction storage funded by the caller.
    storage: effect::EffectConstruction<R, AuthoringTranslationError<T>>,
    /// Prepared scoped execution for target concurrency and deadlines.
    execution: effect::PreparedScopedExecution<AuthoringTranslationError<T>>,
}

/// Caller-selected scope rows and construction storage for the collection and target deadlines.
pub struct AuthoringTranslationScopes<T: Send + 'static, R: Send + Sync + 'static> {
    /// Captured scope authority or deferred clone admission failure.
    authority: Result<
        effect::memory::SharedFrameValue<TranslationScopeAuthority<T, R>>,
        effect::memory::MemoryError,
    >,
}

impl<T: Send + 'static, R: Send + Sync + 'static> AuthoringTranslationScopes<T, R> {
    /// Retain existing startup owners in the selected recipe storage.
    ///
    /// # Errors
    /// Returns a memory error if the execution/storage owners cannot be retained or their authority cannot be captured in caller-selected storage.
    pub fn new(
        storage: &effect::EffectConstruction<R, AuthoringTranslationError<T>>,
        execution: &effect::PreparedScopedExecution<AuthoringTranslationError<T>>,
    ) -> Result<Self, effect::memory::MemoryError> {
        let authority = storage.capture(TranslationScopeAuthority {
            storage: storage.try_clone()?,
            execution: execution.try_clone()?,
        })?;
        Ok(Self {
            authority: Ok(authority),
        })
    }
}

impl<T: Send + 'static, R: Send + Sync + 'static> Clone for AuthoringTranslationScopes<T, R> {
    fn clone(&self) -> Self {
        let authority = self
            .authority
            .as_ref()
            .map_err(|error| *error)
            .and_then(effect::memory::SharedFrameValue::try_clone);
        Self { authority }
    }
}

/// Translate one field set for one target under the required positive deadline.
fn translate_one<T, R>(
    scopes: &TranslationScopeAuthority<T, R>,
    translator: Option<AuthoringTranslator<T, R>>,
    request: Request,
    input: AuthoringTranslationInput,
    timeout: Duration,
) -> Effect<Option<AuthoringTranslationResult>, AuthoringTranslationError<T>, R>
where
    T: Send + 'static,
    R: HasClock + HasTaskSpawner + Send + Sync + 'static,
{
    if timeout.is_zero() {
        return effect::effect_fail! {
            storage: &scopes.storage,
            error: AuthoringTranslationError::InvalidTimeout,
        };
    }
    let Some(translator) = translator else {
        return effect_sync! { once; storage: &scopes.storage, body: move || None, };
    };
    let program = effect::effect! {
        storage: &scopes.storage;
        effect_map_error! {
            program: effect_map! {
                program: translator(&request, timeout, input.clone()),
                map: Some,
            },
            map: AuthoringTranslationError::<T>::Translator,
        }?
    };
    effect_timeout! {
        storage: &scopes.storage,
        execution: &scopes.execution,
        program: program,
        duration: timeout,
        on_timeout: || AuthoringTranslationError::<T>::Timeout,
    }
}

/// Translate one field set with the required positive per-call deadline.
///
/// An absent translator keeps the source's `(nil, nil)` result: the effect succeeds
/// with no result. A zero duration fails with [`AuthoringTranslationError::InvalidTimeout`].
pub fn translate_authoring_fields_with_timeout<T, R>(
    scopes: &AuthoringTranslationScopes<T, R>,
    request: &Request,
    translator: Option<AuthoringTranslator<T, R>>,
    timeout: Duration,
    input: AuthoringTranslationInput,
) -> Effect<Option<AuthoringTranslationResult>, AuthoringTranslationError<T>, R>
where
    T: Send + 'static,
    R: HasClock + HasTaskSpawner + Send + Sync + 'static,
{
    match &scopes.authority {
        Ok(authority) => {
            let scope_ref = authority.value();
            match request.try_clone() {
                Ok(request) => translate_one(scope_ref, translator, request, input, timeout),
                Err(error) => effect::effect_from_result! {
                    once;
                    storage: &scope_ref.storage,
                    result: Err(AuthoringTranslationError::Memory(error)),
                },
            }
        }
        Err(error) => {
            effect::effect_from_result! { once; result: Err(AuthoringTranslationError::Memory(*error)), }
        }
    }
}

/// Build one translation signal patch.
///
/// A zero timeout fails with [`AuthoringTranslationError::InvalidTimeout`]. A request
/// with no source language, no target languages or no fields produces the no-op status
/// patch. Otherwise each target is translated concurrently; the ready patch carries the
/// done status, the cleared submit-error signals and every returned field's
/// value/format/has-content signals.
pub fn build_authoring_translation_patch<T, R>(
    scopes: &AuthoringTranslationScopes<T, R>,
    request: &Request,
    translator: Option<AuthoringTranslator<T, R>>,
    timeout: Duration,
    translation_request: impl std::borrow::Borrow<AuthoringTranslationRequest>,
    options: AuthoringTranslationPatchOptions,
) -> Effect<AuthoringTranslationPatch, AuthoringTranslationError<T>, R>
where
    T: Send + 'static,
    R: HasClock + HasTaskSpawner + Send + Sync + 'static,
{
    let scopes_handle = match &scopes.authority {
        Ok(scopes) => scopes,
        Err(error) => {
            return effect::effect_from_result! { once; result: Err(AuthoringTranslationError::Memory(*error)), };
        }
    };
    let scope_ref = scopes_handle.value();
    if timeout.is_zero() {
        return effect::effect_fail! {
            storage: &scope_ref.storage,
            error: AuthoringTranslationError::InvalidTimeout,
        };
    }
    let translation_request: &AuthoringTranslationRequest =
        std::borrow::Borrow::borrow(&translation_request);
    let input = normalize_translation(
        translation_request,
        options.normalize_language.as_deref(),
        translator,
    );
    let Some(concurrency) = NonZeroUsize::new(input.targets.len()) else {
        let patch =
            authoring_translation_status_patch(&options.signals, &options.ready_status_text);
        return effect_sync! { once; storage: &scope_ref.storage, body: move || patch, };
    };
    if input.source.is_empty() || input.fields.is_empty() {
        let patch =
            authoring_translation_status_patch(&options.signals, &options.ready_status_text);
        return effect_sync! { once; storage: &scope_ref.storage, body: move || patch, };
    }

    let request = match request.try_clone() {
        Ok(request) => request,
        Err(error) => {
            return effect::effect_from_result! {
                once;
                storage: &scope_ref.storage,
                result: Err(AuthoringTranslationError::Memory(error)),
            };
        }
    };
    let NormalizedTranslation {
        scope,
        source,
        targets,
        fields,
        translator,
    } = input;
    let field_formats = fields.with(authoring_field_format_map);
    let targets_scopes = match scopes_handle.try_clone() {
        Ok(retained) => retained,
        Err(error) => {
            return effect::effect_from_result! {
                once;
                storage: &scope_ref.storage,
                result: Err(AuthoringTranslationError::Memory(error)),
            };
        }
    };
    let program = effect_for_each_concurrent! {
        storage: &scope_ref.storage,
        execution: &scope_ref.execution,
        concurrency: concurrency,
        values: targets,
        body: move |target: &InputBytes| {
            let input = AuthoringTranslationInput {
                scope: scope.clone(),
                source_language: source.clone(),
                target_language: target.clone(),
                fields: fields.clone(),
            };
            let target_scope = targets_scopes.value();
            match request.try_clone() {
                Ok(request) => translate_one(target_scope, translator.clone(), request, input, timeout),
                Err(error) => effect::effect_from_result! {
                    once;
                    storage: &target_scope.storage,
                    result: Err(AuthoringTranslationError::Memory(error)),
                },
            }
        },
    };
    effect_map! {
        storage: &scope_ref.storage,
        program: program,
        map: move |results| ready_patch(&options, &field_formats, &results),
    }
}

/// Normalize one translation request.
fn normalize_translation<T, R>(
    request: &AuthoringTranslationRequest,
    normalize: Option<AuthoringLanguageNormalizerRef<'_>>,
    translator: Option<AuthoringTranslator<T, R>>,
) -> NormalizedTranslation<T, R>
where
    T: Send + 'static,
    R: Send + Sync + 'static,
{
    let source = normalize_authoring_language(&request.source_language, normalize);
    NormalizedTranslation {
        scope: request.scope.trim(),
        targets: normalize_target_languages(&source, &request.target_languages, normalize),
        source,
        fields: SharedList::new(normalize_authoring_fields(&request.fields)),
        translator,
    }
}

/// Project the ready patch from the per-target results.
fn ready_patch(
    options: &AuthoringTranslationPatchOptions,
    field_formats: &BTreeMap<InputBytes, InputBytes>,
    results: &[Option<AuthoringTranslationResult>],
) -> AuthoringTranslationPatch {
    let signals = &options.signals;
    let mut patch = AuthoringTranslationPatch::new();
    patch.insert(
        signals.translation_available.clone(),
        TranslationSignalValue::Bool(true),
    );
    patch.insert(
        signals.translating.clone(),
        TranslationSignalValue::Bool(false),
    );
    patch.insert(
        signals.status_text.clone(),
        TranslationSignalValue::Text(options.done_status_text.clone()),
    );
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

    for result in results.iter().flatten() {
        let target = normalize_authoring_language(
            &result.target_language,
            options.normalize_language.as_deref(),
        );
        for (field_name, value) in result.fields.with(Clone::clone) {
            let normalized_field_name = field_name.trim();
            if normalized_field_name.is_empty() {
                continue;
            }
            if let Some(field_signal_name) = options.field_signal_name.as_ref() {
                patch.insert(
                    field_signal_name(&target, &normalized_field_name),
                    TranslationSignalValue::Text(crate::byte_text::encoding_text(value.as_bytes())),
                );
            }
            if let Some(field_format_signal_name) = options.field_format_signal_name.as_ref() {
                patch.insert(
                    field_format_signal_name(&target, &normalized_field_name),
                    TranslationSignalValue::Text(crate::byte_text::encoding_text(
                        field_formats
                            .get(&normalized_field_name)
                            .map_or(&[][..], InputBytes::as_bytes),
                    )),
                );
            }
            if let Some(has_content_signal_name) = options.has_content_signal_name.as_ref() {
                patch.insert(
                    has_content_signal_name(
                        &InputBytes::from(signals.widget_key.as_str()),
                        &target,
                    ),
                    TranslationSignalValue::Bool(!value.trim().is_empty()),
                );
            }
        }
    }
    patch
}
