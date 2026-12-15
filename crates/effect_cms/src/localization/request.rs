//! Request-backed localized draft collection.

use crate::form_media::recognizes_urlencoded;
use std::collections::BTreeMap;
use std::num::NonZeroUsize;
use std::sync::Arc;

use super::LocalizationError;
use super::drafts::{
    LOCALIZED_CONTENT_FIELD_KEY, LOCALIZED_CONTENT_FORMAT_FIELD_KEY,
    LOCALIZED_DESCRIPTION_FIELD_KEY, LocalizedContentDraft, LocalizedTextDraft,
};
use super::normalizer::{
    FormatNormalizer, FormatNormalizerRef, Normalizer, NormalizerRef, localized_field_name,
};
use crate::commands::InputBytes;
use crate::validation::trim_unicode_whitespace;
use effect::{Effect, effect, effect_try_future, service};
use effect_server::{
    ByteFieldBounds, ByteFormPolicy, BytePairs, HasRequest, MultipartPolicy, Request, ServerError,
    decode_url_encoded_pairs_partial,
};

type FieldValues = BTreeMap<InputBytes, Vec<InputBytes>>;

/// An initialized merged form, preserving repeated values and exact bytes.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct LocalizedFieldValues {
    values: FieldValues,
}
impl LocalizedFieldValues {
    /// Use an already initialized form, including an empty form.
    #[must_use]
    pub const fn from_decoded(values: FieldValues) -> Self {
        Self { values }
    }
    /// Merge URL-encoded body values before query values under an explicit segment limit.
    ///
    /// # Errors
    /// Returns [`LocalizationError::SegmentLimitExceeded`] if the query exceeds `max_query_segments`.
    pub fn from_request_parts(
        body: Option<&BytePairs>,
        query: Option<&str>,
        max_query_segments: NonZeroUsize,
    ) -> Result<Self, LocalizationError> {
        let mut values = body.map_or_default(copy_pairs);
        append_values(&mut values, query_values(query, max_query_segments)?);
        Ok(Self { values })
    }
    /// Merge query values before multipart fields under an explicit segment limit.
    ///
    /// # Errors
    /// Returns [`LocalizationError::SegmentLimitExceeded`] if the query exceeds `max_query_segments`.
    pub fn from_multipart_parts(
        body: Option<&BytePairs>,
        query: Option<&str>,
        max_query_segments: NonZeroUsize,
    ) -> Result<Self, LocalizationError> {
        let mut values = query_values(query, max_query_segments)?;
        if let Some(body) = body {
            append_values(&mut values, copy_pairs(body));
        }
        Ok(Self { values })
    }
}
fn copy_pairs(pairs: &BytePairs) -> FieldValues {
    pairs
        .iter()
        .map(|(key, values)| {
            (
                InputBytes::from(key.as_slice()),
                values
                    .iter()
                    .map(|v| InputBytes::from(v.as_slice()))
                    .collect(),
            )
        })
        .collect()
}
fn append_values(target: &mut FieldValues, incoming: FieldValues) {
    for (key, values) in incoming {
        target.entry(key).or_default().extend(values);
    }
}
fn query_values(
    query: Option<&str>,
    max_query_segments: NonZeroUsize,
) -> Result<FieldValues, LocalizationError> {
    let Some(bytes) = query.map(str::as_bytes).filter(|bytes| !bytes.is_empty()) else {
        return Ok(FieldValues::new());
    };
    let observed = bytes.split(|byte| *byte == b'&').count();
    if observed > max_query_segments.get() {
        return Err(LocalizationError::SegmentLimitExceeded {
            observed,
            limit: max_query_segments,
        });
    }
    Ok(copy_pairs(&decode_url_encoded_pairs_partial(bytes).values))
}
fn first_value(values: &FieldValues, key: &str) -> InputBytes {
    values
        .get(key.as_bytes())
        .and_then(|items| items.first())
        .map_or_default(|value| InputBytes::from(trim_unicode_whitespace(value.as_bytes())))
}
fn reads_body_form(method: &str) -> bool {
    matches!(method, "POST" | "PUT" | "PATCH")
}

