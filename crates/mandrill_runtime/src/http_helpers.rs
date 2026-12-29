//! Stateless HTTP/URL/Cookie/Accept/Authority helpers standing strictly on `crates/effect_server`.

use crate::abi::MandrillStatus;
use crate::event_ring::StackFmt;
use crate::ffi::{map_defect_status, map_memory_status};
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner, OtelOpEnv};
use effect::{
    Cancellation, Effect, EffectConstruction, Exit, MetricKind, MetricValue,
    effect, effect_from_result, effect_try_future,
};
use effect_server::native::axum::body::Body;
use effect_server::native::headers::{ETag, LastModified};
use effect_server::native::http::header::{ACCEPT, CONTENT_TYPE, COOKIE, HeaderName};
use effect_server::native::http::uri::{Authority, Scheme, Uri};
use effect_server::native::http::{self, HeaderMap, HeaderValue, Method, StatusCode};
use effect_server::{
    BodyLimit, BodyStatus, ByteRangeOutcome, ConditionalOutcome, Field, FieldBounds, FieldSource,
    HttpProblem, MultipartPart, MultipartPolicy, ProblemStatus, RedirectStatus, Request,
    ResourceValidators, Scalar, ServerError, SsePolicy, SseRecord, TextUnit, ValidationProblem,
    decode_url_encoded_pairs, media_parts, resolve_single_byte_range, route,
    select_representation_from_headers, sse_cursor,
};
use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::future::Future;
use std::num::NonZeroUsize;
use std::pin::Pin;
use std::str::FromStr;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// Identity string `Scalar` codec for dynamic `effect_server::Route` captures and `Field` extraction.
#[must_use]
pub fn string_scalar() -> Scalar<String> {
    Scalar::new(|s| Ok(s.to_owned()), |s: &String| Ok(s.clone()))
}

/// RFC 3986 percent-encode `input` (`0`=path segment via `effect_server::Route`, `1`=query, `2`=fragment).
pub fn encode_url_part(mode: u32, input: &str) -> Result<String, MandrillStatus> {
    match mode {
        0 => {
            let seg = route! { literal("/"), capture("s", string_scalar()) }
                .map_err(|_| MandrillStatus::InternalDefect)?;
            let encoded = seg
                .path(&input.to_owned())
                .map_err(|_| MandrillStatus::InvalidArg)?;
            Ok(encoded.trim_start_matches('/').to_owned())
        }
        1 => Ok(percent_encode_with(input, is_rfc3986_unreserved)),
        2 => Ok(percent_encode_with(input, is_rfc3986_fragment)),
        _ => Err(MandrillStatus::InvalidArg),
    }
}

const fn is_rfc3986_unreserved(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~')
}

const fn is_rfc3986_fragment(b: u8) -> bool {
    is_rfc3986_unreserved(b)
        || matches!(
            b,
            b'!' | b'$'
                | b'&'
                | b'\''
                | b'('
                | b')'
                | b'*'
                | b'+'
                | b','
                | b';'
                | b'='
                | b':'
                | b'@'
                | b'/'
                | b'?'
        )
}

const fn hex_upper_nibble(n: u8) -> char {
    match n & 0x0F {
        0..=9 => (b'0' + (n & 0x0F)) as char,
        v => (b'A' + (v - 10)) as char,
    }
}

fn percent_encode_with(input: &str, keep: fn(u8) -> bool) -> String {
    let mut out = String::with_capacity(input.len());
    for &b in input.as_bytes() {
        if keep(b) {
            out.push(char::from(b));
        } else {
            out.push('%');
            out.push(hex_upper_nibble(b >> 4));
            out.push(hex_upper_nibble(b & 0x0F));
        }
    }
    out
}

/// Assemble a validated RFC 3986 URL (`[scheme://host[:port]] + base + [?query] + [#anchor]`).
pub fn format_url(
    base: &str,
    query: &[(&str, &str)],
    anchor: &str,
    scheme: &str,
    host: &str,
    port: u16,
    has_port: bool,
) -> Result<String, MandrillStatus> {
    if host.is_empty() && (!scheme.is_empty() || (has_port && port > 0)) {
        return Err(MandrillStatus::InvalidArg);
    }
    let (before_hash, existing_frag) = base.split_once('#').map_or((base, ""), |(a, b)| (a, b));
    let (path_part, existing_q) = before_hash
        .split_once('?')
        .map_or((before_hash, ""), |(a, b)| (a, b));

    let mut out = String::with_capacity(base.len() + 64);
    if !host.is_empty() {
        let auth = resolve_authority("", host, "", scheme, "", if has_port { port } else { 0 })?;
        out.push_str(&auth);
    }
    out.push_str(path_part);

    let mut has_q = !existing_q.is_empty();
    if has_q {
        out.push('?');
        out.push_str(existing_q);
    }
    for &(k, v) in query {
        out.push(if has_q { '&' } else { '?' });
        has_q = true;
        out.push_str(&encode_url_part(1, k)?);
        out.push('=');
        out.push_str(&encode_url_part(1, v)?);
    }

    let frag = if anchor.is_empty() {
        existing_frag
    } else {
        anchor
    };
    if !frag.is_empty() {
        out.push('#');
        out.push_str(&encode_url_part(2, frag)?);
    }
    Ok(out)
}

/// Join `prefix` and percent-encoded non-empty `segments`, then assemble full RFC 3986 URL.
pub fn join_encoded_path(
    prefix: &str,
    segments: &[&str],
    query: &[(&str, &str)],
    anchor: &str,
    scheme: &str,
    host: &str,
    port: u16,
) -> Result<String, MandrillStatus> {
    let mut path = String::from("/");
    let mut first = true;
    for part in prefix.split('/').filter(|s| !s.is_empty()) {
        if !first {
            path.push('/');
        }
        first = false;
        path.push_str(part);
    }
    for &seg in segments {
        if seg.is_empty() {
            continue;
        }
        if !first {
            path.push('/');
        }
        first = false;
        path.push_str(&encode_url_part(0, seg)?);
    }
    format_url(&path, query, anchor, scheme, host, port, port > 0)
}

