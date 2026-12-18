//! Zero-allocation inline accessible UI components (`TextField`, `Dialog`, `Disclosure`,
//! `Tabs`, `Tab`, `TabPanel`) callable directly inside `html! { ... }`.
//!
//! Built with `#[html_component]` + non-generic `HtmlAttrs<'_>` / `HtmlRef<'_>` so every
//! component compiles **once**, allocates **zero heap bytes** (even for paired `aria-labelledby` /
//! `aria-describedby` IDs via [`crate::attrs::ConcatAttr`]), and deterministically merges caller
//! `class`, `style`, and Datastar `data-on:*` handlers.

use crate::attrs::{
    ConcatAttr, ExcludeDatastarEventAttr, HtmlAttrs, RemapDatastarEventAttr, when_attr,
};
use crate::compose::HtmlRef;
use crate::elements::HtmlNode;
use crate::{html, html_component};

/// Accessible labeled text input (`<label>` + `<input>` + optional `<p id="{id}-desc">`).
///
/// Caller pass-through attributes (`.cls`, `style="..."`, `data-*`, `aria-*`, `..spread`)
/// apply directly onto the `<input>` element with automatic `class`/`style`/`data-on:*` merging.
#[html_component]
pub fn TextField<'a>(
    id: &'a str,
    name: &'a str,
    label: &'a str,
    #[prop(default = "text")] r#type: &'a str,
    #[prop(optional)] value: Option<&'a str>,
    #[prop(optional)] placeholder: Option<&'a str>,
    #[prop(optional)] autocomplete: Option<&'a str>,
    #[prop(optional)] description: Option<&'a str>,
    #[prop(default)] required: bool,
    #[prop(default)] disabled: bool,
    #[prop(default)] invalid: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
) -> impl HtmlNode + 'a {
    let invalid_val = invalid.then_some("true");
    let desc_ref = when_attr(
        description.is_some(),
        ConcatAttr {
            name: "aria-describedby",
            prefix: id,
            suffix: "-desc",
        },
    );
    let desc_id = ConcatAttr {
        name: "id",
        prefix: id,
        suffix: "-desc",
    };
    html! {
        label for=(id) { (label) }
        input id=(id) name=(name) type=(r#type)
            value=[value]
            placeholder=[placeholder]
            autocomplete=[autocomplete]
            aria-invalid=[invalid_val]
            required[required]
            disabled[disabled]
            ..desc_ref
            ..attrs;
        @if let Some(desc) = description {
            p ..desc_id { (desc) }
        }
    }
}

/// Accessible modal or non-modal `<dialog>` component with inline body children and close button.
///
/// Automatically wires `role="dialog"`, optional `aria-modal="true"`, `aria-labelledby="{id}-title"`,
/// optional `aria-describedby="{id}-desc"`, and routes caller `data-on:close="..."` handlers onto
/// the accessible close `<button>`'s `data-on:click` while forwarding all other attributes to `<dialog>`.
#[html_component]
pub fn Dialog<'a>(
    id: &'a str,
    title: &'a str,
    #[prop(optional)] description: Option<&'a str>,
    #[prop(default = "Close")] close_label: &'a str,
    #[prop(default)] modal: bool,
    #[prop(default)] open: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    let modal_val = modal.then_some("true");
    let title_ref = ConcatAttr {
        name: "aria-labelledby",
        prefix: id,
        suffix: "-title",
    };
    let desc_ref = when_attr(
        description.is_some(),
        ConcatAttr {
            name: "aria-describedby",
            prefix: id,
            suffix: "-desc",
        },
    );
    let title_id = ConcatAttr {
        name: "id",
        prefix: id,
        suffix: "-title",
    };
    let desc_id = ConcatAttr {
        name: "id",
        prefix: id,
        suffix: "-desc",
    };
    let dialog_attrs = ExcludeDatastarEventAttr {
        inner: attrs,
        excluded_event: "close",
    };
    let close_click = RemapDatastarEventAttr {
        inner: attrs,
        from_event: "close",
        to_event: "click",
    };
    html! {
        dialog id=(id) role="dialog" aria-modal=[modal_val] open[open]
            ..title_ref
            ..desc_ref
            ..dialog_attrs
        {
            h2 ..title_id { (title) }
            @if let Some(desc) = description {
                p ..desc_id { (desc) }
            }
            (children)
            button type="button" aria-label=(close_label) ..close_click { "×" }
        }
    }
}

/// Native accessible `<details>` / `<summary>` disclosure widget.
#[html_component]
pub fn Disclosure<'a>(
    summary: &'a str,
    #[prop(default)] open: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        details open[open] ..attrs {
            summary { (summary) }
            (children)
        }
    }
}

/// Accessible WAI-ARIA `role="tablist"` container.
#[html_component]
pub fn Tabs<'a>(
    id: &'a str,
    label: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        div id=(id) role="tablist" aria-label=(label) ..attrs {
            (children)
        }
    }
}

/// Accessible WAI-ARIA `role="tab"` button wired to a [`TabPanel`] via `aria-controls`.
#[html_component]
pub fn Tab<'a>(
    id: &'a str,
    controls: &'a str,
    #[prop(default)] selected: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    let aria_sel = if selected { "true" } else { "false" };
    let tab_idx = if selected { "0" } else { "-1" };
    html! {
        button type="button" role="tab" id=(id) aria-controls=(controls)
            aria-selected=(aria_sel) tabindex=(tab_idx) ..attrs
        {
            (children)
        }
    }
}

/// Accessible WAI-ARIA `role="tabpanel"` region linked to its controlling [`Tab`].
#[html_component]
pub fn TabPanel<'a>(
    id: &'a str,
    labelled_by: &'a str,
    #[prop(default)] hidden: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        div role="tabpanel" id=(id) aria-labelledby=(labelled_by) hidden[hidden] ..attrs {
            (children)
        }
    }
}
