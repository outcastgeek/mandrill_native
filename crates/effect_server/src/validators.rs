//! Native HTTP validators and RFC 9110 precondition precedence.

use crate::{Request, ServerError};
use headers::{
    ETag, HeaderMapExt, IfMatch, IfModifiedSince, IfNoneMatch, IfUnmodifiedSince, LastModified,
};
use http::{HeaderMap, Method, StatusCode};
use std::time::SystemTime;

/// Validated dynamic body-bearing HTTP status. Body-forbidden codes cannot construct it.
#[derive(Clone, Copy, Debug)]
pub struct BodyStatus(StatusCode);
impl BodyStatus {
    /// Validate dynamic status and reject informational/204/205/304 body combinations.
    ///
    /// # Errors
    ///
    /// Returns `Invalid` for informational, 204, 205 or 304 statuses, which
    /// cannot describe this body-bearing response.
    pub fn new(status: StatusCode) -> Result<Self, ServerError> {
        if status.is_informational()
            || matches!(
                status,
                StatusCode::NO_CONTENT | StatusCode::RESET_CONTENT | StatusCode::NOT_MODIFIED
            )
        {
            Err(ServerError::Invalid("body-forbidden status".into()))
        } else {
            Ok(Self(status))
        }
    }
    /// Named HTTP success status usable without dynamic validation.
    #[allow(
        non_upper_case_globals,
        reason = "HTTP status spelling used by the public DSL"
    )]
    pub const Ok: Self = Self(StatusCode::OK);
    /// Named created-resource status.
    #[allow(
        non_upper_case_globals,
        reason = "HTTP status spelling used by the public DSL"
    )]
    pub const Created: Self = Self(StatusCode::CREATED);
    /// Return the validated native status.
    #[must_use]
    pub const fn native(self) -> StatusCode {
        self.0
    }
}
/// Body-bearing status spelling used by the consumer DSL.
pub type HttpStatus = BodyStatus;
/// Resource existence and validators. Missing resource and missing tag are distinct.
#[derive(Clone, Debug)]
pub struct ResourceValidators {
    /// Whether the selected current resource exists.
    pub exists: bool,
    /// Native `ETag` retains weak/strong semantics and checked quoted syntax.
    pub etag: Option<ETag>,
    /// Native date comparisons use HTTP second precision.
    pub last_modified: Option<SystemTime>,
}
/// A precondition decision made before body production or mutation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConditionalOutcome {
    /// Preconditions allow application work.
    Proceed,
    /// GET/HEAD representation is unchanged; no renderer should run.
    NotModified,
    /// Conditions reject retrieval or mutation.
    PreconditionFailed,
}
impl ResourceValidators {
    /// Apply validators to staged headers without producing the body.
    pub fn write(&self, headers: &mut HeaderMap) {
        if let Some(etag) = &self.etag {
            headers.typed_insert(etag.clone());
        }
        if let Some(modified) = self.last_modified {
            headers.typed_insert(LastModified::from(modified));
        }
    }
    /// Evaluate If-Match, If-Unmodified-Since, If-None-Match, If-Modified-Since in protocol order
    /// directly against an HTTP `Method` and `HeaderMap`.
    /// Malformed tag syntax is typed; invalid dates are ignored as RFC 9110 requires.
    ///
    /// # Errors
    ///
    /// Propagates malformed entity-tag condition or singleton-header decoding
    /// errors. Invalid date conditions remain ignored in protocol order.
    pub fn evaluate_headers(
        &self,
        method: &Method,
        headers: &HeaderMap,
    ) -> Result<ConditionalOutcome, ServerError> {
        validate_tag_condition_headers(headers, &http::header::IF_MATCH)?;
        validate_tag_condition_headers(headers, &http::header::IF_NONE_MATCH)?;
        let matched = headers
            .typed_try_get::<IfMatch>()
            .map_err(|_| ServerError::Invalid("if-match".into()))?;
        if let Some(condition) = matched {
            let passes = self.exists
                && (condition.is_any()
                    || self
                        .etag
                        .as_ref()
                        .is_some_and(|tag| condition.precondition_passes(tag)));
            if !passes {
                return Ok(ConditionalOutcome::PreconditionFailed);
            }
        } else if let (Ok(Some(condition)), Some(modified)) = (
            headers.typed_try_get::<IfUnmodifiedSince>(),
            self.last_modified,
        ) && self.exists
            && !condition.precondition_passes(modified)
        {
            return Ok(ConditionalOutcome::PreconditionFailed);
        }
        let retrieval = matches!(*method, Method::GET | Method::HEAD);
        if let Some(condition) = headers
            .typed_try_get::<IfNoneMatch>()
            .map_err(|_| ServerError::Invalid("if-none-match".into()))?
        {
            let wildcard = headers
                .get_all(http::header::IF_NONE_MATCH)
                .iter()
                .any(|value| value.as_bytes() == b"*");
            let representation_matches = self.exists
                && (wildcard
                    || self
                        .etag
                        .as_ref()
                        .is_some_and(|tag| !condition.precondition_passes(tag)));
            if representation_matches {
                return Ok(if retrieval {
                    ConditionalOutcome::NotModified
                } else {
                    ConditionalOutcome::PreconditionFailed
                });
            }
        } else if retrieval
            && let (Ok(Some(condition)), Some(modified)) = (
                headers.typed_try_get::<IfModifiedSince>(),
                self.last_modified,
            )
            && self.exists
            && !condition.is_modified(modified)
        {
            return Ok(ConditionalOutcome::NotModified);
        }
        Ok(ConditionalOutcome::Proceed)
    }