/// Resolve and validate an HTTP authority (`scheme://host[:port]`) via `http::uri::Authority`.
pub fn resolve_authority(
    x_forwarded_host: &str,
    host: &str,
    x_forwarded_proto: &str,
    override_scheme: &str,
    override_host: &str,
    override_port: u16,
) -> Result<String, MandrillStatus> {
    let raw_host = if !override_host.trim().is_empty() {
        override_host.trim()
    } else if let Some(xfh) = x_forwarded_host.split(',').next().map(str::trim)
        && !xfh.is_empty()
    {
        xfh
    } else {
        host.trim()
    };

    if raw_host.is_empty() {
        if !override_scheme.trim().is_empty() || override_port > 0 {
            return Err(MandrillStatus::InvalidArg);
        }
        return Ok(String::new());
    }

    let authority = Authority::from_str(raw_host).map_err(|_| MandrillStatus::InvalidArg)?;
    let raw_scheme = if !override_scheme.trim().is_empty() {
        override_scheme.trim()
    } else if let Some(xfp) = x_forwarded_proto.split(',').next().map(str::trim)
        && !xfp.is_empty()
    {
        xfp
    } else {
        "http"
    };
    let scheme_lower = raw_scheme.to_ascii_lowercase();
    let _valid_scheme = Scheme::from_str(&scheme_lower).map_err(|_| MandrillStatus::InvalidArg)?;

    let effective_port = if override_port > 0 {
        Some(override_port)
    } else {
        authority.port_u16()
    };
    let default_port = default_port_for_scheme(&scheme_lower);
    let host_part = authority.host();
    let mut out = String::with_capacity(scheme_lower.len() + 3 + host_part.len() + 6);
    out.push_str(&scheme_lower);
    out.push_str("://");
    out.push_str(host_part);
    if let Some(p) = effective_port
        && default_port != Some(p)
    {
        let _ = write!(out, ":{p}");
    }
    Ok(out)
}

const fn default_port_for_scheme(scheme: &str) -> Option<u16> {
    if scheme.eq_ignore_ascii_case("http") {
        Some(80)
    } else if scheme.eq_ignore_ascii_case("https") {
        Some(443)
    } else {
        None
    }
}

/// Extract a decoded query parameter via `effect_server::decode_url_encoded_pairs`.
pub fn query_param(raw_query: &str, key: &str) -> Result<String, MandrillStatus> {
    let stripped = raw_query.strip_prefix('?').unwrap_or(raw_query);
    let pairs = decode_url_encoded_pairs(stripped.as_bytes(), false)
        .map_err(|_| MandrillStatus::InvalidArg)?;
    let vals = pairs.get(key.as_bytes()).ok_or(MandrillStatus::NotFound)?;
    let first = vals.first().ok_or(MandrillStatus::NotFound)?;
    String::from_utf8(first.clone()).map_err(|_| MandrillStatus::InvalidArg)
}

/// Extract a decoded `application/x-www-form-urlencoded` parameter via `effect_server`.
pub fn form_param(content_type: &str, body: &[u8], key: &str) -> Result<String, MandrillStatus> {
    if media_parts(content_type).is_err() {
        return Err(MandrillStatus::NotFound);
    }
    let essence = content_type.split(';').next().unwrap_or("").trim();
    if !essence.eq_ignore_ascii_case("application/x-www-form-urlencoded") {
        return Err(MandrillStatus::NotFound);
    }
    let pairs = decode_url_encoded_pairs(body, false).map_err(|_| MandrillStatus::InvalidArg)?;
    let vals = pairs.get(key.as_bytes()).ok_or(MandrillStatus::NotFound)?;
    let first = vals.first().ok_or(MandrillStatus::NotFound)?;
    String::from_utf8(first.clone()).map_err(|_| MandrillStatus::InvalidArg)
}