/// Collect content drafts from an absent or initialized form.
#[must_use]
pub fn collect_localized_content_drafts_from_values(
    values: Option<&LocalizedFieldValues>,
    langs: &[String],
    normalize_language: Option<NormalizerRef<'_>>,
    normalize_format: Option<FormatNormalizerRef<'_>>,
) -> Vec<LocalizedContentDraft> {
    langs
        .iter()
        .map(|lang| {
            let (description, content, mut content_format) = values.map_or_else(
                || {
                    (
                        InputBytes::default(),
                        InputBytes::default(),
                        InputBytes::default(),
                    )
                },
                |values| {
                    (
                        first_value(
                            &values.values,
                            &localized_field_name(
                                LOCALIZED_DESCRIPTION_FIELD_KEY,
                                lang,
                                normalize_language,
                            ),
                        ),
                        first_value(
                            &values.values,
                            &localized_field_name(
                                LOCALIZED_CONTENT_FIELD_KEY,
                                lang,
                                normalize_language,
                            ),
                        ),
                        first_value(
                            &values.values,
                            &localized_field_name(
                                LOCALIZED_CONTENT_FORMAT_FIELD_KEY,
                                lang,
                                normalize_language,
                            ),
                        ),
                    )
                },
            );
            if let Some(normalize) = normalize_format {
                content_format = normalize(content_format.as_bytes());
            }
            LocalizedContentDraft {
                lang: lang.clone(),
                description,
                content,
                content_format,
                required: true,
            }
        })
        .collect()
}
/// Collect text drafts from an absent or initialized form.
#[must_use]
pub fn collect_localized_text_drafts_from_values(
    values: Option<&LocalizedFieldValues>,
    langs: &[String],
    field_prefix: &str,
    normalize_language: Option<NormalizerRef<'_>>,
) -> Vec<LocalizedTextDraft> {
    langs
        .iter()
        .map(|lang| LocalizedTextDraft {
            lang: lang.clone(),
            description: values.map_or_default(|values| {
                first_value(
                    &values.values,
                    &localized_field_name(field_prefix, lang, normalize_language),
                )
            }),
            required: true,
        })
        .collect()
}

/// Explicit native limits for each form representation.
#[derive(Clone, Copy, Debug)]
pub struct LocalizedFormPolicy {
    /// URL-encoded limits.
    pub urlencoded: ByteFormPolicy,
    /// Maximum encoded URL-encoded body segments examined.
    pub body_segments: NonZeroUsize,
    /// Maximum encoded query segments examined.
    pub query_segments: NonZeroUsize,
    /// Multipart streaming limits.
    pub multipart: MultipartPolicy,
    /// Multipart field count.
    pub multipart_fields: NonZeroUsize,
    /// Multipart field value limits.
    pub multipart_values: ByteFieldBounds,
    /// File-memory allowance for accounted multipart parsing.
    pub multipart_file_memory: usize,
}

async fn read_localized_values(
    request: &Request,
    policy: LocalizedFormPolicy,
) -> Result<LocalizedFieldValues, ServerError> {
    let media_type = request
        .headers()
        .get("content-type")
        .and_then(|value| value.as_bytes().split(|byte| *byte == b';').next())
        .and_then(|base| std::str::from_utf8(base).ok())
        .map_or_else(String::new, |text| text.trim().to_ascii_lowercase());
    let query = request.uri().query().map(str::to_owned);
    if reads_body_form(request.method().as_str())
        && request
            .headers()
            .get("content-type")
            .is_some_and(|value| recognizes_urlencoded(value.as_bytes()))
    {
        let body = request
            .read_partial_byte_form_with_segment_limit(
                policy.urlencoded,
                Some(policy.body_segments),
            )
            .await?;
        LocalizedFieldValues::from_request_parts(
            Some(&body.values),
            query.as_deref(),
            policy.query_segments,
        )
        .map_err(|error| ServerError::Limit(error.to_string()))
    } else if media_type == "multipart/form-data" {
        let body = request
            .read_accounted_multipart_fields(
                policy.multipart,
                policy.multipart_fields,
                policy.multipart_values,
                policy.multipart_file_memory,
            )
            .await?;
        LocalizedFieldValues::from_multipart_parts(
            Some(&body.values),
            query.as_deref(),
            policy.query_segments,
        )
        .map_err(|error| ServerError::Limit(error.to_string()))
    } else {
        LocalizedFieldValues::from_request_parts(None, query.as_deref(), policy.query_segments)
            .map_err(|error| ServerError::Limit(error.to_string()))
    }
}

fn initialize_values<E, R>(
    request: &Request,
    policy: LocalizedFormPolicy,
    on_error: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
) -> Effect<LocalizedFieldValues, E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let request = request.try_clone();
    effect_try_future! {
        body: move |_| {
            let request = request
                .as_ref()
                .map_err(|error| *error)
                .and_then(Request::try_clone);
            async move {
                let request = request.map_err(ServerError::Memory)?;
                read_localized_values(&request, policy).await
            }
        },
        on_error: move |error| on_error(error),
    }
}

