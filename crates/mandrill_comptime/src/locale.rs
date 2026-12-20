//! Compile-time RFC 5646 / `BCP-47` language tag validation and canonical casing
//! backed directly by `effect_server_web::localization::CultureId` and RFC 5646 §2.1.1.

use effect_server_web::localization::CultureId;

/// Validate and canonicalize an RFC 5646 / `BCP-47` language tag.
///
/// Accepts `'-'` or `'_'` subtag separators, validates full RFC 5646 subtag syntax through
/// `effect_server_web::localization::CultureId`, and formats canonical RFC 5646 §2.1.1 casing
/// (for example: `en-US`, `fr-FR`, `zh-Hant-TW`, `es-419`, `de-DE-u-co-phonebk`).
///
/// # Errors
/// Returns a descriptive diagnostic if `raw` is empty, contains invalid characters or empty
/// subtags, or violates RFC 5646 subtag grammar.
pub fn canonicalize_bcp47(raw: &str) -> Result<String, String> {
    if raw.is_empty() {
        return Err(String::from("BCP-47 language tag must not be empty"));
    }
    if !raw
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(format!(
            "invalid BCP-47 language tag '{raw}': only ASCII letters, digits, '-', and '_' are permitted"
        ));
    }

    let hyphenated = raw.replace('_', "-");
    let culture = CultureId::new(&hyphenated).map_err(|_| {
        format!("invalid RFC 5646 / BCP-47 language tag '{raw}'")
    })?;

    // RFC 5646 §2.1.1 formatting convention over the validated lowercase tag:
    // All subtags are lowercase except 2-letter (region -> UPPERCASE) and 4-letter
    // alphabetic (script -> Titlecase) subtags that neither appear at index 0 nor
    // occur after any 1-character singleton (`x`, `u`, `t`, etc.).
    let mut out = String::with_capacity(culture.as_str().len());
    let mut after_singleton = false;

    for (idx, subtag) in culture.as_str().split('-').enumerate() {
        if idx > 0 {
            out.push('-');
        }
        if idx == 0 {
            out.push_str(subtag);
            if subtag.len() == 1 {
                after_singleton = true;
            }
        } else if after_singleton {
            out.push_str(subtag);
        } else if subtag.len() == 1 {
            after_singleton = true;
            out.push_str(subtag);
        } else if subtag.len() == 2 && subtag.bytes().all(|b| b.is_ascii_alphabetic()) {
            for byte in subtag.bytes() {
                out.push(char::from(byte.to_ascii_uppercase()));
            }
        } else if subtag.len() == 4 && subtag.bytes().all(|b| b.is_ascii_alphabetic()) {
            let mut bytes = subtag.bytes();
            if let Some(first) = bytes.next() {
                out.push(char::from(first.to_ascii_uppercase()));
            }
            for rest in bytes {
                out.push(char::from(rest));
            }
        } else {
            out.push_str(subtag);
        }
    }

    Ok(out)
}