/// Split and strictly RFC 3986 percent-decode `path` segments (`+` literal, rejects `%00`),
/// packed as `[u32 count][u32 len, utf8_bytes]*`.
pub fn parse_traversal_segments(path: &str) -> Result<Vec<u8>, MandrillStatus> {
    let mut segments: Vec<String> = Vec::new();
    for raw in path.split('/').filter(|s| !s.is_empty()) {
        let bytes = raw.as_bytes();
        let mut decoded = Vec::with_capacity(bytes.len());
        let mut i = 0usize;
        while let Some(&b) = bytes.get(i) {
            if b == b'%' {
                let h1 = hex_val(*bytes.get(i + 1).ok_or(MandrillStatus::InvalidArg)?)?;
                let h2 = hex_val(*bytes.get(i + 2).ok_or(MandrillStatus::InvalidArg)?)?;
                let val = (h1 << 4) | h2;
                if val == 0 {
                    return Err(MandrillStatus::InvalidArg);
                }
                decoded.push(val);
                i += 3;
            } else if b == 0 {
                return Err(MandrillStatus::InvalidArg);
            } else {
                decoded.push(b);
                i += 1;
            }
        }
        let s = String::from_utf8(decoded).map_err(|_| MandrillStatus::InvalidArg)?;
        segments.push(s);
    }
    let count = u32::try_from(segments.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    let mut out = Vec::with_capacity(4 + path.len() + segments.len() * 4);
    out.extend_from_slice(&count.to_le_bytes());
    for seg in &segments {
        let len = u32::try_from(seg.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(seg.as_bytes());
    }
    Ok(out)
}

const fn hex_val(b: u8) -> Result<u8, MandrillStatus> {
    match b {
        b'0'..=b'9' => Ok(b - b'0'),
        b'a'..=b'f' => Ok(b - b'a' + 10),
        b'A'..=b'F' => Ok(b - b'A' + 10),
        _ => Err(MandrillStatus::InvalidArg),
    }
}

/// Extract RFC 6265 cookie `name` from a `Cookie` header via `effect_server::FieldSource::Cookie`.
pub fn cookie_get(header_val: &str, name: &str) -> Result<String, MandrillStatus> {
    if name.is_empty() {
        return Err(MandrillStatus::InvalidArg);
    }
    let hv = HeaderValue::from_str(header_val).map_err(|_| MandrillStatus::InvalidArg)?;
    let mut http_req = http::Request::new(effect_server::native::axum::body::Body::empty());
    http_req.headers_mut().insert(COOKIE, hv);
    let cancel = effect::Cancellation::try_new().map_err(|_| MandrillStatus::InternalDefect)?;
    let req = Request::from_native(http_req, cancel).map_err(|_| MandrillStatus::InternalDefect)?;
    let bounds = FieldBounds {
        count: std::num::NonZeroUsize::MIN,
        length: std::num::NonZeroUsize::new(header_val.len())
            .unwrap_or(std::num::NonZeroUsize::MIN),
        unit: TextUnit::Bytes,
    };
    let field = Field::new(FieldSource::Cookie, name, bounds, string_scalar());
    let val = field
        .optional(&req, None)
        .map_err(|_| MandrillStatus::InvalidArg)?
        .ok_or(MandrillStatus::NotFound)?;
    let unquoted = val
        .strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .unwrap_or(&val);
    Ok(unquoted.to_owned())
}

/// Extract leading `"name=value"` pair from an RFC 6265 `Set-Cookie` header.
pub fn parse_set_cookie_pair(set_cookie: &str) -> Result<String, MandrillStatus> {
    let _valid = HeaderValue::from_str(set_cookie).map_err(|_| MandrillStatus::InvalidArg)?;
    let first = set_cookie.split(';').next().unwrap_or("").trim();
    let (name, val) = first.split_once('=').ok_or(MandrillStatus::InvalidArg)?;
    let name = name.trim();
    if name.is_empty() {
        return Err(MandrillStatus::InvalidArg);
    }
    let trimmed_val = val.trim();
    let mut out = String::with_capacity(name.len() + 1 + trimmed_val.len());
    let _ = write!(out, "{name}={trimmed_val}");
    Ok(out)
}

/// Negotiate winning media offer index per RFC 9110 §12.5.1 via `effect_server::select_representation_from_headers`.
pub fn negotiate_accept(accept_header: &str, offers: &[(&str, &str)]) -> Result<i64, MandrillStatus> {
    let mut headers = HeaderMap::new();
    if !accept_header.trim().is_empty() {
        let hv = HeaderValue::from_str(accept_header).map_err(|_| MandrillStatus::InvalidArg)?;
        headers.insert(ACCEPT, hv);
    }
    let mut prepared = Vec::with_capacity(offers.len());
    for &(ty, sub) in offers {
        let mut buf = StackFmt::<128>::new();
        let hv = if ty.len().saturating_add(1).saturating_add(sub.len()) <= 128 {
            let _ = write!(buf, "{ty}/{sub}");
            HeaderValue::from_str(buf.as_str()).map_err(|_| MandrillStatus::InvalidArg)?
        } else {
            let mut combined = String::with_capacity(ty.len() + 1 + sub.len());
            let _ = write!(combined, "{ty}/{sub}");
            HeaderValue::from_str(&combined).map_err(|_| MandrillStatus::InvalidArg)?
        };
        prepared.push((hv, None));
    }
    let winner = select_representation_from_headers(&prepared, &headers)
        .map_err(|_| MandrillStatus::InvalidArg)?;
    winner.map_or(Ok(-1), |idx| {
        i64::try_from(idx).map_err(|_| MandrillStatus::InternalDefect)
    })
}

/// Check whether `media_type` is acceptable under RFC 9110 `accept_header` via `effect_server`.
pub fn accept_matches(accept_header: &str, media_type: &str) -> Result<bool, MandrillStatus> {
    let _valid = media_parts(media_type).map_err(|_| MandrillStatus::InvalidArg)?;
    let essence = media_type.split(';').next().unwrap_or("").trim();
    let hv = HeaderValue::from_str(essence).map_err(|_| MandrillStatus::InvalidArg)?;
    let mut headers = HeaderMap::new();
    if !accept_header.trim().is_empty() {
        let ahv = HeaderValue::from_str(accept_header).map_err(|_| MandrillStatus::InvalidArg)?;
        headers.insert(ACCEPT, ahv);
    }
    let selected = select_representation_from_headers(&[(hv, None)], &headers)
        .map_err(|_| MandrillStatus::InvalidArg)?;
    Ok(selected.is_some())
}

/// Validate CSRF same-origin per RFC 3986 authority rules via `http::Uri` & `http::uri::Authority`.
pub fn check_same_origin(host_header: &str, origin_or_referer: &str) -> Result<(), MandrillStatus> {
    let host_trimmed = host_header.trim();
    let origin_trimmed = origin_or_referer.trim();
    if host_trimmed.is_empty() || origin_trimmed.is_empty() {
        return Err(MandrillStatus::Forbidden);
    }
    let uri = Uri::from_str(origin_trimmed).map_err(|_| MandrillStatus::Forbidden)?;
    let scheme = uri.scheme_str().ok_or(MandrillStatus::Forbidden)?;
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return Err(MandrillStatus::Forbidden);
    }
    let origin_auth = uri.authority().ok_or(MandrillStatus::Forbidden)?;
    let host_auth = Authority::from_str(host_trimmed).map_err(|_| MandrillStatus::Forbidden)?;
    if origin_auth.as_str().contains('@') || host_auth.as_str().contains('@') {
        return Err(MandrillStatus::Forbidden);
    }
    let default_port = default_port_for_scheme(scheme);
    let origin_port = origin_auth.port_u16().or(default_port);
    let host_port = host_auth.port_u16().or(default_port);
    if origin_auth.host().eq_ignore_ascii_case(host_auth.host()) && origin_port == host_port {
        Ok(())
    } else {
        Err(MandrillStatus::Forbidden)
    }
}

/// Binary-pack header pairs as `[u32 count]([u32 klen][k][u32 vlen][v])*`.
pub fn pack_headers_binary(headers: &[(String, String)]) -> Result<Vec<u8>, MandrillStatus> {
    let count = u32::try_from(headers.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    let mut out = Vec::with_capacity(4 + headers.len() * 32);
    out.extend_from_slice(&count.to_le_bytes());
    for (k, v) in headers {
        let klen = u32::try_from(k.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
        let vlen = u32::try_from(v.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
        out.extend_from_slice(&klen.to_le_bytes());
        out.extend_from_slice(k.as_bytes());
        out.extend_from_slice(&vlen.to_le_bytes());
        out.extend_from_slice(v.as_bytes());
    }
    Ok(out)
}

/// Format header pairs as `"name: value\n"` lines for `mandrill_server_read_synthetic_response`.
#[must_use]
pub fn format_headers_text(headers: &[(String, String)]) -> String {
    let mut out = String::with_capacity(headers.len() * 32);
    for (k, v) in headers {
        out.push_str(k);
        out.push_str(": ");
        out.push_str(v);
        out.push('\n');
    }
    out
}

// ===========================================================================
// Phase R11: Status Validators, ResourceValidators, Representations, SSE,
// RFC 9457 Problems, Set-Cookie, Single Byte-Range, & Bounded Multipart
// ===========================================================================

/// Maximum Unix timestamp representable as an RFC 9110 `IMF-fixdate` (`9999-12-31T23:59:59Z`).
const MAX_HTTP_DATE_SECS: i64 = 253_402_300_799;

/// Map every `effect_server::ServerError` variant exhaustively into `MandrillStatus`.
fn map_server_error(err: &ServerError) -> MandrillStatus {
    match err {
        ServerError::Missing(_)
        | ServerError::Duplicate(_)
        | ServerError::Invalid(_)
        | ServerError::FormPolicyConflict
        | ServerError::Schema(_)
        | ServerError::Multipart(_)
        | ServerError::MultipartRejection(_) => MandrillStatus::InvalidArg,
        ServerError::Limit(_) | ServerError::OutputLimit(_) => MandrillStatus::MemoryUnderbudget,
        ServerError::BodyClaimed => MandrillStatus::Conflict,
        ServerError::Disconnected => MandrillStatus::Closed,
        ServerError::Memory(mem) => map_memory_status(*mem),
        ServerError::Provider(_) => MandrillStatus::NoSlot,
        ServerError::Transport(_) | ServerError::WebSocketUpgrade(_) => {
            MandrillStatus::ProtocolError
        }
        ServerError::Io(_) => MandrillStatus::IoError,
        ServerError::SharedInput(inner) => map_server_error(inner),
        ServerError::Configuration(_) | ServerError::StaticConfiguration(_) => {
            MandrillStatus::InvalidConfig
        }
    }
}

fn parse_http_method(method: &str) -> Result<Method, MandrillStatus> {
    let trimmed = method.trim();
    if trimmed.is_empty() {
        return Err(MandrillStatus::InvalidArg);
    }
    Method::from_str(&trimmed.to_ascii_uppercase()).map_err(|_| MandrillStatus::InvalidArg)
}

fn parse_header_map(headers: &[(&str, &str)]) -> Result<HeaderMap, MandrillStatus> {
    let mut map = HeaderMap::with_capacity(headers.len());
    for &(k, v) in headers {
        let name = HeaderName::from_bytes(k.as_bytes()).map_err(|_| MandrillStatus::InvalidArg)?;
        let val = HeaderValue::from_str(v).map_err(|_| MandrillStatus::InvalidArg)?;
        map.try_append(name, val)
            .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    }
    Ok(map)
}

fn system_time_from_unix_secs(secs: i64) -> Result<SystemTime, MandrillStatus> {
    if !(0..=MAX_HTTP_DATE_SECS).contains(&secs) {
        return Err(MandrillStatus::InvalidArg);
    }
    UNIX_EPOCH
        .checked_add(Duration::from_secs(secs.unsigned_abs()))
        .ok_or(MandrillStatus::InvalidArg)
}

/// Validate a dynamic body-bearing HTTP status code via `effect_server::BodyStatus::new`
/// (rejects 1xx, 204, 205, 304, and invalid codes).
pub fn validate_body_status(code: u16) -> Result<u16, MandrillStatus> {
    let status = StatusCode::from_u16(code).map_err(|_| MandrillStatus::InvalidArg)?;
    let valid = BodyStatus::new(status).map_err(|_| MandrillStatus::InvalidArg)?;
    Ok(valid.native().as_u16())
}

/// Validate an RFC 9457 HTTP 4xx/5xx error status code via `effect_server::ProblemStatus::new`.
pub fn validate_problem_status(code: u16) -> Result<u16, MandrillStatus> {
    let status = StatusCode::from_u16(code).map_err(|_| MandrillStatus::InvalidArg)?;
    let valid = ProblemStatus::new(status).map_err(|_| MandrillStatus::InvalidArg)?;
    Ok(valid.status_code().as_u16())
}

/// Validate an HTTP redirect status code (`301`/`302`/`303`/`307`/`308`) via
/// `effect_server::RedirectStatus::new`.
pub fn validate_redirect_status(code: u16) -> Result<u16, MandrillStatus> {
    let status = StatusCode::from_u16(code).map_err(|_| MandrillStatus::InvalidArg)?;
    let _valid = RedirectStatus::new(status).map_err(|_| MandrillStatus::InvalidArg)?;
    Ok(status.as_u16())
}

/// Outcome of RFC 9110 §13.2.2 precondition evaluation via `effect_server::ResourceValidators`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ValidatorEvalResult {
    /// `0` = Proceed, `1` = `NotModified` (`304`), `2` = `PreconditionFailed` (`412`).
    pub decision: u32,
    /// HTTP status code (`200` on Proceed, `304` on `NotModified`, `412` on `PreconditionFailed`).
    pub status_code: u16,
    /// Canonical validator headers formatted as `"name: value\n"` lines.
    pub headers_text: String,
}

/// Evaluate RFC 9110 §13.2.2 conditional preconditions (`If-Match`, `If-Unmodified-Since`,
/// `If-None-Match`, `If-Modified-Since`) and format validator headers via
/// `effect_server::ResourceValidators`.
pub fn evaluate_resource_validators(
    method: &str,
    exists: bool,
    etag: Option<&str>,
    last_modified_secs: Option<i64>,
    req_headers: &[(&str, &str)],
) -> Result<ValidatorEvalResult, MandrillStatus> {
    let http_method = parse_http_method(method)?;
    let header_map = parse_header_map(req_headers)?;
    let parsed_etag = etag
        .map(|raw| raw.parse::<ETag>().map_err(|_| MandrillStatus::InvalidArg))
        .transpose()?;
    let last_modified = last_modified_secs
        .map(system_time_from_unix_secs)
        .transpose()?;
    let validators = ResourceValidators {
        exists,
        etag: parsed_etag,
        last_modified,
    };
    let outcome = validators
        .evaluate_headers(&http_method, &header_map)
        .map_err(|e| map_server_error(&e))?;
    let (decision, status_code) = match outcome {
        ConditionalOutcome::Proceed => (0, StatusCode::OK.as_u16()),
        ConditionalOutcome::NotModified => (1, StatusCode::NOT_MODIFIED.as_u16()),
        ConditionalOutcome::PreconditionFailed => (2, StatusCode::PRECONDITION_FAILED.as_u16()),
    };
    let mut out_headers = HeaderMap::new();
    validators.write(&mut out_headers);
    let mut pairs = Vec::with_capacity(out_headers.len());
    for (name, value) in &out_headers {
        if let Ok(v) = value.to_str() {
            pairs.push((name.as_str().to_owned(), v.to_owned()));
        }
    }
    Ok(ValidatorEvalResult {
        decision,
        status_code,
        headers_text: format_headers_text(&pairs),
    })
}

/// Outcome of RFC 9110 content and language negotiation via `effect_server::Representations`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RepresentationResult {
    /// `true` when an offer matched; `false` on HTTP `406 Not Acceptable`.
    pub matched: bool,
    /// Zero-based index into `offers` when `matched` is `true` (`0` otherwise).
    pub index: usize,
    /// Selected `Content-Type` header value (empty on 406).
    pub content_type: String,
    /// Selected `Content-Language` header value (empty when language-neutral or 406).
    pub content_language: String,
    /// Canonical `Vary` header value (`"Accept, Accept-Language"`).
    pub vary_header: String,
    /// `true` for `HEAD` requests where response metadata is retained and body is suppressed.
    pub suppress_body: bool,
}

fn validate_rep_language_tag(tag: &str) -> Result<String, MandrillStatus> {
    if tag.is_empty()
        || !tag
            .split('-')
            .all(|seg| !seg.is_empty() && seg.bytes().all(|b| b.is_ascii_alphanumeric()))
    {
        return Err(MandrillStatus::InvalidArg);
    }
    Ok(tag.to_ascii_lowercase())
}

/// Validate non-empty, duplicate-free representation offers via `effect_server::media_parts`
/// and negotiate `Accept` + `Accept-Language` via `effect_server::select_representation_from_headers`.
pub fn negotiate_representation(
    method: &str,
    offers: &[(&str, Option<&str>)],
    req_headers: &[(&str, &str)],
) -> Result<RepresentationResult, MandrillStatus> {
    if offers.is_empty() {
        return Err(MandrillStatus::InvalidConfig);
    }
    let http_method = parse_http_method(method)?;
    let suppress_body = http_method == Method::HEAD;
    let header_map = parse_header_map(req_headers)?;
    let mut parsed_offers = Vec::with_capacity(offers.len());
    let mut seen = BTreeSet::new();
    for &(media, lang) in offers {
        let _parts = media_parts(media).map_err(|e| map_server_error(&e))?;
        let essence = media.split(';').next().unwrap_or("").trim();
        let (ty, sub) = essence.split_once('/').ok_or(MandrillStatus::InvalidArg)?;
        let (ty, sub) = (ty.trim(), sub.trim());
        if ty == "*" || sub == "*" {
            return Err(MandrillStatus::InvalidArg);
        }
        let media_hv = HeaderValue::from_str(media).map_err(|_| MandrillStatus::InvalidArg)?;
        let norm_lang = lang.map(validate_rep_language_tag).transpose()?;
        let lang_hv = lang
            .map(|tag| HeaderValue::from_str(tag).map_err(|_| MandrillStatus::InvalidArg))
            .transpose()?;
        let mut norm_media = String::with_capacity(ty.len() + 1 + sub.len());
        let _ = write!(norm_media, "{ty}/{sub}");
        norm_media.make_ascii_lowercase();
        let key = (norm_media, norm_lang);
        if !seen.insert(key) {
            return Err(MandrillStatus::InvalidConfig);
        }
        parsed_offers.push((media_hv, lang_hv));
    }
    let selected = select_representation_from_headers(&parsed_offers, &header_map)
        .map_err(|e| map_server_error(&e))?;
    match selected {
        Some(idx) => {
            let &(ct, lang) = offers.get(idx).ok_or(MandrillStatus::InternalDefect)?;
            Ok(RepresentationResult {
                matched: true,
                index: idx,
                content_type: ct.to_owned(),
                content_language: lang.map_or_else(String::new, str::to_owned),
                vary_header: String::from("Accept, Accept-Language"),
                suppress_body,
            })
        }
        None => Ok(RepresentationResult {
            matched: false,
            index: 0,
            content_type: String::new(),
            content_language: String::new(),
            vary_header: String::from("Accept, Accept-Language"),
            suppress_body,
        }),
    }
}

const fn build_sse_policy(
    frame_bytes: usize,
    cursor_bytes: usize,
) -> Result<SsePolicy, MandrillStatus> {
    let Some(frame_bytes) = NonZeroUsize::new(frame_bytes) else {
        return Err(MandrillStatus::InvalidConfig);
    };
    let Some(cursor_bytes) = NonZeroUsize::new(cursor_bytes) else {
        return Err(MandrillStatus::InvalidConfig);
    };
    Ok(SsePolicy {
        frame_bytes,
        cursor_bytes,
    })
}

/// Validate and encode an SSE record strictly via `effect_server::SsePolicy` and
/// `SseRecord::{prepared_len, prepared_encode}`.
pub fn encode_sse_record(
    frame_bytes: usize,
    cursor_bytes: usize,
    event: Option<&str>,
    id: Option<&str>,
    retry_ms: Option<u64>,
    data: &str,
) -> Result<Vec<u8>, MandrillStatus> {
    let policy = build_sse_policy(frame_bytes, cursor_bytes)?;
    let record = SseRecord {
        event: event.map(str::to_owned),
        id: id.map(str::to_owned),
        retry: retry_ms.map(Duration::from_millis),
        data: data.to_owned(),
    };
    let len = record
        .prepared_len(policy)
        .map_err(|e| map_server_error(&e))?;
    let mut out = Vec::new();
    out.try_reserve_exact(len)
        .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    out.resize(len, 0);
    record
        .prepared_encode(&mut out)
        .map_err(map_memory_status)?;
    Ok(out)
}

/// Extract and validate `Last-Event-ID` from request headers directly via
/// `effect_server::sse_cursor`.
pub fn extract_sse_cursor(
    req_headers: &[(&str, &str)],
    frame_bytes: usize,
    cursor_bytes: usize,
) -> Result<Option<String>, MandrillStatus> {
    let policy = build_sse_policy(frame_bytes, cursor_bytes)?;
    let header_map = parse_header_map(req_headers)?;
    let mut http_req = http::Request::new(Body::empty());
    *http_req.headers_mut() = header_map;
    let cancel = Cancellation::try_new().map_err(|_| MandrillStatus::InternalDefect)?;
    let req = Request::from_native(http_req, cancel).map_err(|_| MandrillStatus::InternalDefect)?;
    sse_cursor(&req, policy).map_err(|e| map_server_error(&e))
}

/// Encode an RFC 9457 JSON problem payload strictly via `effect_server::HttpProblem::write_json`.
pub fn format_http_problem_json(
    status: u16,
    type_uri: &str,
    title: &str,
    detail: Option<&str>,
    instance: Option<&str>,
) -> Result<Vec<u8>, MandrillStatus> {
    let code = StatusCode::from_u16(status).map_err(|_| MandrillStatus::InvalidArg)?;
    let problem_status = ProblemStatus::new(code).map_err(|_| MandrillStatus::InvalidArg)?;
    let problem = HttpProblem {
        type_uri: type_uri.to_owned(),
        title: title.to_owned(),
        status: problem_status,
        detail: detail.map(str::to_owned),
        instance: instance.map(str::to_owned),
    };
    let mut buf = Vec::new();
    problem
        .write_json(&mut buf)
        .map_err(|e| map_server_error(&e))?;
    Ok(buf)
}

/// Encode an RFC 9457 validation problem payload strictly via
/// `effect_server::ValidationProblem::write_json`.
pub fn format_validation_problem_json(
    status: u16,
    title: &str,
    field_errors: &[(&str, &str)],
) -> Result<Vec<u8>, MandrillStatus> {
    let code = StatusCode::from_u16(status).map_err(|_| MandrillStatus::InvalidArg)?;
    let problem_status = ProblemStatus::new(code).map_err(|_| MandrillStatus::InvalidArg)?;
    let mut errors: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for &(field, msg) in field_errors {
        errors
            .entry(field.to_owned())
            .or_default()
            .push(msg.to_owned());
    }
    let problem = ValidationProblem {
        status: problem_status,
        title: title.to_owned(),
        errors,
    };
    let mut buf = Vec::new();
    problem
        .write_json(&mut buf)
        .map_err(|e| map_server_error(&e))?;
    Ok(buf)
}

const fn is_http_tchar(b: u8) -> bool {
    b.is_ascii_alphanumeric()
        || matches!(
            b,
            b'!' | b'#'
                | b'$'
                | b'%'
                | b'&'
                | b'\''
                | b'*'
                | b'+'
                | b'-'
                | b'.'
                | b'^'
                | b'_'
                | b'`'
                | b'|'
                | b'~'
        )
}

const fn is_cookie_token(s: &str) -> bool {
    let mut bytes = s.as_bytes();
    if bytes.is_empty() {
        return false;
    }
    while let Some((&b, rest)) = bytes.split_first() {
        if !is_http_tchar(b) {
            return false;
        }
        bytes = rest;
    }
    true
}

const fn normalize_same_site(raw: &str) -> Option<&'static str> {
    if raw.eq_ignore_ascii_case("lax") {
        Some("Lax")
    } else if raw.eq_ignore_ascii_case("strict") {
        Some("Strict")
    } else if raw.eq_ignore_ascii_case("none") {
        Some("None")
    } else {
        None
    }
}

fn validate_cookie_domain(domain: Option<&str>) -> Result<Option<&str>, MandrillStatus> {
    domain
        .map(|dom| {
            if dom.is_empty()
                || dom.contains(';')
                || dom.as_bytes().iter().any(u8::is_ascii_whitespace)
            {
                return Err(MandrillStatus::InvalidArg);
            }
            let _valid = HeaderValue::from_str(dom).map_err(|_| MandrillStatus::InvalidArg)?;
            Ok(dom)
        })
        .transpose()
}

/// Validate an RFC 6265 `Set-Cookie` header value via `http::HeaderValue::from_str`
/// (rejects empty values, control characters, missing `=`, and invalid cookie names).
pub fn validate_set_cookie_header(raw: &str) -> Result<String, MandrillStatus> {
    if raw.trim().is_empty() {
        return Err(MandrillStatus::InvalidArg);
    }
    let _valid = HeaderValue::from_str(raw).map_err(|_| MandrillStatus::InvalidArg)?;
    let first = raw.split(';').next().unwrap_or("");
    let (name, _val) = first.split_once('=').ok_or(MandrillStatus::InvalidArg)?;
    if !is_cookie_token(name.trim()) {
        return Err(MandrillStatus::InvalidArg);
    }
    Ok(raw.to_owned())
}

/// Format a validated RFC 6265 deletion `Set-Cookie` header value emitting
/// `Max-Age=0; Expires=Thu, 01 Jan 1970 00:00:00 GMT`.
pub fn format_deletion_cookie(
    name: &str,
    path: &str,
    domain: Option<&str>,
    secure: bool,
    http_only: bool,
    same_site: Option<&str>,
) -> Result<String, MandrillStatus> {
    if !is_cookie_token(name) {
        return Err(MandrillStatus::InvalidArg);
    }
    let _valid_name = HeaderValue::from_str(name).map_err(|_| MandrillStatus::InvalidArg)?;
    if path.contains(';') {
        return Err(MandrillStatus::InvalidArg);
    }
    let _valid_path = HeaderValue::from_str(path).map_err(|_| MandrillStatus::InvalidArg)?;
    let validated_domain = validate_cookie_domain(domain)?;
    let canonical_same_site = same_site
        .map(|raw_ss| {
            let _valid_ss =
                HeaderValue::from_str(raw_ss).map_err(|_| MandrillStatus::InvalidArg)?;
            normalize_same_site(raw_ss.trim()).ok_or(MandrillStatus::InvalidArg)
        })
        .transpose()?;

    let mut out = String::with_capacity(name.len() + path.len() + 96);
    out.push_str(name);
    out.push('=');
    if http_only {
        out.push_str("; HttpOnly");
    }
    if let Some(ss) = canonical_same_site {
        out.push_str("; SameSite=");
        out.push_str(ss);
    }
    if secure {
        out.push_str("; Secure");
    }
    if !path.is_empty() {
        out.push_str("; Path=");
        out.push_str(path);
    }
    if let Some(dom) = validated_domain {
        out.push_str("; Domain=");
        out.push_str(dom);
    }
    out.push_str("; Max-Age=0; Expires=Thu, 01 Jan 1970 00:00:00 GMT");
    let _valid_out = HeaderValue::from_str(&out).map_err(|_| MandrillStatus::InvalidArg)?;
    Ok(out)
}

/// Outcome of RFC 9110 §14.2 single byte-range resolution via
/// `effect_server::resolve_single_byte_range`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ByteRangeResolution {
    /// `0` = Full (`200`), `1` = Partial (`206`), `2` = Unsatisfiable (`416`).
    pub kind: u32,
    /// Inclusive zero-based start byte offset (`0` for Full/Unsatisfiable).
    pub start: u64,
    /// Inclusive zero-based end byte offset (`total_len - 1` for non-empty Full, `0` otherwise).
    pub end: u64,
    /// Total representation length in bytes.
    pub total_len: u64,
    /// RFC 9110 `Content-Range` header value (`""` for Full, `"bytes start-end/total"` for
    /// Partial, `"bytes */total"` for Unsatisfiable).
    pub content_range: String,
}

