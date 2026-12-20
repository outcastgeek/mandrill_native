//! Compile-time route pattern prefix joining, validation, capture extraction, and
//! canonical conflict signature normalization matching `crates/mandrill_runtime/src/http.rs`
//! (`compile_route_pattern`) and `effect_server::Route::validate_literal`.

use effect_server::Route;
use std::collections::BTreeSet;

/// Flag bit 0 on `*out_flags`: route pattern ends with a wildcard / traverse segment (`*name` or `{*name}`).
pub const COMPTIME_ROUTE_FLAG_WILDCARD: u32 = 1 << 0;

/// Parsed, validated route pattern metadata ready for C-ABI output.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedRoutePattern {
    /// Canonical conflict-detection signature (`{param}` -> `{}`, `*rest` / `{*rest}` -> `{*}`).
    pub signature: String,
    /// Ordered capture parameter names separated by `'\n'` (`0x0A`), with no trailing newline.
    pub params_newline_separated: String,
    /// Bitmask of `COMPTIME_ROUTE_FLAG_*` flags.
    pub flags: u32,
}

/// Validate a capture identifier (`[A-Za-z0-9_]+`), matching `crates/mandrill_runtime/src/http.rs`.
#[must_use]
fn is_valid_capture_name(name: &str) -> bool {
    !name.is_empty()
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
}

/// Validate that a literal route segment contains no ASCII whitespace, control characters,
/// backslashes, or capture/query/fragment delimiters, delegating to `effect_server::Route::validate_literal`.
fn validate_literal_segment(seg: &str) -> Result<(), String> {
    if seg.contains('{') {
        return Err(format!(
            "unclosed '{{' or malformed capture in route pattern segment '{seg}'"
        ));
    }
    if seg.contains('}') {
        return Err(format!(
            "unexpected '}}' in route pattern segment '{seg}'"
        ));
    }
    if seg.contains('*') {
        return Err(format!(
            "misplaced '*' in literal route pattern segment '{seg}'"
        ));
    }
    if seg
        .bytes()
        .any(|b| b <= 0x20 || b == 0x7F || b == b'\\')
    {
        return Err(format!(
            "invalid character (whitespace, control, or backslash) in route literal segment '{seg}'"
        ));
    }
    let literal_path = format!("/{seg}");
    Route::validate_literal(&literal_path)
        .map_err(|_| format!("invalid literal route pattern segment '{seg}'"))
}

/// Join `prefix` and `pattern` cleanly without silently collapsing interior empty segments.
fn join_prefix_and_pattern(prefix: &str, pattern: &str) -> Result<String, String> {
    if pattern.is_empty() {
        return Err(String::from("route pattern must not be empty"));
    }
    if !prefix.is_empty() && !prefix.starts_with('/') {
        return Err(format!(
            "route prefix '{prefix}' must start with '/' when non-empty"
        ));
    }
    if !pattern.starts_with('/') {
        return Err(format!("route pattern '{pattern}' must start with '/'"));
    }
    if prefix.contains(['?', '#', '\0']) || pattern.contains(['?', '#', '\0']) {
        return Err(String::from(
            "route prefix and pattern must not contain '?', '#', or NUL",
        ));
    }

    let clean_prefix = if prefix == "/" {
        ""
    } else {
        prefix.strip_suffix('/').unwrap_or(prefix)
    };

    if clean_prefix.is_empty() {
        Ok(pattern.to_owned())
    } else if pattern == "/" {
        Ok(clean_prefix.to_owned())
    } else {
        Ok(format!("{clean_prefix}{pattern}"))
    }
}

