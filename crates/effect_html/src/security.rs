//! HTML5 / SVG / Datastar syntax validators, entity escaping, URL sanitization, and breakout guards.
//!
//! Every validator is pure, allocation-free, and uses bounds-checked slice iteration
//! (zero panicking indexing).

/// Maximum ASCII byte length among blocked URL schemes (`"javascript"` = 10, `"vbscript"` = 8, `"data"` = 4).
const MAX_BLOCKED_SCHEME_LEN: usize = 10;

/// Return the HTML entity for an escaped ASCII character in text/attribute contexts, if any.
#[must_use]
#[inline]
pub const fn html_entity(byte: u8) -> Option<&'static [u8]> {
    match byte {
        b'&' => Some(b"&amp;"),
        b'<' => Some(b"&lt;"),
        b'>' => Some(b"&gt;"),
        b'"' => Some(b"&quot;"),
        b'\'' => Some(b"&#39;"),
        _ => None,
    }
}

/// ASCII case-insensitive equality for two byte slices.
#[must_use]
#[inline]
pub const fn eq_ascii_ci_bytes(mut lhs: &[u8], mut rhs: &[u8]) -> bool {
    if lhs.len() != rhs.len() {
        return false;
    }
    while let ([a, lhs_rest @ ..], [b, rhs_rest @ ..]) = (lhs, rhs) {
        if !a.eq_ignore_ascii_case(b) {
            return false;
        }
        lhs = lhs_rest;
        rhs = rhs_rest;
    }
    true
}

/// ASCII case-insensitive equality for two string slices.
#[must_use]
#[inline]
pub const fn eq_ascii_ci(lhs: &str, rhs: &str) -> bool {
    eq_ascii_ci_bytes(lhs.as_bytes(), rhs.as_bytes())
}

/// Validate an HTML5 / SVG / Custom-Element tag name (`^[A-Za-z][A-Za-z0-9-]*$`).
#[must_use]
pub const fn is_valid_html_tag_bytes(bytes: &[u8]) -> bool {
    let [first, mut_rest @ ..] = bytes else {
        return false;
    };
    let mut rest = mut_rest;
    if !first.is_ascii_alphabetic() {
        return false;
    }
    while let [b, tail @ ..] = rest {
        if !(b.is_ascii_alphanumeric() || *b == b'-') {
            return false;
        }
        rest = tail;
    }
    true
}

/// Validate an HTML5 / SVG / Custom-Element tag name (`^[A-Za-z][A-Za-z0-9-]*$`).
#[must_use]
pub const fn is_valid_html_tag(name: &str) -> bool {
    is_valid_html_tag_bytes(name.as_bytes())
}

/// Validate an HTML / SVG / Datastar attribute name.
///
/// Permits Datastar colons (`:`) and double-underscore modifiers (`__`) such as
/// `data-on:keydown__window`, `data-class:active`, `data-attr:aria-expanded`,
/// while rejecting empty names, ASCII controls/spaces (`<= 0x20`, `0x7F`), and
/// HTML attribute/tag delimiters (`'`, `"`, `<`, `>`, `/`, `=`).
#[must_use]
pub const fn is_valid_html_attr_bytes(mut bytes: &[u8]) -> bool {
    if bytes.is_empty() {
        return false;
    }
    while let [b, tail @ ..] = bytes {
        let b = *b;
        if b <= 0x20 || b == 0x7F || matches!(b, b'\'' | b'"' | b'<' | b'>' | b'/' | b'=') {
            return false;
        }
        bytes = tail;
    }
    true
}

/// Validate an HTML / SVG / Datastar attribute name.
#[must_use]
pub const fn is_valid_html_attr(name: &str) -> bool {
    is_valid_html_attr_bytes(name.as_bytes())
}

/// HTML5 void element predicate (ASCII case-insensitive).
#[must_use]
pub const fn is_void_tag(name: &str) -> bool {
    eq_ascii_ci(name, "area")
        || eq_ascii_ci(name, "base")
        || eq_ascii_ci(name, "br")
        || eq_ascii_ci(name, "col")
        || eq_ascii_ci(name, "embed")
        || eq_ascii_ci(name, "hr")
        || eq_ascii_ci(name, "img")
        || eq_ascii_ci(name, "input")
        || eq_ascii_ci(name, "link")
        || eq_ascii_ci(name, "meta")
        || eq_ascii_ci(name, "param")
        || eq_ascii_ci(name, "source")
        || eq_ascii_ci(name, "track")
        || eq_ascii_ci(name, "wbr")
}

/// HTML5 raw-text / escapable-raw-text element predicate (`script`, `style`, `title`, `textarea`).
#[must_use]
pub const fn is_raw_text_tag(name: &str) -> bool {
    eq_ascii_ci(name, "script")
        || eq_ascii_ci(name, "style")
        || eq_ascii_ci(name, "title")
        || eq_ascii_ci(name, "textarea")
}