/// Resolve an RFC 9110 `Range` + optional `If-Range` header against `total_len` directly via
/// `effect_server::resolve_single_byte_range`.
pub fn resolve_file_byte_range(
    range_header: Option<&str>,
    if_range: Option<&str>,
    etag: Option<&str>,
    last_modified_secs: Option<i64>,
    total_len: u64,
) -> Result<ByteRangeResolution, MandrillStatus> {
    let range_hv = range_header
        .map(|raw| HeaderValue::from_str(raw).map_err(|_| MandrillStatus::InvalidArg))
        .transpose()?;
    let if_range_hv = if_range
        .map(|raw| HeaderValue::from_str(raw).map_err(|_| MandrillStatus::InvalidArg))
        .transpose()?;
    let parsed_etag = etag
        .map(|raw| raw.parse::<ETag>().map_err(|_| MandrillStatus::InvalidArg))
        .transpose()?;
    let parsed_lm = last_modified_secs
        .map(|secs| system_time_from_unix_secs(secs).map(LastModified::from))
        .transpose()?;
    let outcome = resolve_single_byte_range(
        range_hv.as_ref(),
        if_range_hv.as_ref(),
        parsed_etag.as_ref(),
        parsed_lm.as_ref(),
        total_len,
    )
    .map_err(|e| map_server_error(&e))?;
    match outcome {
        ByteRangeOutcome::Full => Ok(ByteRangeResolution {
            kind: 0,
            start: 0,
            end: total_len.saturating_sub(1),
            total_len,
            content_range: String::new(),
        }),
        ByteRangeOutcome::Partial {
            start,
            end_inclusive,
        } => {
            let mut range_buf = StackFmt::<64>::new();
            let _ = write!(range_buf, "bytes {start}-{end_inclusive}/{total_len}");
            Ok(ByteRangeResolution {
                kind: 1,
                start,
                end: end_inclusive,
                total_len,
                content_range: range_buf.as_str().to_owned(),
            })
        }
        ByteRangeOutcome::Unsatisfiable => {
            let mut range_buf = StackFmt::<64>::new();
            let _ = write!(range_buf, "bytes */{total_len}");
            Ok(ByteRangeResolution {
                kind: 2,
                start: 0,
                end: 0,
                total_len,
                content_range: range_buf.as_str().to_owned(),
            })
        }
    }
}