/// Join `prefix` + `pattern`, validate strictly against `compile_route_pattern` rules,
/// and return the canonical signature, newline-separated capture parameter names, and flags.
///
/// # Errors
/// Returns a descriptive diagnostic when the joined pattern is empty, missing leading `'/'`,
/// contains empty segments, unclosed `'{'`, stray `'}'`, empty `'{}'`, invalid or duplicate
/// capture names, non-terminal wildcards, `'?'`/`'#'`/`'\0'`, or invalid literal characters.
pub fn parse_route_pattern(prefix: &str, pattern: &str) -> Result<ParsedRoutePattern, String> {
    let full_pattern = join_prefix_and_pattern(prefix, pattern)?;

    if full_pattern == "/" {
        return Ok(ParsedRoutePattern {
            signature: String::from("/"),
            params_newline_separated: String::new(),
            flags: 0,
        });
    }

    let Some(without_root) = full_pattern.strip_prefix('/') else {
        return Err(format!(
            "route pattern '{full_pattern}' must start with '/'"
        ));
    };

    let raw_segments: Vec<&str> = without_root.split('/').collect();
    let mut seen_captures = BTreeSet::new();
    let mut params: Vec<&str> = Vec::new();
    let mut signature = String::with_capacity(full_pattern.len());
    let mut flags = 0_u32;

    for (idx, &seg) in raw_segments.iter().enumerate() {
        let is_last = idx + 1 == raw_segments.len();
        if seg.is_empty() {
            return Err(format!(
                "route pattern '{full_pattern}' contains empty path segment (double or trailing slash)"
            ));
        }

        signature.push('/');

        if let Some(wild_name) = seg.strip_prefix('*') {
            validate_wildcard_capture(
                &full_pattern,
                wild_name,
                is_last,
                &mut seen_captures,
                &mut params,
                &mut signature,
                &mut flags,
            )?;
        } else if let Some(inner) = seg.strip_prefix('{').and_then(|s| s.strip_suffix('}')) {
            if let Some(wild_name) = inner.strip_prefix('*') {
                validate_wildcard_capture(
                    &full_pattern,
                    wild_name,
                    is_last,
                    &mut seen_captures,
                    &mut params,
                    &mut signature,
                    &mut flags,
                )?;
            } else {
                if inner.is_empty() {
                    return Err(format!(
                        "empty capture parameter '{{}}' in route pattern '{full_pattern}'"
                    ));
                }
                if !is_valid_capture_name(inner) {
                    return Err(format!(
                        "invalid capture parameter name '{inner}' in route pattern '{full_pattern}' (must match [A-Za-z0-9_]+)"
                    ));
                }
                if !seen_captures.insert(inner) {
                    return Err(format!(
                        "duplicate capture parameter '{inner}' in route pattern '{full_pattern}'"
                    ));
                }
                params.push(inner);
                signature.push_str("{}");
            }
        } else {
            validate_literal_segment(seg)?;
            signature.push_str(seg);
        }
    }

    Ok(ParsedRoutePattern {
        signature,
        params_newline_separated: params.join("\n"),
        flags,
    })
}

/// Validate a terminal `*name` or `{*name}` wildcard segment and record capture + flag state.
fn validate_wildcard_capture<'a>(
    full_pattern: &str,
    wild_name: &'a str,
    is_last: bool,
    seen_captures: &mut BTreeSet<&'a str>,
    params: &mut Vec<&'a str>,
    signature: &mut String,
    flags: &mut u32,
) -> Result<(), String> {
    if !is_last {
        return Err(format!(
            "non-terminal wildcard segment '*{wild_name}' in route pattern '{full_pattern}': wildcard must be the final segment"
        ));
    }
    if wild_name.is_empty() {
        return Err(format!(
            "empty wildcard capture name in route pattern '{full_pattern}' (must match [A-Za-z0-9_]+)"
        ));
    }
    if !is_valid_capture_name(wild_name) {
        return Err(format!(
            "invalid wildcard capture name '{wild_name}' in route pattern '{full_pattern}' (must match [A-Za-z0-9_]+)"
        ));
    }
    if !seen_captures.insert(wild_name) {
        return Err(format!(
            "duplicate capture parameter '{wild_name}' in route pattern '{full_pattern}'"
        ));
    }
    params.push(wild_name);
    signature.push_str("{*}");
    *flags |= COMPTIME_ROUTE_FLAG_WILDCARD;
    Ok(())
}