/// Check whether a URL is free of ASCII control characters, `javascript:`, `vbscript:`, and unsafe `data:` schemes.
///
/// Rejects ASCII control characters (`0x00..=0x1F`, `0x7F`, including `\0`, `\t`, `\r`, `\n`)
/// unconditionally anywhere in the URL, closing both control-character scheme obfuscation
/// (`java\tscript:`) and control/CRLF injection attacks. Ignores leading / pre-colon ASCII
/// spaces (`0x20`) before inspecting the scheme case-insensitively. Allows ONLY the exact inert
/// empty favicon placeholder `data:,` while blocking all executable `data:` payloads.
#[must_use]
pub fn is_safe_url_bytes(raw: &[u8]) -> bool {
    if raw.iter().any(|&b| b <= 0x1F || b == 0x7F) {
        return false;
    }
    let mut scheme = [0_u8; MAX_BLOCKED_SCHEME_LEN];
    let mut slen = 0usize;
    let mut started = false;
    let mut colon_index = None;
    let mut saw_space_after_scheme = false;

    for (idx, &byte) in raw.iter().enumerate() {
        if !started {
            if byte == b' ' {
                continue;
            }
            started = true;
        }
        if byte == b':' {
            colon_index = Some(idx);
            break;
        }
        if byte == b' ' {
            saw_space_after_scheme = true;
            continue;
        }
        if saw_space_after_scheme {
            // Non-space character after space before ':' means not a valid scheme prefix.
            return true;
        }
        let lower = byte.to_ascii_lowercase();
        let valid_char = lower.is_ascii_alphabetic()
            || (slen > 0 && (lower.is_ascii_digit() || matches!(lower, b'+' | b'-' | b'.')));
        if !valid_char {
            return true;
        }
        let Some(slot) = scheme.get_mut(slen) else {
            return true;
        };
        *slot = lower;
        slen += 1;
    }

    let Some(colon_pos) = colon_index else {
        return true;
    };
    let Some(scheme_slice) = scheme.get(..slen) else {
        return false;
    };
    if eq_ascii_ci_bytes(scheme_slice, b"javascript")
        || eq_ascii_ci_bytes(scheme_slice, b"vbscript")
    {
        return false;
    }
    if eq_ascii_ci_bytes(scheme_slice, b"data") {
        // Permit only the exact inert empty placeholder `data:,` (e.g. empty favicon).
        let rest = raw.get(colon_pos + 1..).unwrap_or_default();
        return rest == b",";
    }
    true
}

/// Check whether a URL string is safe for HTML `href`/`src`/`action`/`formaction` attributes.
#[must_use]
pub fn is_safe_url(url: &str) -> bool {
    is_safe_url_bytes(url.as_bytes())
}

/// Detect HTML5 raw-text closing-tag breakout (`</tag_name` followed by whitespace, `/`, `>`, or EOF)
/// case-insensitively, as well as `<!--` inside `<script>` bodies.
#[must_use]
pub fn contains_raw_text_breakout(tag_name: &str, body: &[u8]) -> bool {
    let tag_bytes = tag_name.as_bytes();
    let check_html_comment = eq_ascii_ci(tag_name, "script");
    let mut i = 0usize;
    while let Some(&b) = body.get(i) {
        if b == b'<' {
            if body.get(i + 1) == Some(&b'/') {
                let name_start = i + 2;
                let name_end = name_start.saturating_add(tag_bytes.len());
                if let Some(candidate) = body.get(name_start..name_end)
                    && eq_ascii_ci_bytes(candidate, tag_bytes)
                {
                    let next = body.get(name_end).copied();
                    let is_boundary = next.is_none_or(|c| {
                        matches!(c, b' ' | b'\t' | b'\n' | b'\r' | 0x0C | b'/' | b'>')
                    });
                    if is_boundary {
                        return true;
                    }
                }
            }
            if check_html_comment && body.get(i..i + 4) == Some(b"<!--") {
                return true;
            }
        }
        i += 1;
    }
    false
}

/// Detect HTML5 comment breakout sequences (`<!--`, `-->`, `--!>`, leading `>`/`->`, trailing `<!-`).
#[must_use]
pub fn contains_comment_breakout(body: &[u8]) -> bool {
    if body.starts_with(b">") || body.starts_with(b"->") || body.ends_with(b"<!-") {
        return true;
    }
    for (idx, _) in body.iter().enumerate() {
        if body.get(idx..idx + 3) == Some(b"-->")
            || body.get(idx..idx + 4) == Some(b"--!>")
            || body.get(idx..idx + 4) == Some(b"<!--")
        {
            return true;
        }
    }
    false
}

/// Validate a single-line SSE control header field (rejects interior NUL, CR, LF).
#[must_use]
pub fn is_valid_sse_single_line(bytes: &[u8]) -> bool {
    !bytes.iter().any(|&b| matches!(b, 0 | b'\r' | b'\n'))
}