/// Explicit non-zero resource bounds mirroring `effect_server::MultipartPolicy`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MultipartBounds {
    pub body_bytes: usize,
    pub part_bytes: usize,
    pub header_bytes: usize,
    pub max_headers: usize,
    pub parts: usize,
    pub field_bytes: usize,
    pub memory_bytes: usize,
}

struct MultipartRecord {
    name: String,
    file_name: String,
    content_type: String,
    data: Vec<u8>,
}

const fn build_multipart_policy(bounds: MultipartBounds) -> Result<MultipartPolicy, MandrillStatus> {
    let Some(body_bytes) = NonZeroUsize::new(bounds.body_bytes) else {
        return Err(MandrillStatus::InvalidConfig);
    };
    let Some(part_bytes) = NonZeroUsize::new(bounds.part_bytes) else {
        return Err(MandrillStatus::InvalidConfig);
    };
    let Some(header_bytes) = NonZeroUsize::new(bounds.header_bytes) else {
        return Err(MandrillStatus::InvalidConfig);
    };
    let Some(max_headers) = NonZeroUsize::new(bounds.max_headers) else {
        return Err(MandrillStatus::InvalidConfig);
    };
    let Some(parts) = NonZeroUsize::new(bounds.parts) else {
        return Err(MandrillStatus::InvalidConfig);
    };
    let Some(field_bytes) = NonZeroUsize::new(bounds.field_bytes) else {
        return Err(MandrillStatus::InvalidConfig);
    };
    let Some(memory_bytes) = NonZeroUsize::new(bounds.memory_bytes) else {
        return Err(MandrillStatus::InvalidConfig);
    };
    Ok(MultipartPolicy {
        body: BodyLimit::new(body_bytes),
        part_bytes,
        header_bytes,
        max_headers,
        parts,
        field_bytes,
        memory_bytes,
    })
}

