//! Compile-time `HTML5` / `SVG` / `Datastar` tag and attribute identifier validation
//! backed directly by `effect_html::security`.

use effect_html::security::{is_valid_html_attr, is_valid_html_tag, is_void_tag};

/// HTML identifier kind selector: `HTML5` / `SVG` / Custom-Element tag name (`0`).
pub const COMPTIME_HTML_IDENT_TAG: u32 = 0;
/// HTML identifier kind selector: `HTML5` / `SVG` / `Datastar` attribute name (`1`).
pub const COMPTIME_HTML_IDENT_ATTR: u32 = 1;

/// Return whether `name` starts with an ASCII case-insensitive `"on"` prefix (inline DOM event handler).
#[must_use]
fn is_inline_event_handler_attr(name: &str) -> bool {
    name.as_bytes()
        .get(..2)
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case(b"on"))
}

/// Validate an HTML tag (`kind == 0`) or attribute (`kind == 1`) identifier using
/// `effect_html::security` rules.
///
/// Returns `Ok(true)` if `kind == 0` and `ident` is one of the 14 `HTML5` void elements
/// (`area`, `base`, `br`, `col`, `embed`, `hr`, `img`, `input`, `link`, `meta`, `param`,
/// `source`, `track`, `wbr`), and `Ok(false)` otherwise.
///
/// # Errors
/// Returns a descriptive diagnostic when `kind` is unknown, `ident` fails `effect_html`
/// tag/attribute syntax rules, or an attribute uses a forbidden inline `on*` event handler.
pub fn validate_html_ident(kind: u32, ident: &str) -> Result<bool, String> {
    match kind {
        COMPTIME_HTML_IDENT_TAG => {
            if !is_valid_html_tag(ident) {
                return Err(format!(
                    "invalid HTML tag name '{ident}': must match ^[A-Za-z][A-Za-z0-9-]*$"
                ));
            }
            Ok(is_void_tag(ident))
        }
        COMPTIME_HTML_IDENT_ATTR => {
            if !is_valid_html_attr(ident) || ident.chars().any(char::is_control) {
                return Err(format!(
                    "invalid HTML attribute name '{ident}': must be non-empty and exclude whitespace, quotes, '=', '/', '<', '>', and control characters"
                ));
            }
            if is_inline_event_handler_attr(ident) {
                return Err(format!(
                    "forbidden inline event handler attribute '{ident}': inline on* handlers are prohibited; use Datastar data-on:* instead"
                ));
            }
            Ok(false)
        }
        other => Err(format!(
            "unknown HTML identifier kind {other} (expected 0=tag, 1=attr)"
        )),
    }
}
