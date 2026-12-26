//! Stateless HTTP/URL/Cookie/Accept/Authority helpers standing strictly on `crates/effect_server`.

use crate::abi::MandrillStatus;
use effect_server::native::http::header::{ACCEPT, COOKIE};
use effect_server::native::http::uri::{Authority, Scheme, Uri};
use effect_server::native::http::{self, HeaderMap, HeaderValue};
use effect_server::{
    Field, FieldBounds, FieldSource, Request, Scalar, TextUnit, decode_url_encoded_pairs,
    media_parts, route, select_representation_from_headers,
};
use std::fmt::Write as _;
use std::str::FromStr;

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
        length: std::num::NonZeroUsize::new(header_val.len().max(1))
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
    Ok(format!("{name}={}", val.trim()))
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
        let combined = format!("{ty}/{sub}");
        let hv = HeaderValue::from_str(&combined).map_err(|_| MandrillStatus::InvalidArg)?;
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