fn read_multipart_part_fut<'a>(
    mut part: MultipartPart<'a>,
    policy: MultipartPolicy,
    remaining_mem: usize,
) -> Pin<Box<dyn Future<Output = Result<MultipartRecord, ServerError>> + Send + 'a>> {
    Box::pin(async move {
        let name = part.name().unwrap_or("").to_owned();
        let file_name = part.file_name().unwrap_or("").to_owned();
        let is_file = !file_name.is_empty();
        let meta_len = name
            .len()
            .checked_add(file_name.len())
            .ok_or_else(|| ServerError::Limit("multipart memory".into()))?;
        if meta_len > remaining_mem {
            return Err(ServerError::Limit("multipart memory".into()));
        }
        let mut data = Vec::new();
        while let Some(chunk) = part.chunk().await? {
            let next_len = data
                .len()
                .checked_add(chunk.len())
                .ok_or_else(|| ServerError::Limit("multipart part".into()))?;
            if !is_file && next_len > policy.field_bytes.get() {
                return Err(ServerError::Limit("multipart field".into()));
            }
            let part_total = meta_len
                .checked_add(next_len)
                .ok_or_else(|| ServerError::Limit("multipart memory".into()))?;
            if part_total > remaining_mem {
                return Err(ServerError::Limit("multipart memory".into()));
            }
            data.extend_from_slice(&chunk);
        }
        Ok(MultipartRecord {
            name,
            file_name,
            content_type: String::new(),
            data,
        })
    })
}

