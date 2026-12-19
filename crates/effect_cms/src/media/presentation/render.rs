//! Source media templates rendered through `effect_html` and unstyled `@ui-sdk/web` components.

use super::{js_string, media_translate};
use crate::localization::TranslateKeyFunc;
use effect_html::ui_sdk::UiButton;
use effect_html::{SharedHtml, html};
use effect_server::Request;
use std::collections::BTreeMap;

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

/// Borrow a trimmed slice when non-empty.
pub(super) fn non_empty(value: &str) -> Option<&str> {
    let trimmed = value.trim();
    (!trimmed.is_empty()).then_some(trimmed)
}

/// Collect borrowed attribute pairs into an owned ordered map.
pub(super) fn attrs(values: &[(&str, &str)]) -> BTreeMap<String, String> {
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

/// Render an unstyled `@ui-sdk/web` `<ui-button>` with semantic `data-variant` and pass-through attributes.
pub(super) fn media_button(
    label: SharedHtml,
    kind: &'static str,
    variant: &'static str,
    class: &str,
    mut attributes: BTreeMap<String, String>,
    disabled: bool,
) -> SharedHtml {
    let class = class.trim().to_owned();
    let form = attributes.remove("form");
    let name = attributes.remove("name");
    let value = attributes.remove("value");
    SharedHtml::from_node(html! {
        @let class_opt = non_empty(&class);
        UiButton
            button-type=(kind)
            disabled[disabled]
            name=[name]
            value=[value]
            form=[form]
            data-cms-part="media-button"
            data-variant=(variant)
            class=[class_opt]
            ..attributes
        {
            (label)
        }
    })
}

/// Render one hidden input with escaped name and value.
pub(super) fn hidden(name: &str, value: &str) -> SharedHtml {
    let name = name.to_owned();
    let value = value.to_owned();
    SharedHtml::from_node(html! { input type="hidden" name=(name) value=(value); })
}

/// Render a GET form using the same URL for native and Datastar submission.
pub(super) fn get_form(url: &str, part: &str, id: &str, children: SharedHtml) -> SharedHtml {
    let url = url.trim().to_owned();
    let part = part.to_owned();
    let id = id.trim().to_owned();
    let submit_action =
        (!url.is_empty()).then(|| format!("@get('{}', {{contentType: 'form'}})", js_string(&url)));
    SharedHtml::from_node(html! {
        @let action_opt = non_empty(&url);
        @let id_opt = non_empty(&id);
        @let submit_opt = submit_action.as_deref();
        form
            action=[action_opt]
            method="GET"
            id=[id_opt]
            data-cms-part=(part)
            data-on:submit=[submit_opt]
        {
            (children)
        }
    })
}

/// Render a CSRF-protected POST form using the same URL for native and Datastar submission.
pub(super) fn post_form(
    url: &str,
    part: &str,
    id: &str,
    token: &str,
    field: &str,
    extra_attrs: BTreeMap<String, String>,
    children: SharedHtml,
) -> SharedHtml {
    let url = url.trim().to_owned();
    let part = part.to_owned();
    let id = id.trim().to_owned();
    let token = token.to_owned();
    let field = field.to_owned();
    let submit_action =
        (!url.is_empty()).then(|| format!("@post('{}', {{contentType: 'form'}})", js_string(&url)));
    SharedHtml::from_node(html! {
        @let action_opt = non_empty(&url);
        @let id_opt = non_empty(&id);
        @let submit_opt = submit_action.as_deref();
        form
            action=[action_opt]
            method="POST"
            id=[id_opt]
            data-cms-part=(part)
            data-on:submit=[submit_opt]
            ..extra_attrs
        {
            @if !token.is_empty() && !field.is_empty() {
                input type="hidden" name=(field) value=(token);
            }
            (children)
        }
    })
}
