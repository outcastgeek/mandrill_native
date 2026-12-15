//! Shared media-type recognition and native merged-form initialization.

use crate::validation::trim_unicode_whitespace;
use std::collections::BTreeMap;

/// Check whether a byte is an RFC 2045 MIME token delimiter (`tspecial`).
fn media_special(byte: u8) -> bool {
    b"()<>@,;:\\\"/[]?=".contains(&byte)
}

/// Check whether a byte is a valid RFC 2045 MIME token character.
fn media_token(byte: u8) -> bool {
    (b'!'..=b'~').contains(&byte) && !media_special(byte)
}

/// Split a leading MIME token prefix from the remaining raw bytes.
fn take_media_token(raw: &[u8]) -> (&[u8], &[u8]) {
    raw.iter()
        .position(|byte| !media_token(*byte))
        .map_or((raw, &[]), |end| raw.split_at(end))
}

/// Split raw header bytes at the first `;` delimiter, if present.
fn split_semicolon(raw: &[u8]) -> (&[u8], &[u8]) {
    raw.iter()
        .position(|byte| *byte == b';')
        .map_or((raw, &[]), |end| raw.split_at(end))
}

/// Borrowed MIME parameter parsed from a `Content-Type` header.
struct MediaParameter<'a> {
    /// Raw parameter name token before case folding.
    name: &'a [u8],
    /// Raw parameter value bytes (unquoted inner bytes when `quoted` is true).
    value: &'a [u8],
    /// Whether the parameter value was wrapped in double quotes.
    quoted: bool,
    /// Remaining header bytes after this parameter.
    tail: &'a [u8],
}

impl MediaParameter<'_> {
    /// Iterate decoded parameter value bytes, unescaping quoted MIME specials.
    fn value_bytes(&self) -> impl Iterator<Item = u8> + '_ {
        let mut raw = self.value.iter().copied().peekable();
        std::iter::from_fn(move || {
            let byte = raw.next()?;
            if self.quoted && byte == b'\\' && raw.peek().is_some_and(|next| media_special(*next)) {
                raw.next()
            } else {
                Some(byte)
            }
        })
    }
}

/// Parse one `; name=value` MIME parameter from the leading slice.
fn borrow_media_parameter(raw: &[u8]) -> Option<MediaParameter<'_>> {
    let rest = trim_unicode_whitespace(raw).strip_prefix(b";")?;
    let rest = trim_unicode_whitespace(rest);
    let (name, rest) = take_media_token(rest);
    if name.is_empty() {
        return None;
    }
    let rest = trim_unicode_whitespace(rest).strip_prefix(b"=")?;
    let rest = trim_unicode_whitespace(rest);
    if rest.first() != Some(&b'"') {
        let (value, tail) = take_media_token(rest);
        if value.is_empty() {
            return None;
        }
        return Some(MediaParameter {
            name,
            value,
            quoted: false,
            tail,
        });
    }
    let mut index = 1;
    while let Some(&byte) = rest.get(index) {
        match byte {
            b'"' => {
                return Some(MediaParameter {
                    name,
                    value: rest.get(1..index)?,
                    quoted: true,
                    tail: rest.get(index + 1..)?,
                });
            }
            b'\r' | b'\n' => return None,
            b'\\' => {
                if let Some(&next) = rest.get(index + 1)
                    && media_special(next)
                {
                    index += 2;
                    continue;
                }
            }
            _ => {}
        }
        index += 1;
    }
    None
}

/// Parse one MIME parameter into owned lowercase name and decoded value bytes.
fn take_media_parameter(raw: &[u8]) -> Option<(Vec<u8>, Vec<u8>, &[u8])> {
    let parameter = borrow_media_parameter(raw)?;
    Some((
        parameter.name.to_ascii_lowercase(),
        parameter.value_bytes().collect(),
        parameter.tail,
    ))
}

/// Parse the media type needed by `ParseForm`, retaining ordinary parameter errors.
pub fn form_media_type(raw: &[u8]) -> (bool, Option<&'static str>) {
    if raw.is_empty() {
        return (false, None);
    }
    let (head, tail) = split_semicolon(raw);
    let base = trim_unicode_whitespace(head);
    let mut parts = base.split(|b| *b == b'/');
    let Some(first) = parts.next() else {
        return (false, Some("mime: invalid media type"));
    };
    let second = parts.next();
    if first.is_empty()
        || !first.iter().all(|b| media_token(*b))
        || second.is_some_and(|v| v.is_empty() || !v.iter().all(|b| media_token(*b)))
        || parts.next().is_some()
    {
        return (false, Some("mime: invalid media type"));
    }
    let urlencoded = base.eq_ignore_ascii_case(b"application/x-www-form-urlencoded");
    let mut parameters = BTreeMap::new();
    let mut rest = tail;
    loop {
        rest = trim_unicode_whitespace(rest);
        if rest.is_empty() || rest == b";" {
            return (urlencoded, None);
        }
        let Some((name, value, tail)) = take_media_parameter(rest) else {
            return (urlencoded, Some("mime: invalid media parameter"));
        };
        if parameters
            .get(&name)
            .is_some_and(|previous| previous != &value)
        {
            return (false, Some("mime: duplicate parameter name"));
        }
        parameters.insert(name, value);
        rest = tail;
    }
}

