//! Source media templates rendered through Maud and the shared component library.
use super::media_translate;
use crate::localization::TranslateKeyFunc;
use effect_server::Request;
use maud::{Markup, html};
use web_components::components::shared;
use web_components::components::unstyled::{button, form};

/// Borrowed translation callback accepting ordered string arguments.
type MediaTranslateArgs<'a> = dyn Fn(&str, &[String]) -> String + Send + Sync + 'a;

/// Request-scoped localization shared by the media templates.
#[derive(Clone, Copy, Default)]
pub struct MediaRenderContext<'a> {
    /// Optional native request supplying request-aware localization context.
    pub request: Option<&'a Request>,
    /// Optional translation lookup used when a request exists.
    pub translate: Option<&'a TranslateKeyFunc<Request>>,
    /// Optional borrowed translator for ordered string substitutions.
    pub translate_args: Option<&'a MediaTranslateArgs<'a>>,
}
impl MediaRenderContext<'_> {
    #[must_use]
    /// Translate with arguments when configured, otherwise use the context's key lookup.
    pub fn t_args(self, key: &str, args: &[String]) -> String {
        self.translate_args
            .map_or_else(|| self.t(key), |t| t(key, args))
    }
    #[must_use]
    /// Translate with the retained request when present, otherwise return the key unchanged.
    pub fn t(self, key: &str) -> String {
        self.request.map_or_else(
            || key.to_owned(),
            |r| media_translate(self.translate, r, key),
        )
    }
}
/// Collect borrowed attribute pairs into an owned ordered map.
pub(super) fn attrs(values: &[(&str, &str)]) -> std::collections::BTreeMap<String, String> {
    values
        .iter()
        .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
        .collect()
}
/// Return the first nonblank trimmed candidate or empty text.
pub(super) fn first<'a>(values: &[&'a str]) -> &'a str {
    values
        .iter()
        .map(|v| v.trim())
        .find(|v| !v.is_empty())
        .map_or("", |value| value)
}
/// Convert byte-preserving input into display text with malformed-byte replacement.
pub(super) fn text(value: impl AsRef<[u8]>) -> String {
    crate::byte_text::encoding_text(value.as_ref())
}
/// Render the shared compact button with owned attributes and supplied disabled state.
pub(super) fn media_button(
    label: Markup,
    kind: &'static str,
    variant: &'static str,
    class: &str,
    attributes: std::collections::BTreeMap<String, String>,
    disabled: bool,
) -> Markup {
    button::Button(
        &button::ButtonProps {
            button_type: kind,
            variant,
            size: shared::SIZE_SM,
            class: class.into(),
            attributes,
            disabled,
            ..Default::default()
        },
        label,
    )
}
/// Render the shared compact button with streaming Maud attribute values.
pub(super) fn media_button_with_attributes(
    label: Markup,
    kind: &'static str,
    variant: &'static str,
    class: &str,
    attributes: &[(&str, &dyn maud::Render)],
    disabled: bool,
) -> Markup {
    button::ButtonWithAttributes(
        &button::ButtonProps {
            button_type: kind,
            variant,
            size: shared::SIZE_SM,
            class: class.into(),
            disabled,
            ..Default::default()
        },
        attributes,
        label,
    )
}
/// Render a Datastar GET form with a streaming element ID.
pub(super) fn get_form_with_id(
    url: &str,
    class: &str,
    id: &dyn maud::Render,
    children: Markup,
) -> Markup {
    form::FormWithAttributes(
        &form::FormProps {
            action: url.into(),
            method: "GET".into(),
            datastar_get: url.into(),
            class: class.into(),
            ..Default::default()
        },
        &[("id", id)],
        children,
    )
}
/// Render one hidden input with Maud-escaped name and value.
pub(super) fn hidden(name: &str, value: &str) -> Markup {
    html! { input type="hidden" name=(name) value=(value); }
}
/// Render a GET form using the same URL for native and Datastar submission.
pub(super) fn get_form(url: &str, class: &str, id: &str, children: Markup) -> Markup {
    form::Form(
        &form::FormProps {
            action: url.into(),
            method: "GET".into(),
            datastar_get: url.into(),
            class: class.into(),
            attributes: attrs(&[("id", id)]),
            ..Default::default()
        },
        children,
    )
}
/// Render a CSRF-protected POST form using the same URL for native and Datastar submission.
pub(super) fn post_form(
    url: &str,
    class: &str,
    id: &str,
    token: &str,
    field: &str,
    children: Markup,
) -> Markup {
    form::FormWithCSRF(
        &form::FormProps {
            action: url.into(),
            method: "POST".into(),
            datastar_post: url.into(),
            class: class.into(),
            attributes: attrs(&[("id", id)]),
            ..Default::default()
        },
        token,
        field,
        children,
    )
}