    /// Evaluate If-Match, If-Unmodified-Since, If-None-Match, If-Modified-Since in protocol order.
    /// Malformed tag syntax is typed; invalid dates are ignored as RFC 9110 requires.
    ///
    /// # Errors
    ///
    /// Propagates malformed entity-tag condition or singleton-header decoding
    /// errors. Invalid date conditions remain ignored in protocol order.
    pub fn evaluate(&self, request: &Request) -> Result<ConditionalOutcome, ServerError> {
        self.evaluate_headers(request.method(), request.headers())
    }
}

/// Evaluate an RFC 9110 §13.1.2 `If-None-Match` header value against a validated `ETag`
/// using the authoritative [`ResourceValidators::evaluate_headers`] evaluator.
///
/// # Errors
/// Returns `ServerError::Invalid` when `header_value` contains malformed entity-tag syntax.
pub fn if_none_match_matches(header_value: &str, etag: &ETag) -> Result<bool, ServerError> {
    let trimmed = header_value.trim();
    if trimmed.is_empty() {
        return Ok(false);
    }
    let hv = http::HeaderValue::from_str(trimmed)
        .map_err(|_| ServerError::Invalid("if-none-match".into()))?;
    let mut headers = HeaderMap::new();
    headers.insert(http::header::IF_NONE_MATCH, hv);
    let validators = ResourceValidators {
        exists: true,
        etag: Some(etag.clone()),
        last_modified: None,
    };
    Ok(matches!(
        validators.evaluate_headers(&Method::GET, &headers)?,
        ConditionalOutcome::NotModified
    ))
}

/// Validate every entity-tag list member using the native `ETag` parser, retaining quoted commas.
fn validate_tag_condition_headers(
    headers: &HeaderMap,
    name: &http::HeaderName,
) -> Result<(), ServerError> {
    let invalid = || ServerError::Invalid(name.as_str().to_owned());
    let mut last_was_wildcard = None;
    let mut validate = |value: &str| -> Result<(), ServerError> {
        let value = value.trim();
        let wildcard = value == "*";
        if last_was_wildcard == Some(true) || (wildcard && last_was_wildcard.is_some()) {
            return Err(invalid());
        }
        if !wildcard {
            value.parse::<ETag>().map_err(|_| invalid())?;
        }
        last_was_wildcard = Some(wildcard);
        Ok(())
    };
    for value in headers.get_all(name) {
        let value = value.to_str().map_err(|_| invalid())?;
        let mut quoted = false;
        let mut start = 0;
        for (index, byte) in value.bytes().enumerate() {
            if byte == b'"' {
                quoted.toggle();
            } else if byte == b',' && !quoted {
                validate(&value[start..index])?;
                start = index + 1;
            }
        }
        if quoted {
            return Err(invalid());
        }
        validate(&value[start..])?;
    }
    Ok(())
}
