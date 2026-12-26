//! Unstyled `@ui-sdk/web` custom-element components (`0.1.0-beta.25`) built with `#[html_component]`.
//!
//! Every component emits light-DOM `@ui-sdk/web` markup wrapping native interactive controls with
//! zero hardcoded utility classes or inline styles, so consuming applications style them
//! independently via `@ui-sdk/core/web.css` + `--ui-*` tokens, plain CSS targeting `[data-slot]`
//! and state attributes (`data-open`, `data-selected`, `data-pressed`, `data-invalid`), or
//! Tailwind CSS + `providePartAttributes(...)`.

use crate::attrs::HtmlAttrs;
use crate::compose::HtmlRef;
use crate::elements::HtmlNode;
use crate::{html, html_component};

/// `<meta property="csp-nonce" nonce="...">` tag read by `@ui-sdk/web` before injecting its
/// cascade-layer stylesheets (omitting `nonce` switches `@ui-sdk/web` to constructed stylesheets).
#[html_component]
pub fn UiSdkCspMeta<'a>(#[prop(optional)] nonce: Option<&'a str>) -> impl HtmlNode + 'a {
    html! {
        meta property="csp-nonce" nonce=[nonce];
    }
}

/// `<ui-button><button ...>...</button></ui-button>`.
#[html_component]
pub fn UiButton<'a>(
    #[prop(default = "button")] button_type: &'a str,
    #[prop(default)] disabled: bool,
    #[prop(optional)] name: Option<&'a str>,
    #[prop(optional)] value: Option<&'a str>,
    #[prop(optional)] form: Option<&'a str>,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-button {
            button
                type=(button_type)
                disabled[disabled]
                name=[name]
                value=[value]
                form=[form]
                ..attrs
            {
                (children)
            }
        }
    }
}

/// Link-styled action wrapped in `<ui-button><a href="...">...</a></ui-button>`.
#[html_component]
pub fn UiLinkButton<'a>(
    href: &'a str,
    #[prop(optional)] target: Option<&'a str>,
    #[prop(optional)] rel: Option<&'a str>,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-button {
            a href=(href) target=[target] rel=[rel] ..attrs {
                (children)
            }
        }
    }
}

/// `<ui-field>` connecting `<ui-field-label>`, a wrapped `@ui-sdk/web` control,
/// optional `<ui-field-description>`, and `<ui-field-error>`.
#[html_component]
pub fn UiField<'a>(
    name: &'a str,
    label: &'a str,
    #[prop(optional)] description: Option<&'a str>,
    #[prop(optional)] error: Option<&'a str>,
    #[prop(default)] invalid: bool,
    #[prop(default)] required: bool,
    #[prop(default)] disabled: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    let is_invalid = invalid || error.is_some_and(|msg| !msg.is_empty());
    html! {
        ui-field name=(name) invalid[is_invalid] required[required] disabled[disabled] ..attrs {
            ui-field-label { (label) }
            (children)
            @if let Some(desc) = description.filter(|d| !d.is_empty()) {
                ui-field-description { (desc) }
            }
            ui-field-error {
                @if let Some(err) = error.filter(|e| !e.is_empty()) {
                    (err)
                }
            }
        }
    }
}

/// `<ui-input><input ... /></ui-input>`.
#[html_component]
pub fn UiInput<'a>(
    #[prop(default = "text")] input_type: &'a str,
    #[prop(optional)] id: Option<&'a str>,
    #[prop(optional)] name: Option<&'a str>,
    #[prop(optional)] value: Option<&'a str>,
    #[prop(optional)] placeholder: Option<&'a str>,
    #[prop(optional)] autocomplete: Option<&'a str>,
    #[prop(default)] required: bool,
    #[prop(default)] disabled: bool,
    #[prop(default)] readonly: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-input {
            input
                type=(input_type)
                id=[id]
                name=[name]
                value=[value]
                placeholder=[placeholder]
                autocomplete=[autocomplete]
                required[required]
                disabled[disabled]
                readonly[readonly]
                ..attrs;
        }
    }
}

/// `<ui-input-group>` wrapping a `<ui-input>` with optional clear trigger or sibling adornments.
#[html_component]
pub fn UiInputGroup<'a>(
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-input-group ..attrs { (children) }
    }
}