/// Collect content drafts lazily from the current request or an initialized form.
pub fn collect_localized_content_drafts_from_request<E, R>(
    langs: Vec<String>,
    normalize_language: Option<Normalizer>,
    normalize_format: Option<FormatNormalizer>,
    preinitialized: Option<LocalizedFieldValues>,
    policy: LocalizedFormPolicy,
    on_error: impl Fn(ServerError) -> E + Send + Sync + 'static,
) -> Effect<Vec<LocalizedContentDraft>, E, R>
where
    E: Send + 'static,
    R: HasRequest + Send + Sync + 'static,
{
    let langs = Arc::new(langs);
    let on_error: Arc<dyn Fn(ServerError) -> E + Send + Sync> = Arc::new(on_error);
    effect! {
        let langs = langs.clone();
        let normalize_language = normalize_language.clone();
        let normalize_format = normalize_format.clone();
        let on_error = on_error.clone();
        let first_key = langs.first().map(|lang| {
            localized_field_name(LOCALIZED_DESCRIPTION_FIELD_KEY, lang, normalize_language.as_deref())
        });
        if let Some(first_key) = first_key {
            let values = match preinitialized.clone() {
                Some(values) => values,
                None => {
                    let request = service! { env: |env: &R| env.request().try_clone(), }?;
                    let request = match request { Ok(request) => request, Err(error) => effect::effect_from_result! { once; result: Err(on_error(ServerError::Memory(error))), }? };
                    initialize_values::<E, R>(&request, policy, on_error)?
                }
            };
            content_drafts_from_initialized(&values, &langs, &first_key, normalize_language.as_ref(), normalize_format.as_ref())
        } else {
            Vec::new()
        }
    }
}
/// Collect text drafts lazily from the current request or an initialized form.
pub fn collect_localized_text_drafts_from_request<E, R>(
    langs: Vec<String>,
    field_prefix: &str,
    normalize_language: Option<Normalizer>,
    preinitialized: Option<LocalizedFieldValues>,
    policy: LocalizedFormPolicy,
    on_error: impl Fn(ServerError) -> E + Send + Sync + 'static,
) -> Effect<Vec<LocalizedTextDraft>, E, R>
where
    E: Send + 'static,
    R: HasRequest + Send + Sync + 'static,
{
    let langs = Arc::new(langs);
    let field_prefix = field_prefix.to_owned();
    let on_error: Arc<dyn Fn(ServerError) -> E + Send + Sync> = Arc::new(on_error);
    effect! {
        let langs = langs.clone();
        let field_prefix = field_prefix.clone();
        let normalize_language = normalize_language.clone();
        let on_error = on_error.clone();
        let first_key = langs.first().map(|lang| {
            localized_field_name(&field_prefix, lang, normalize_language.as_deref())
        });
        if let Some(first_key) = first_key {
            let values = match preinitialized.clone() {
                Some(values) => values,
                None => {
                    let request = service! { env: |env: &R| env.request().try_clone(), }?;
                    let request = match request { Ok(request) => request, Err(error) => effect::effect_from_result! { once; result: Err(on_error(ServerError::Memory(error))), }? };
                    initialize_values::<E, R>(&request, policy, on_error)?
                }
            };
            text_drafts_from_initialized(&values, &langs, &field_prefix, &first_key, normalize_language.as_ref())
        } else {
            Vec::new()
        }
    }
}

fn content_drafts_from_initialized(
    values: &LocalizedFieldValues,
    langs: &[String],
    first_key: &str,
    normalize_language: Option<&Normalizer>,
    normalize_format: Option<&FormatNormalizer>,
) -> Vec<LocalizedContentDraft> {
    let Some((first_lang, remaining_langs)) = langs.split_first() else {
        return Vec::new();
    };
    let mut drafts = Vec::with_capacity(langs.len());
    let key = |lang: &str| {
        localized_field_name(
            LOCALIZED_DESCRIPTION_FIELD_KEY,
            lang,
            normalize_language.map(AsRef::as_ref),
        )
    };
    let fields = &values.values;
    let mut push_draft = |lang: &String, description_key: &str| {
        let description = first_value(fields, description_key);
        let content_key = localized_field_name(
            LOCALIZED_CONTENT_FIELD_KEY,
            lang,
            normalize_language.map(AsRef::as_ref),
        );
        let content = first_value(fields, &content_key);
        let format_key = localized_field_name(
            LOCALIZED_CONTENT_FORMAT_FIELD_KEY,
            lang,
            normalize_language.map(AsRef::as_ref),
        );
        let content_format = first_value(fields, &format_key);
        let content_format = match normalize_format.map(AsRef::as_ref) {
            Some(normalize) => normalize(content_format.as_bytes()),
            None => content_format,
        };
        drafts.push(LocalizedContentDraft {
            lang: lang.clone(),
            description,
            content,
            content_format,
            required: true,
        });
    };
    push_draft(first_lang, first_key);
    for lang in remaining_langs {
        let description_key = key(lang);
        push_draft(lang, &description_key);
    }
    drafts
}

fn text_drafts_from_initialized(
    values: &LocalizedFieldValues,
    langs: &[String],
    field_prefix: &str,
    first_key: &str,
    normalize_language: Option<&Normalizer>,
) -> Vec<LocalizedTextDraft> {
    let Some((first_lang, remaining_langs)) = langs.split_first() else {
        return Vec::new();
    };
    let mut drafts = Vec::with_capacity(langs.len());
    let key = |lang: &str| {
        localized_field_name(field_prefix, lang, normalize_language.map(AsRef::as_ref))
    };
    drafts.push(LocalizedTextDraft {
        lang: first_lang.clone(),
        description: first_value(&values.values, first_key),
        required: true,
    });
    for lang in remaining_langs {
        let field = key(lang);
        let description = first_value(&values.values, &field);
        drafts.push(LocalizedTextDraft {
            lang: lang.clone(),
            description,
            required: true,
        });
    }
    drafts
}
