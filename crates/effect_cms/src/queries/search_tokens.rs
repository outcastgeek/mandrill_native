//! Search token normalization.
//!
//! Unicode alphabetic and numeric characters are kept, every other character becomes
//! a separating space, the kept characters are lowercased, and duplicate tokens are
//! dropped in first-seen order. When a caller configures [`SearchTokenOptions::max_tokens`],
//! exceeding that limit returns [`SearchTokenLimitError`] instead of truncating silently.
//!
//! One rune is lowercased with a simple single-character mapping (the first character
//! of Rust's full lowercasing) so a token never becomes a different number of characters here.

use std::fmt;
use std::num::NonZeroUsize;

/// Typed error returned when normalized unique search tokens exceed a caller-configured cap.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct SearchTokenLimitError {
    /// Observed unique token count that exceeded the limit.
    pub observed: usize,
    /// Caller-configured maximum unique token count.
    pub limit: NonZeroUsize,
}

impl fmt::Display for SearchTokenLimitError {
    /// Render a concise diagnostic describing the violated token limit.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            formatter,
            "search token count {} exceeds configured limit {}",
            self.observed, self.limit
        )
    }
}

impl std::error::Error for SearchTokenLimitError {}

/// Configures token normalization.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct SearchTokenOptions {
    /// Optional caller-configured token limit; `None` imposes no token cap.
    pub max_tokens: Option<NonZeroUsize>,
}

/// Normalize a search query into unique tokens with no hidden token cap.
#[must_use]
pub fn search_tokens(query: impl AsRef<[u8]>) -> Vec<String> {
    normalize_search_tokens(query.as_ref())
}

/// Normalize a search query into unique tokens under the supplied caller options.
///
/// # Errors
/// Returns [`SearchTokenLimitError`] when `options.max_tokens` is set and the query
/// yields more unique tokens than allowed.
pub fn search_tokens_with_options(
    query: impl AsRef<[u8]>,
    options: &SearchTokenOptions,
) -> Result<Vec<String>, SearchTokenLimitError> {
    let tokens = normalize_search_tokens(query.as_ref());
    if let Some(limit) = options.max_tokens
        && tokens.len() > limit.get()
    {
        return Err(SearchTokenLimitError {
            observed: tokens.len(),
            limit,
        });
    }
    Ok(tokens)
}

/// Normalize raw query bytes into unique lowercased search tokens in first-seen order.
fn normalize_search_tokens(raw: &[u8]) -> Vec<String> {
    let trimmed = crate::validation::trim_unicode_whitespace(raw);
    if trimmed.is_empty() {
        return Vec::new();
    }
    let mut normalized = String::with_capacity(trimmed.len());
    if trimmed.is_ascii() {
        for &byte in trimmed {
            if byte.is_ascii_alphanumeric() {
                normalized.push(char::from(byte.to_ascii_lowercase()));
            } else {
                normalized.push(' ');
            }
        }
    } else {
        let query: std::borrow::Cow<'_, str> = std::str::from_utf8(trimmed).map_or_else(
            |_| std::borrow::Cow::Owned(crate::byte_text::encoding_text(trimmed)),
            std::borrow::Cow::Borrowed,
        );
        for character in query.chars() {
            if character.is_alphanumeric() {
                push_simple_lowercase(&mut normalized, character);
            } else {
                normalized.push(' ');
            }
        }
    }
    let mut seen: std::collections::BTreeSet<&str> = std::collections::BTreeSet::new();
    let mut tokens: Vec<String> = Vec::new();
    for token in normalized.split(' ') {
        if token.is_empty() || !seen.insert(token) {
            continue;
        }
        tokens.push(token.to_owned());
    }
    tokens
}

/// Append the single-character lowercase form of one character.
fn push_simple_lowercase(output: &mut String, character: char) {
    if character.is_ascii() {
        output.push(character.to_ascii_lowercase());
    } else {
        for lower in character.to_lowercase().take(1) {
            output.push(lower);
        }
    }
}