/// `<ui-input-clear><button type="button" aria-label="...">...</button></ui-input-clear>`.
#[html_component]
pub fn UiInputClear<'a>(
    #[prop(default = "Clear")] label: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-input-clear {
            button type="button" aria-label=(label) ..attrs {}
        }
    }
}

/// `<ui-textarea><textarea ...>...</textarea></ui-textarea>`.
#[html_component]
pub fn UiTextarea<'a>(
    #[prop(optional)] id: Option<&'a str>,
    #[prop(optional)] name: Option<&'a str>,
    #[prop(default = "")] value: &'a str,
    #[prop(optional)] placeholder: Option<&'a str>,
    #[prop(optional)] rows: Option<u32>,
    #[prop(default)] required: bool,
    #[prop(default)] disabled: bool,
    #[prop(default)] readonly: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-textarea {
            textarea
                id=[id]
                name=[name]
                placeholder=[placeholder]
                rows=[rows]
                required[required]
                disabled[disabled]
                readonly[readonly]
                ..attrs
            {
                (value)
            }
        }
    }
}

/// `<ui-password-input>` wrapping a native password `<input>` and visibility `<ui-password-input-toggle>`.
#[html_component]
pub fn UiPasswordInput<'a>(
    name: &'a str,
    #[prop(optional)] id: Option<&'a str>,
    #[prop(default = "current-password")] autocomplete: &'a str,
    #[prop(optional)] placeholder: Option<&'a str>,
    #[prop(default)] required: bool,
    #[prop(default)] disabled: bool,
    #[prop(default = "Toggle password visibility")] toggle_label: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-password-input name=(name) required[required] disabled[disabled] {
            input
                type="password"
                id=[id]
                name=(name)
                autocomplete=(autocomplete)
                placeholder=[placeholder]
                required[required]
                disabled[disabled]
                ..attrs;
            ui-password-input-toggle {
                button type="button" aria-label=(toggle_label) {}
            }
        }
    }
}

/// `<ui-otp-input>` with `<ui-otp-input-group>` and `length` indexed `<ui-otp-input-slot>` children.
#[html_component]
pub fn UiOtpInput<'a>(
    name: &'a str,
    #[prop(default = 6)] length: usize,
    #[prop(default)] required: bool,
    #[prop(default)] disabled: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-otp-input name=(name) length=(length) required[required] disabled[disabled] ..attrs {
            ui-otp-input-group {
                @for idx in 0..length {
                    ui-otp-input-slot index=(idx) {}
                }
            }
        }
    }
}

/// `<ui-checkbox>` with `<ui-checkbox-indicator>`.
#[html_component]
pub fn UiCheckbox<'a>(
    #[prop(optional)] id: Option<&'a str>,
    #[prop(optional)] name: Option<&'a str>,
    #[prop(optional)] value: Option<&'a str>,
    #[prop(default)] checked: bool,
    #[prop(default)] disabled: bool,
    #[prop(default)] required: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-checkbox
            id=[id]
            name=[name]
            value=[value]
            default-checked[checked]
            disabled[disabled]
            required[required]
            ..attrs
        {
            ui-checkbox-indicator {}
        }
    }
}

/// Labeled `<ui-field>` wrapping `<label><ui-checkbox>...</ui-checkbox><span>...</span></label>`.
#[html_component]
pub fn UiCheckboxField<'a>(
    name: &'a str,
    label: &'a str,
    #[prop(optional)] id: Option<&'a str>,
    #[prop(optional)] value: Option<&'a str>,
    #[prop(default)] checked: bool,
    #[prop(default)] disabled: bool,
    #[prop(default)] required: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-field name=(name) required[required] disabled[disabled] {
            label {
                UiCheckbox
                    id=[id]
                    name=(name)
                    value=[value]
                    checked=(checked)
                    disabled=(disabled)
                    required=(required)
                    ..attrs;
                span { (label) }
            }
        }
    }
}