/// Checks whether a content type uses URL-encoded form data.
pub fn recognizes_urlencoded(raw: &[u8]) -> bool {
    let (head, tail) = split_semicolon(raw);
    let base = trim_unicode_whitespace(head);
    if !base.eq_ignore_ascii_case(b"application/x-www-form-urlencoded") {
        return false;
    }
    let mut parameters: BTreeMap<Vec<u8>, Vec<u8>> = BTreeMap::new();
    let mut rest = tail;
    loop {
        rest = trim_unicode_whitespace(rest);
        if rest.is_empty() {
            return true;
        }
        let Some((name, value, tail)) = take_media_parameter(rest) else {
            return true;
        };
        if let Some(previous) = parameters.get(&name)
            && previous != &value
        {
            return false;
        }
        parameters.insert(name, value);
        rest = tail;
    }
}

/// Check the meaning of URL-encoded Content-Type on the prepared path using the
/// admitted header bytes. Compare previous parameters in place to preserve
/// duplicate-name behavior without a detached parameter map.
pub fn recognizes_prepared_urlencoded(raw: &[u8]) -> bool {
    let (base, parameters) = split_semicolon(raw);
    if !trim_unicode_whitespace(base).eq_ignore_ascii_case(b"application/x-www-form-urlencoded") {
        return false;
    }
    !matches!(
        prepared_media_parameters(parameters),
        Err(MediaParameterIssue::Duplicate)
    )
}

/// Inspect prepared header bytes with the same syntax and duplicate rules as
/// `form_media_type`, using borrowed parameter names and decoded value iterators.
pub fn prepared_form_media_type(raw: &[u8]) -> (bool, Option<&'static str>) {
    if raw.is_empty() {
        return (false, None);
    }
    let (base, parameters) = split_semicolon(raw);
    let base = trim_unicode_whitespace(base);
    let mut parts = base.split(|byte| *byte == b'/');
    let Some(first) = parts.next() else {
        return (false, Some("mime: invalid media type"));
    };
    let second = parts.next();
    if first.is_empty()
        || !first.iter().all(|byte| media_token(*byte))
        || second.is_some_and(|part| part.is_empty() || !part.iter().all(|byte| media_token(*byte)))
        || parts.next().is_some()
    {
        return (false, Some("mime: invalid media type"));
    }
    let urlencoded = base.eq_ignore_ascii_case(b"application/x-www-form-urlencoded");
    match prepared_media_parameters(parameters) {
        Ok(()) => (urlencoded, None),
        Err(MediaParameterIssue::Malformed) => (urlencoded, Some("mime: invalid media parameter")),
        Err(MediaParameterIssue::Duplicate) => (false, Some("mime: duplicate parameter name")),
    }
}

/// Parameter validation failure encountered while scanning a `Content-Type` header.
enum MediaParameterIssue {
    /// Parameter syntax did not conform to MIME `name=value` rules.
    Malformed,
    /// Two parameters shared a case-insensitive name with differing values.
    Duplicate,
}

/// Validate all MIME parameters in place without allocating an auxiliary map.
fn prepared_media_parameters(parameters: &[u8]) -> Result<(), MediaParameterIssue> {
    let mut rest = parameters;
    loop {
        let trimmed = trim_unicode_whitespace(rest);
        if trimmed.is_empty() || trimmed == b";" {
            return Ok(());
        }
        let current = borrow_media_parameter(rest).ok_or(MediaParameterIssue::Malformed)?;
        let mut previous = parameters;
        while previous.len() > rest.len() {
            let Some(parameter) = borrow_media_parameter(previous) else {
                break;
            };
            if current.name.eq_ignore_ascii_case(parameter.name)
                && !current.value_bytes().eq(parameter.value_bytes())
            {
                return Err(MediaParameterIssue::Duplicate);
            }
            previous = parameter.tail;
        }
        rest = current.tail;
    }
}

use effect::{Effect, effect_try_future};
use effect_server::{
    ByteFieldBounds, ByteFormData, ByteFormPolicy, BytePairs, MultipartPolicy, Request,
    ServerError, decode_url_encoded_pairs_partial,
};
use std::num::NonZeroUsize;

