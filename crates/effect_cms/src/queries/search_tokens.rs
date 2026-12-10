//! Search token normalization.
//!
//! Unicode Letter and `Decimal_Number` characters are kept, every other character becomes a separating space, the
//! kept characters are lowercased, duplicate tokens are dropped in first-seen order
//! and the result is capped at [`DEFAULT_MAX_SEARCH_TOKENS`] unless the caller
//! supplies a positive cap.
//!
//! One rune is lowercased with a simple single-character mapping (the first character
//! of Rust's full
//! lowercasing) so a token never becomes a different number of characters here.

/// The default token cap.
pub const DEFAULT_MAX_SEARCH_TOKENS: i64 = 12;

/// Configures token normalization.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct SearchTokenOptions {
    /// Token cap; a non-positive value uses [`DEFAULT_MAX_SEARCH_TOKENS`].
    pub max_tokens: i64,
}

/// Normalize a search query into unique tokens.
#[must_use]
pub fn search_tokens(query: impl AsRef<[u8]>) -> Vec<String> {
    search_tokens_with_options(query, &SearchTokenOptions::default())
}

/// Normalize a search query into unique tokens under the supplied options.
#[must_use]
pub fn search_tokens_with_options(
    query: impl AsRef<[u8]>,
    options: &SearchTokenOptions,
) -> Vec<String> {
    let trimmed = crate::validation::trim_unicode_whitespace(query.as_ref());
    if trimmed.is_empty() {
        return Vec::new();
    }
    let max_tokens = if options.max_tokens <= 0 {
        DEFAULT_MAX_SEARCH_TOKENS
    } else {
        options.max_tokens
    };
    let cap = usize::try_from(max_tokens).unwrap_or(usize::MAX);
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
            if is_search_character(character) {
                normalized.push(simple_lowercase(character));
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
        if tokens.len() >= cap {
            break;
        }
    }
    tokens
}

/// The single-character lowercase form of one character.
fn simple_lowercase(character: char) -> char {
    if character.is_ascii() {
        character.to_ascii_lowercase()
    } else {
        character.to_lowercase().next().unwrap_or(character)
    }
}

/// Test one Unicode scalar against the caller's letter-or-decimal-digit expression.
fn is_search_character(character: char) -> bool {
    static LETTER_OR_DIGIT: std::sync::LazyLock<Result<regex::Regex, regex::Error>> =
        std::sync::LazyLock::new(|| regex::Regex::new(r"^[\p{L}\p{Nd}]$"));
    if character.is_ascii() {
        return character.is_ascii_alphanumeric();
    }
    LETTER_OR_DIGIT
        .as_ref()
        .is_ok_and(|pattern| pattern.is_match(character.encode_utf8(&mut [0; 4])))
}