/// `<ui-select>` with trigger button, `<ui-select-value>`, and hidden SSR `<ui-select-content>`.
#[html_component]
pub fn UiSelect<'a>(
    #[prop(optional)] id: Option<&'a str>,
    #[prop(optional)] name: Option<&'a str>,
    #[prop(optional)] default_value: Option<&'a str>,
    #[prop(optional)] placeholder: Option<&'a str>,
    #[prop(optional)] label: Option<&'a str>,
    #[prop(default)] disabled: bool,
    #[prop(default)] required: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-select
            id=[id]
            name=[name]
            default-value=[default_value]
            disabled[disabled]
            required[required]
            ..attrs
        {
            ui-select-trigger {
                button type="button" aria-label=[label] {
                    ui-select-value placeholder=[placeholder] {}
                }
            }
            ui-select-content hidden {
                ui-select-list {
                    (children)
                }
            }
        }
    }
}

/// `<ui-select-item value="...">` with `<ui-select-item-text>` and `<ui-select-item-indicator>`.
#[html_component]
pub fn UiSelectItem<'a>(
    value: &'a str,
    #[prop(default)] disabled: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-select-item value=(value) disabled[disabled] ..attrs {
            ui-select-item-text { (children) }
            ui-select-item-indicator {}
        }
    }
}

/// `<ui-number-input>` with decrement button, wrapped `<input>`, and increment button.
#[html_component]
pub fn UiNumberInput<'a>(
    #[prop(optional)] id: Option<&'a str>,
    #[prop(optional)] name: Option<&'a str>,
    #[prop(optional)] default_value: Option<&'a str>,
    #[prop(optional)] min: Option<&'a str>,
    #[prop(optional)] max: Option<&'a str>,
    #[prop(optional)] step: Option<&'a str>,
    #[prop(optional)] placeholder: Option<&'a str>,
    #[prop(default)] required: bool,
    #[prop(default)] disabled: bool,
    #[prop(default = "Decrease")] decrement_label: &'a str,
    #[prop(default = "Increase")] increment_label: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-number-input
            name=[name]
            default-value=[default_value]
            min=[min]
            max=[max]
            step=[step]
            required[required]
            disabled[disabled]
        {
            ui-number-input-group {
                ui-number-input-decrement {
                    button type="button" aria-label=(decrement_label) {}
                }
                ui-number-input-control {
                    input
                        id=[id]
                        name=[name]
                        value=[default_value]
                        placeholder=[placeholder]
                        required[required]
                        disabled[disabled]
                        ..attrs;
                }
                ui-number-input-increment {
                    button type="button" aria-label=(increment_label) {}
                }
            }
        }
    }
}

/// `<ui-date-picker>` wrapping input, calendar trigger button, and hidden calendar content.
#[html_component]
pub fn UiDatePicker<'a>(
    #[prop(optional)] id: Option<&'a str>,
    #[prop(optional)] name: Option<&'a str>,
    #[prop(optional)] default_value: Option<&'a str>,
    #[prop(optional)] placeholder: Option<&'a str>,
    #[prop(default)] required: bool,
    #[prop(default)] disabled: bool,
    #[prop(default = "Open calendar")] trigger_label: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-date-picker
            name=[name]
            default-value=[default_value]
            required[required]
            disabled[disabled]
        {
            ui-date-picker-input {
                input
                    id=[id]
                    name=[name]
                    value=[default_value]
                    placeholder=[placeholder]
                    required[required]
                    disabled[disabled]
                    ..attrs;
            }
            ui-date-picker-trigger {
                button type="button" aria-label=(trigger_label) {}
            }
            ui-date-picker-content hidden {}
        }
    }
}

/// `<ui-time-input>` segmented locale-aware time input.
#[html_component]
pub fn UiTimeInput<'a>(
    #[prop(optional)] id: Option<&'a str>,
    #[prop(optional)] name: Option<&'a str>,
    #[prop(optional)] default_value: Option<&'a str>,
    #[prop(default)] required: bool,
    #[prop(default)] disabled: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-time-input
            id=[id]
            name=[name]
            default-value=[default_value]
            required[required]
            disabled[disabled]
            ..attrs
        {}
    }
}