/// Native form limits shared by parsing consumers.
#[derive(Clone, Copy, Debug)]
pub struct MergedFormPolicy {
    /// URL-encoded body limits.
    pub urlencoded: ByteFormPolicy,
    /// Multipart stream limits.
    pub multipart: MultipartPolicy,
    /// Multipart field count bound.
    pub multipart_fields: NonZeroUsize,
    /// Multipart values' byte bounds.
    pub multipart_values: ByteFieldBounds,
    /// File-memory allowance, distinct from total body limits.
    pub file_memory: usize,
    /// Maximum encoded query segments examined.
    pub query_segments: NonZeroUsize,
    /// Maximum encoded URL-encoded body segments examined.
    pub body_segments: NonZeroUsize,
}

/// Select whether multipart form values are initialized.
#[derive(Clone, Copy, Debug)]
pub enum InitializeForm {
    /// Initialize query and eligible URL-encoded body values.
    ParseForm,
    /// Also initialize multipart fields.
    FormValue,
}

/// Append incoming byte-valued form pairs onto an existing pair map in arrival order.
fn append_pairs(target: &mut BytePairs, incoming: BytePairs) {
    for (key, values) in incoming {
        target.entry(key).or_default().extend(values);
    }
}
/// Initialize a merged form lazily and return any parse diagnostic separately.
pub fn initialize_merged_form<E, R>(
    request: &Request,
    policy: MergedFormPolicy,
    mode: InitializeForm,
    on_error: impl Fn(ServerError) -> E + Send + Sync + 'static,
) -> Effect<(ByteFormData, Option<ServerError>), E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let request = request.try_clone();
    effect_try_future! {
        body: move |_| {
            let request = request.as_ref().map_err(|error| *error).and_then(Request::try_clone);
            async move { let request = request.map_err(ServerError::Memory)?; initialize_merged_form_inner(&request, policy, mode).await }
        },
        on_error: on_error,
    }
}

/// Parses query values and merges selected form body values under the supplied policy.
///
/// # Errors
/// Returns body acquisition or form-policy errors that prevent initialization. Recoverable parse diagnostics accompany the values already decoded.
pub async fn initialize_merged_form_inner(
    request: &Request,
    policy: MergedFormPolicy,
    mode: InitializeForm,
) -> Result<(ByteFormData, Option<ServerError>), ServerError> {
    let encoded_query = request.uri().query().map_or(&[][..], str::as_bytes);
    if encoded_query.split(|byte| *byte == b'&').count() > policy.query_segments.get() {
        return Err(ServerError::Limit("form segments".into()));
    }
    let query = decode_url_encoded_pairs_partial(encoded_query);
    let (mut merged, mut diagnostic) = (query.values, query.diagnostic);
    let content_type = request
        .headers()
        .get(http::header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.split(';').next())
        .map_or("", str::trim);
    let reads_urlencoded = matches!(request.method().as_str(), "POST" | "PUT" | "PATCH")
        && request
            .headers()
            .get(http::header::CONTENT_TYPE)
            .is_some_and(|value| crate::form_media::recognizes_urlencoded(value.as_bytes()));
    if reads_urlencoded {
        match request
            .read_partial_byte_form_with_segment_limit(
                policy.urlencoded,
                Some(policy.body_segments),
            )
            .await
        {
            Ok(body) => {
                if let Some(error) = &body.diagnostic {
                    if let ServerError::Limit(reason) = error {
                        return Err(ServerError::Limit(reason.clone()));
                    }
                    diagnostic = Some(ServerError::Invalid(format!("parse form: {error}")));
                }
                let mut body_values = std::sync::Arc::try_unwrap(body)
                    .map_or_else(|shared| shared.values.clone(), |owned| owned.values);
                append_pairs(&mut body_values, merged);
                merged = body_values;
            }
            Err(
                error @ (ServerError::Limit(_)
                | ServerError::Memory(_)
                | ServerError::BodyClaimed
                | ServerError::FormPolicyConflict),
            ) => return Err(error),
            Err(error) => diagnostic = Some(error),
        }
    } else if matches!(mode, InitializeForm::FormValue)
        && content_type.eq_ignore_ascii_case("multipart/form-data")
    {
        match request
            .read_accounted_multipart_fields(
                policy.multipart,
                policy.multipart_fields,
                policy.multipart_values,
                policy.file_memory,
            )
            .await
        {
            Ok(body) => append_pairs(
                &mut merged,
                std::sync::Arc::try_unwrap(body)
                    .map_or_else(|shared| shared.values.clone(), |owned| owned.values),
            ),
            Err(error) => {
                if diagnostic.is_none() {
                    diagnostic = Some(error);
                }
            }
        }
    }
    Ok((ByteFormData { values: merged }, diagnostic))
}