fn collect_multipart_effect(
    req: Request,
    policy: MultipartPolicy,
) -> Effect<Vec<MultipartRecord>, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            req.with_multipart(policy, move |mut reader| async move {
                let mut parts = Vec::new();
                let mut mem_used = 0usize;
                loop {
                    let remaining_mem = policy.memory_bytes.get().saturating_sub(mem_used);
                    let Some(part) = reader
                        .next(move |part| read_multipart_part_fut(part, policy, remaining_mem))
                        .await?
                    else {
                        break;
                    };
                    let part_mem = part
                        .name
                        .len()
                        .checked_add(part.file_name.len())
                        .and_then(|n| n.checked_add(part.content_type.len()))
                        .and_then(|n| n.checked_add(part.data.len()))
                        .ok_or_else(|| ServerError::Limit("multipart memory".into()))?;
                    mem_used = mem_used
                        .checked_add(part_mem)
                        .ok_or_else(|| ServerError::Limit("multipart memory".into()))?;
                    if mem_used > policy.memory_bytes.get() {
                        return Err(ServerError::Limit("multipart memory".into()));
                    }
                    parts.push(part);
                }
                Ok(parts)
            })
            .await
            .map_err(|e| map_server_error(&e))
        },
        on_error: core::convert::identity,
    }
}