/// `<ui-token-input>` for tokenized tag/reference lists with an unstyled `<template>` token blueprint.
#[html_component]
pub fn UiTokenInput<'a>(
    #[prop(optional)] id: Option<&'a str>,
    #[prop(optional)] name: Option<&'a str>,
    #[prop(optional)] default_value: Option<&'a str>,
    #[prop(optional)] placeholder: Option<&'a str>,
    #[prop(default = "Remove item")] remove_label: &'a str,
    #[prop(default)] disabled: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-token-input
            id=[id]
            name=[name]
            default-value=[default_value]
            disabled[disabled]
            ..attrs
        {
            ui-token-input-editor placeholder=[placeholder] {}
            template {
                ui-token-input-token {
                    ui-token-input-token-remove {
                        button type="button" aria-label=(remove_label) {}
                    }
                }
            }
        }
    }
}

/// `<ui-tabs>` root container.
#[html_component]
pub fn UiTabs<'a>(
    #[prop(optional)] default_value: Option<&'a str>,
    #[prop(default = "horizontal")] orientation: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-tabs default-value=[default_value] orientation=(orientation) ..attrs {
            (children)
        }
    }
}

/// `<ui-tabs-list aria-label="...">`.
#[html_component]
pub fn UiTabsList<'a>(
    label: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-tabs-list aria-label=(label) ..attrs { (children) }
    }
}

/// `<ui-tabs-tab value="..."><button type="button">...</button></ui-tabs-tab>`.
#[html_component]
pub fn UiTabsTab<'a>(
    value: &'a str,
    #[prop(optional)] id: Option<&'a str>,
    #[prop(optional)] controls: Option<&'a str>,
    #[prop(default)] disabled: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-tabs-tab value=(value) disabled[disabled] {
            button type="button" id=[id] aria-controls=[controls] ..attrs {
                (children)
            }
        }
    }
}

/// `<ui-tabs-panel value="...">`.
#[html_component]
pub fn UiTabsPanel<'a>(
    value: &'a str,
    #[prop(optional)] id: Option<&'a str>,
    #[prop(optional)] labelled_by: Option<&'a str>,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-tabs-panel value=(value) id=[id] aria-labelledby=[labelled_by] ..attrs {
            (children)
        }
    }
}

/// `<ui-dialog>` modal/non-modal dialog with hidden pre-upgrade backdrop & content.
#[html_component]
pub fn UiDialog<'a>(
    title: &'a str,
    #[prop(optional)] description: Option<&'a str>,
    #[prop(default)] open: bool,
    #[prop(default = "Close")] close_label: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    let is_hidden = !open;
    html! {
        ui-dialog default-open[open] ..attrs {
            ui-dialog-backdrop hidden[is_hidden] {}
            ui-dialog-content hidden[is_hidden] {
                ui-dialog-title { (title) }
                @if let Some(desc) = description.filter(|d| !d.is_empty()) {
                    ui-dialog-description { (desc) }
                }
                (children)
                ui-dialog-close {
                    button type="button" aria-label=(close_label) {}
                }
            }
        }
    }
}

/// `<ui-alert-dialog>` confirmation modal with agent-safe `data-agent-confirm` on `value="confirm"`.
#[html_component]
pub fn UiAlertDialog<'a>(
    trigger_label: &'a str,
    title: &'a str,
    description: &'a str,
    confirm_label: &'a str,
    confirm_prompt: &'a str,
    #[prop(default = "Cancel")] cancel_label: &'a str,
    #[prop(default = "submit")] confirm_button_type: &'a str,
    #[prop(optional)] confirm_on_click: Option<&'a str>,
    #[prop(optional)] trigger_aria_label: Option<&'a str>,
    #[attrs] attrs: HtmlAttrs<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-alert-dialog ..attrs {
            ui-alert-dialog-trigger {
                button type="button" aria-label=[trigger_aria_label] { (trigger_label) }
            }
            ui-alert-dialog-backdrop hidden {}
            ui-alert-dialog-content hidden {
                ui-alert-dialog-title { (title) }
                ui-alert-dialog-description { (description) }
                div data-slot="row" data-cms-part="dialog-actions" {
                    ui-alert-dialog-close {
                        button type="button" { (cancel_label) }
                    }
                    ui-alert-dialog-close value="confirm" {
                        button
                            type=(confirm_button_type)
                            data-agent-confirm=(confirm_prompt)
                            data-on:click=[confirm_on_click]
                        {
                            (confirm_label)
                        }
                    }
                }
            }
        }
    }
}

