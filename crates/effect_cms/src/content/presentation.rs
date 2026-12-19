//! Callout and call-to-action shortcode presentation (W18).
//!
//! The owner supplies the callout and call-to-action decision rules, the presentation
//! catalog and the three markup builders.
//!
//! # Details
//!
//! - a callout with no title and no body renders nothing (an empty fragment, not an
//!   empty block);
//! - a call-to-action with no title, body and href renders nothing; a call-to-action
//!   with content and a blank label renders with the label `Learn more`;
//! - the tone is trimmed and lowercased, and `success`, `warning`,
//!   `danger`/`destructive` (normalized to `danger`), and `info` set `data-tone`; every
//!   other tone sets `data-tone="default"`;
//! - a rendered callout or call-to-action fragment is block level with no cache key;
//! - the blank-title, blank-body and blank-href paragraphs and links are omitted
//!   exactly where they are omitted, and a link label falls back to the href
//!   when it is blank;
//! - every element emits unstyled semantic markup (`data-cms-part`, `data-tone`, and
//!   `<ui-button>` for CTA actions) with zero hardcoded utility classes.
//!
//! # Rendering boundary
//!
//! Every fragment is authored with `effect_html` (`html!` / `ui_sdk`) and returned as
//! [`SharedHtml`]. Interpolated values use `effect_html`'s escaping and URL sanitization,
//! so no value reaches the markup unescaped and no markup is assembled by concatenation.
//!
//! The owner injects its two resolve closures into
//! `NewPresentationShortcodeCatalog` so the catalog can call owner-private
//! functions. Rust keeps those functions private to this module, so the catalog is a
//! unit value and the closures are unnecessary; no policy moved.

use std::sync::Arc;

use effect::{Effect, effect_sync};
use effect_html::ui_sdk::UiLinkButton;
use effect_html::{SharedHtml, html};

use super::shortcode::{
    ContentRenderOptions, RenderedContentFragment, ShortcodeCatalog, ShortcodeResolver,
    ShortcodeToken, shortcode_arg_ref,
};

/// The presentation shortcode catalog: `callout` and `cta`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PresentationShortcodeCatalog;

/// Build the presentation shortcode catalog.
#[must_use]
pub const fn new_presentation_shortcode_catalog() -> PresentationShortcodeCatalog {
    PresentationShortcodeCatalog
}

impl<E, R> ShortcodeCatalog<E, R> for PresentationShortcodeCatalog
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    fn resolvers(&self) -> Vec<Arc<dyn ShortcodeResolver<E, R>>> {
        vec![Arc::new(CalloutResolver), Arc::new(CtaResolver)]
    }
}

/// The `callout` resolver.
struct CalloutResolver;

impl<E, R> ShortcodeResolver<E, R> for CalloutResolver
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    fn name(&self) -> String {
        "callout".to_owned()
    }

    fn resolve(
        &self,
        token: ShortcodeToken,
        _options: ContentRenderOptions,
    ) -> Effect<RenderedContentFragment, E, R> {
        effect_sync! { body: move || resolve_callout(&token), }
    }
}

/// The `cta` resolver.
struct CtaResolver;

impl<E, R> ShortcodeResolver<E, R> for CtaResolver
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    fn name(&self) -> String {
        "cta".to_owned()
    }

    fn resolve(
        &self,
        token: ShortcodeToken,
        _options: ContentRenderOptions,
    ) -> Effect<RenderedContentFragment, E, R> {
        effect_sync! { body: move || resolve_cta(&token), }
    }
}

/// Resolve one `callout` token.
fn resolve_callout(token: &ShortcodeToken) -> RenderedContentFragment {
    let body = shortcode_arg_ref(token, ["body", "text", "value"]);
    let title = shortcode_arg_ref(token, ["title", "heading"]);
    let tone = shortcode_arg_ref(token, ["tone", "variant"]);
    if title.is_empty() && body.is_empty() {
        return RenderedContentFragment::default();
    }
    RenderedContentFragment {
        html: render_callout_shortcode_html(tone, title, body),
        block: true,
        ..RenderedContentFragment::default()
    }
}

/// Resolve one `cta` token.
fn resolve_cta(token: &ShortcodeToken) -> RenderedContentFragment {
    let title = shortcode_arg_ref(token, ["title", "heading"]);
    let body = shortcode_arg_ref(token, ["body", "text", "description"]);
    let href = shortcode_arg_ref(token, ["href", "url", "link"]);
    let label = shortcode_arg_ref(token, ["label", "cta", "button"]);
    if title.is_empty() && body.is_empty() && href.is_empty() {
        return RenderedContentFragment::default();
    }
    let label = if label.is_empty() {
        "Learn more"
    } else {
        label
    };
    RenderedContentFragment {
        html: render_cta_shortcode_html(title, body, href, label),
        block: true,
        ..RenderedContentFragment::default()
    }
}

/// Render one shortcode link.
///
/// A blank label falls back to the href.
#[must_use]
pub fn render_shortcode_link_html(label: &str, href: &str) -> SharedHtml {
    let trimmed = label.trim();
    let resolved_label = if trimmed.is_empty() {
        href.to_owned()
    } else {
        trimmed.to_owned()
    };
    let href = href.to_owned();
    SharedHtml::from_node(html! {
        a data-cms-part="shortcode-link" href=(href) {
            (resolved_label)
        }
    })
}

/// Render one callout.
#[must_use]
pub fn render_callout_shortcode_html(tone: &str, title: &str, body: &str) -> SharedHtml {
    let resolved_tone = match tone.trim().to_ascii_lowercase().as_str() {
        "success" => "success",
        "warning" => "warning",
        "danger" | "destructive" => "danger",
        "info" => "info",
        _ => "default",
    };
    let title = title.trim().to_owned();
    let body = body.trim().to_owned();
    SharedHtml::from_node(html! {
        aside data-cms-part="callout" data-tone=(resolved_tone) {
            @if !title.is_empty() {
                p data-cms-part="callout-title" { (title) }
            }
            @if !body.is_empty() {
                p data-cms-part="callout-body" { (body) }
            }
        }
    })
}

/// Render one call to action.
///
/// The call-to-action link is emitted only when the href is not blank; the label and
/// href are trimmed before rendering.
#[must_use]
pub fn render_cta_shortcode_html(title: &str, body: &str, href: &str, label: &str) -> SharedHtml {
    let title = title.trim().to_owned();
    let body = body.trim().to_owned();
    let href = href.trim().to_owned();
    let label = label.trim().to_owned();
    SharedHtml::from_node(html! {
        section data-cms-part="cta" {
            @if !title.is_empty() {
                p data-cms-part="cta-title" { (title) }
            }
            @if !body.is_empty() {
                p data-cms-part="cta-body" { (body) }
            }
            @if !href.is_empty() {
                div data-cms-part="cta-actions" {
                    UiLinkButton href=(href.as_str()) data-cms-part="cta-link" {
                        (label)
                    }
                }
            }
        }
    })
}