fn push_len_prefixed(out: &mut Vec<u8>, bytes: &[u8]) -> Result<(), MandrillStatus> {
    let len = u32::try_from(bytes.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(bytes);
    Ok(())
}

fn pack_multipart_parts(parts: &[MultipartRecord]) -> Result<Vec<u8>, MandrillStatus> {
    let count = u32::try_from(parts.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    let mut out = Vec::with_capacity(4 + parts.len() * 32);
    out.extend_from_slice(&count.to_le_bytes());
    for part in parts {
        push_len_prefixed(&mut out, part.name.as_bytes())?;
        push_len_prefixed(&mut out, part.file_name.as_bytes())?;
        push_len_prefixed(&mut out, part.content_type.as_bytes())?;
        push_len_prefixed(&mut out, &part.data)?;
    }
    Ok(out)
}

/// Parse a `multipart/form-data` payload strictly via `effect_server::MultipartPolicy` and
/// `Request::with_multipart` executed through framed `MandrillRuntimeEnv::block_on_framed`,
/// packing all parts deterministically as
/// `[u32 count]([u32 name_len][name][u32 fname_len][fname][u32 ct_len][ct][u32 data_len][data])*`.
pub fn parse_multipart_packed(
    rt: &MandrillRuntimeInner,
    content_type: &str,
    body: &[u8],
    bounds: MultipartBounds,
) -> Result<Vec<u8>, MandrillStatus> {
    let policy = build_multipart_policy(bounds)?;
    let ct_hv = HeaderValue::from_str(content_type).map_err(|_| MandrillStatus::InvalidArg)?;
    if body.len() > policy.body.bytes() {
        return Err(MandrillStatus::MemoryUnderbudget);
    }
    let mut http_req = http::Request::new(Body::from(body.to_vec()));
    http_req.headers_mut().insert(CONTENT_TYPE, ct_hv);
    let cancel = rt
        .env
        .cancellation
        .try_clone()
        .map_err(map_memory_status)?;
    let req = Request::from_native(http_req, cancel).map_err(|_| MandrillStatus::InternalDefect)?;
    let eff: Effect<Vec<u8>, MandrillStatus, MandrillRuntimeEnv> = effect! {
        bind;
        program: collect_multipart_effect(req, policy),
        body: move |parts| effect_from_result! { once; result: pack_multipart_parts(&parts), },
    };
    let exit = rt.env.block_on_framed(&eff).map_err(map_memory_status)?;
    match exit {
        Exit::Success(packed) => Ok(packed),
        Exit::Fail(st) => Err(st),
        Exit::Interrupted => Err(MandrillStatus::Cancelled),
        Exit::Die(d) => Err(map_defect_status(&d)),
        Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
    }
}

// ===========================================================================
// Effect-Native Telemetry Composition Helpers (`OtelOpEnv` + Zero-Alloc Paths)
// ===========================================================================

/// Map an HTTP status code to a static low-cardinality class label (`"2xx"`..`"5xx"`).
#[must_use]
pub const fn http_status_class(status: u16) -> &'static str {
    match status {
        100..=199 => "1xx",
        200..=299 => "2xx",
        300..=399 => "3xx",
        400..=499 => "4xx",
        500..=599 => "5xx",
        _ => "other",
    }
}

/// Zero-overhead telemetry recipe constructor delegating directly to `MandrillRuntimeEnv::otel_frames`
/// (zero extra regional sub-allocations, zero `SyncWake`, automatic teardown before `seal()`).
pub struct OtelTelemetryFrames;

impl OtelTelemetryFrames {
    /// Obtain regional `EffectConstruction<OtelOpEnv, MandrillStatus>` from `env.otel_frames`.
    #[must_use]
    pub fn ensure_storage(
        env: &MandrillRuntimeEnv,
    ) -> Option<EffectConstruction<OtelOpEnv, MandrillStatus>> {
        let _backend = env.current_otel_backend()?;
        effect! {
            construction;
            pool: &env.otel_frames,
            on_capacity: map_memory_status,
        }
        .ok()
    }

    /// Record a counter Golden Signal ONCE via `MandrillRuntimeEnv::otel_record_metric_once`
    /// (zero `SyncWake`, zero `BTreeMap`).
    pub fn record_counter(
        env: &Arc<MandrillRuntimeEnv>,
        name: &'static str,
        value: u64,
        labels: &[(&'static str, &str)],
    ) {
        env.otel_record_metric_once(
            name,
            MetricKind::Counter,
            labels,
            MetricValue::Counter(value),
        );
    }
}