/// `<ui-drawer>` edge sheet with backdrop, title, optional description, and close control.
#[html_component]
pub fn UiDrawer<'a>(
    title: &'a str,
    #[prop(optional)] description: Option<&'a str>,
    #[prop(default = "end")] side: &'a str,
    #[prop(default)] open: bool,
    #[prop(default = "Close")] close_label: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    let is_hidden = !open;
    html! {
        ui-drawer side=(side) default-open[open] ..attrs {
            ui-drawer-backdrop hidden[is_hidden] {}
            ui-drawer-content hidden[is_hidden] {
                ui-drawer-title { (title) }
                @if let Some(desc) = description.filter(|d| !d.is_empty()) {
                    ui-drawer-description { (desc) }
                }
                (children)
                ui-drawer-close {
                    button type="button" aria-label=(close_label) {}
                }
            }
        }
    }
}

/// `<ui-collapsible>` disclosure panel with native trigger button and pre-upgrade `hidden` panel.
#[html_component]
pub fn UiCollapsible<'a>(
    trigger_label: &'a str,
    #[prop(default)] open: bool,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    let is_hidden = !open;
    html! {
        ui-collapsible default-open[open] ..attrs {
            ui-collapsible-trigger {
                button type="button" { (trigger_label) }
            }
            ui-collapsible-panel hidden[is_hidden] {
                (children)
            }
        }
    }
}

/// `<ui-carousel>` slide deck with viewport, content row, previous/next buttons, and indicator group.
#[html_component]
pub fn UiCarousel<'a>(
    label: &'a str,
    #[prop(default = "Previous slide")] prev_label: &'a str,
    #[prop(default = "Next slide")] next_label: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-carousel aria-label=(label) ..attrs {
            ui-carousel-viewport {
                ui-carousel-content {
                    (children)
                }
            }
            ui-carousel-previous {
                button type="button" aria-label=(prev_label) {}
            }
            ui-carousel-next {
                button type="button" aria-label=(next_label) {}
            }
            ui-carousel-indicator-group {}
        }
    }
}

/// `<ui-carousel-item>` single slide wrapper.
#[html_component]
pub fn UiCarouselItem<'a>(
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-carousel-item ..attrs { (children) }
    }
}

/// `<ui-pagination>` navigation container wrapping `<ui-pagination-list>`.
#[html_component]
pub fn UiPagination<'a>(
    label: &'a str,
    count: i64,
    page: i64,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-pagination aria-label=(label) page-count=(count) page=(page) ..attrs {
            ui-pagination-list {
                (children)
            }
        }
    }
}

/// `<ui-stepper>` multi-step workflow root.
#[html_component]
pub fn UiStepper<'a>(
    #[prop(optional)] default_value: Option<&'a str>,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-stepper default-value=[default_value] ..attrs {
            (children)
        }
    }
}

/// `<ui-toolbar aria-label="...">` roving-tabstop control group.
#[html_component]
pub fn UiToolbar<'a>(
    label: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-toolbar aria-label=(label) ..attrs { (children) }
    }
}

/// `<ui-separator>` horizontal or vertical divider.
#[html_component]
pub fn UiSeparator<'a>(
    #[prop(default = "horizontal")] orientation: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-separator orientation=(orientation) ..attrs {}
    }
}

/// `<ui-navigation-menu>` wrapping `<ui-navigation-menu-list>`.
#[html_component]
pub fn UiNavigationMenu<'a>(
    label: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-navigation-menu aria-label=(label) ..attrs {
            ui-navigation-menu-list {
                (children)
            }
        }
    }
}

/// `<ui-navigation-menu-item><ui-navigation-menu-link><a href="...">...</a></ui-navigation-menu-link></ui-navigation-menu-item>`.
#[html_component]
pub fn UiNavigationMenuLink<'a>(
    href: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        ui-navigation-menu-item {
            ui-navigation-menu-link {
                a href=(href) ..attrs { (children) }
            }
        }
    }
}
