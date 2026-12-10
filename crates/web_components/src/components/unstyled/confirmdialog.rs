//! Confirmdialog markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "confirmdialog",
        name: "ConfirmDialog",
    },
    ComponentInfo {
        family: "unstyled",
        module: "confirmdialog",
        name: "ConfirmDialogWithForm",
    },
    ComponentInfo {
        family: "unstyled",
        module: "confirmdialog",
        name: "ConfirmDialogWithDynamicForm",
    },
    ComponentInfo {
        family: "unstyled",
        module: "confirmdialog",
        name: "ConfirmDeleteButton",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering confirm dialog markup.
pub struct ConfirmDialogProps {
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Title used when rendering this component.
    pub title: String,
    /// Message used when rendering this component.
    pub message: String,
    /// Displayed confirm text.
    pub confirm_text: String,
    /// Displayed cancel text.
    pub cancel_text: String,
    /// Confirm variant used when rendering this component.
    pub confirm_variant: &'static str,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// IDs of elements that provide an accessible description.
    pub aria_described_by: String,
    /// IDs of elements that provide the accessible name.
    pub aria_labelled_by: String,
    /// Semantic role used by the component.
    pub role: String,
}

impl Default for ConfirmDialogProps {
    /// Creates the initial property values with `confirm_variant = shared::VARIANT_DESTRUCTIVE`.
    fn default() -> Self {
        Self {
            id: String::new(),
            title: String::new(),
            message: String::new(),
            confirm_text: String::new(),
            cancel_text: String::new(),
            confirm_variant: shared::VARIANT_DESTRUCTIVE,
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_label: String::new(),
            aria_described_by: String::new(),
            aria_labelled_by: String::new(),
            role: "alertdialog".to_string(),
        }
    }
}

impl ConfirmDialogProps {
    #[must_use]
    /// Sets `id` and returns the updated properties. DOM identifier used to associate this element with labels and controls.
    pub fn with_id(mut self, value: impl Into<String>) -> Self {
        self.id = value.into();
        self
    }
    #[must_use]
    /// Sets `title` and returns the updated properties.
    pub fn with_title(mut self, value: impl Into<String>) -> Self {
        self.title = value.into();
        self
    }
    #[must_use]
    /// Sets `message` and returns the updated properties.
    pub fn with_message(mut self, value: impl Into<String>) -> Self {
        self.message = value.into();
        self
    }
    #[must_use]
    /// Sets `confirm_text` and returns the updated properties.
    pub fn with_confirm_text(mut self, value: impl Into<String>) -> Self {
        self.confirm_text = value.into();
        self
    }
    #[must_use]
    /// Sets `cancel_text` and returns the updated properties.
    pub fn with_cancel_text(mut self, value: impl Into<String>) -> Self {
        self.cancel_text = value.into();
        self
    }
    #[must_use]
    /// Sets `confirm_variant` and returns the updated properties.
    pub const fn with_confirm_variant(mut self, value: &'static str) -> Self {
        self.confirm_variant = value;
        self
    }
    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, value: impl Into<String>) -> Self {
        self.class = value.into();
        self
    }
    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }
    #[must_use]
    /// Sets `aria_label` and returns the updated properties. Accessible name supplied to assistive technology.
    pub fn with_aria_label(mut self, value: impl Into<String>) -> Self {
        self.aria_label = value.into();
        self
    }
    #[must_use]
    /// Sets `aria_described_by` and returns the updated properties. IDs of elements that provide an accessible description.
    pub fn with_aria_described_by(mut self, value: impl Into<String>) -> Self {
        self.aria_described_by = value.into();
        self
    }
    #[must_use]
    /// Sets `aria_labelled_by` and returns the updated properties. IDs of elements that provide the accessible name.
    pub fn with_aria_labelled_by(mut self, value: impl Into<String>) -> Self {
        self.aria_labelled_by = value.into();
        self
    }
    #[must_use]
    /// Sets `role` and returns the updated properties. Semantic role used by the component.
    pub fn with_role(mut self, value: impl Into<String>) -> Self {
        self.role = value.into();
        self
    }

    #[must_use]
    /// Returns signal name used to connect this instance's client-side bindings.
    pub fn get_signal_name(&self) -> String {
        if self.id.is_empty() {
            "confirmDialogOpen".to_string()
        } else {
            format!("{}Open", self.id)
        }
    }
    #[must_use]
    /// Returns action signal name used to connect this instance's client-side bindings.
    pub fn get_action_signal_name(&self) -> String {
        if self.id.is_empty() {
            "confirmDialogAction".to_string()
        } else {
            format!("{}Action", self.id)
        }
    }
    #[must_use]
    /// Returns data signals used to connect this instance's client-side bindings.
    pub fn get_data_signals(&self) -> String {
        format!(
            "{{ {}: false, {}: '' }}",
            self.get_signal_name(),
            self.get_action_signal_name()
        )
    }
    #[must_use]
    /// Computes classes from `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "relative bg-background rounded-lg shadow-lg p-6 max-w-md w-full mx-4 z-10",
            self.class.as_str(),
        ])
    }
    #[must_use]
    /// Computes overlay classes for the selected configuration.
    pub const fn build_overlay_classes(&self) -> &'static str {
        "fixed inset-0 bg-overlay-bg transition-opacity"
    }
    #[must_use]
    /// Computes container classes for the selected configuration.
    pub const fn build_container_classes(&self) -> &'static str {
        "fixed inset-0 z-50 flex items-center justify-center"
    }
    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        let role = if self.role.is_empty() {
            "alertdialog"
        } else {
            self.role.as_str()
        };
        attrs.insert("role".to_string(), role.to_string());
        attrs.insert("aria-modal".to_string(), "true".to_string());
        if !self.aria_label.is_empty() {
            attrs.insert("aria-label".to_string(), self.aria_label.clone());
        }
        if !self.aria_described_by.is_empty() {
            attrs.insert(
                "aria-describedby".to_string(),
                self.aria_described_by.clone(),
            );
        } else if !self.message.is_empty() {
            attrs.insert("aria-describedby".to_string(), self.get_description_id());
        }
        if !self.aria_labelled_by.is_empty() {
            attrs.insert("aria-labelledby".to_string(), self.aria_labelled_by.clone());
        } else if !self.title.is_empty() {
            attrs.insert("aria-labelledby".to_string(), self.get_title_id());
        }
        attrs
    }
    #[must_use]
    /// Computes confirm button classes from `confirm_variant`.
    pub fn get_confirm_button_classes(&self) -> String {
        let variant = if self.confirm_variant.is_empty() {
            shared::VARIANT_DESTRUCTIVE
        } else {
            self.confirm_variant
        };
        shared::build_classes(&[
            "px-4 py-2 rounded-md font-medium transition-colors duration-150",
            shared::button_variant_classes(variant),
        ])
    }
    #[must_use]
    /// Computes cancel button classes for the selected configuration.
    pub const fn get_cancel_button_classes(&self) -> &'static str {
        "px-4 py-2 rounded-md border border-input bg-background hover:bg-accent hover:text-accent-foreground transition-colors duration-150"
    }
    #[must_use]
    /// Returns confirm text for the current component configuration.
    pub fn get_confirm_text(&self) -> String {
        self.confirm_text.clone()
    }
    #[must_use]
    /// Returns cancel text for the current component configuration.
    pub fn get_cancel_text(&self) -> String {
        self.cancel_text.clone()
    }
    #[must_use]
    /// Returns title id for the current component configuration.
    pub fn get_title_id(&self) -> String {
        if self.id.is_empty() {
            "confirmDialogTitle".to_string()
        } else {
            format!("{}Title", self.id)
        }
    }
    #[must_use]
    /// Returns description id for the current component configuration.
    pub fn get_description_id(&self) -> String {
        if self.id.is_empty() {
            "confirmDialogDescription".to_string()
        } else {
            format!("{}Description", self.id)
        }
    }
}

/// Computes attr for the component's markup or client-side bindings.
fn attr<'a>(attrs: &'a BTreeMap<String, String>, name: &str) -> Option<&'a str> {
    shared::attr_value(attrs, name)
}

/// Computes close expr for the component's markup or client-side bindings.
fn close_expr(props: &ConfirmDialogProps) -> String {
    format!("${} = false", props.get_signal_name())
}

/// Render shell for the component's rendered output.
fn render_shell(
    props: &ConfirmDialogProps,
    extra_class: &str,
    body: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let body = body.borrow();
    let role = if props.role.is_empty() {
        "alertdialog"
    } else {
        props.role.as_str()
    };
    let signal_name: std::borrow::Cow<'static, str> = if props.id.is_empty() {
        std::borrow::Cow::Borrowed("confirmDialogOpen")
    } else {
        std::borrow::Cow::Owned(format!("{}Open", props.id))
    };
    let title_id: std::borrow::Cow<'static, str> = if props.id.is_empty() {
        std::borrow::Cow::Borrowed("confirmDialogTitle")
    } else {
        std::borrow::Cow::Owned(format!("{}Title", props.id))
    };
    let description_id: std::borrow::Cow<'static, str> = if props.id.is_empty() {
        std::borrow::Cow::Borrowed("confirmDialogDescription")
    } else {
        std::borrow::Cow::Owned(format!("{}Description", props.id))
    };
    let aria_described_by = if !props.aria_described_by.is_empty() {
        Some(props.aria_described_by.as_str())
    } else if !props.message.is_empty() {
        Some(description_id.as_ref())
    } else {
        attr(&props.attributes, "aria-describedby")
    };
    let aria_labelled_by = if !props.aria_labelled_by.is_empty() {
        Some(props.aria_labelled_by.as_str())
    } else if !props.title.is_empty() {
        Some(title_id.as_ref())
    } else {
        attr(&props.attributes, "aria-labelledby")
    };
    let dialog_classes = [
        "relative bg-background rounded-lg shadow-lg p-6 max-w-md w-full mx-4 z-10",
        props.class.as_str(),
        extra_class,
    ];
    let signal = signal_name.as_ref();
    html! {
        div
            class=(props.build_container_classes())
            data-show=(maud::display(format_args!("${signal}")))
            style="display: none"
            role=(role)
            aria-modal="true"
            aria-label=[shared::attr_or(&props.attributes, "aria-label", &props.aria_label)]
            aria-describedby=[aria_described_by]
            aria-labelledby=[aria_labelled_by]
            data-testid=[attr(&props.attributes, "data-testid")]
        {
            div class=(props.build_overlay_classes()) data-on:click=(maud::display(format_args!("${signal} = false"))) {}
            div class=(shared::render_classes(&dialog_classes)) {
                @if !props.title.is_empty() {
                    h3 id=(title_id.as_ref()) class="text-lg font-semibold text-foreground mb-2" { (&props.title) }
                }
                @if !props.message.is_empty() {
                    p id=(description_id.as_ref()) class="text-muted-foreground mb-6" { (&props.message) }
                }
                div class="flex justify-end gap-3" {
                    button type="button" class=(props.get_cancel_button_classes()) data-on:click=(maud::display(format_args!("${signal} = false"))) {
                        (&props.cancel_text)
                    }
                    (body)
                }
            }
        }
    }
}

/// Renders confirm dialog markup with an extra trailing class appended without cloning `props`.
pub(crate) fn render_confirm_dialog_with_extra_class(
    props: &ConfirmDialogProps,
    extra_class: &str,
    children: Markup,
) -> Markup {
    render_shell(props, extra_class, children)
}

#[must_use]
/// Renders confirm dialog markup.
pub fn ConfirmDialog(props: &ConfirmDialogProps, children: Markup) -> Markup {
    render_shell(props, "", children)
}

#[must_use]
/// Renders confirm dialog with form markup.
pub fn ConfirmDialogWithForm(
    props: &ConfirmDialogProps,
    form_action: &str,
    csrf_token: &str,
    csrf_field_name: &str,
) -> Markup {
    let variant = if props.confirm_variant.is_empty() {
        shared::VARIANT_DESTRUCTIVE
    } else {
        props.confirm_variant
    };
    let confirm_classes = [
        "px-4 py-2 rounded-md font-medium transition-colors duration-150",
        shared::button_variant_classes(variant),
    ];
    render_shell(
        props,
        "",
        html! {
            form method="POST" action=(form_action) class="inline" {
                input type="hidden" name=(csrf_field_name) value=(csrf_token) {}
                button type="submit" class=(shared::render_classes(&confirm_classes)) {
                    (&props.confirm_text)
                }
            }
        },
    )
}

#[must_use]
/// Renders confirm dialog with dynamic form markup. Emits client-side event bindings for its controls.
pub fn ConfirmDialogWithDynamicForm(
    props: &ConfirmDialogProps,
    csrf_token: &str,
    csrf_field_name: &str,
) -> Markup {
    let variant = if props.confirm_variant.is_empty() {
        shared::VARIANT_DESTRUCTIVE
    } else {
        props.confirm_variant
    };
    let confirm_classes = [
        "px-4 py-2 rounded-md font-medium transition-colors duration-150",
        shared::button_variant_classes(variant),
    ];
    render_shell(
        props,
        "",
        html! {
            form method="POST" class="inline" data-attr:action=(format!("${}", props.get_action_signal_name())) {
                input type="hidden" name=(csrf_field_name) value=(csrf_token) {}
                button type="submit" class=(shared::render_classes(&confirm_classes)) data-on:click=(close_expr(props)) {
                    (&props.confirm_text)
                }
            }
        },
    )
}

#[must_use]
/// Computes build delete button classes for the component's markup or client-side bindings.
pub fn buildDeleteButtonClasses(custom_class: &str) -> String {
    let base = "inline-flex items-center justify-center rounded-md text-sm font-medium transition-colors duration-150 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 disabled:opacity-50 disabled:pointer-events-none bg-destructive text-destructive-foreground hover:bg-destructive/90";
    if custom_class.is_empty() {
        format!("{base} h-9 px-4 py-2")
    } else {
        format!("{base} {custom_class}")
    }
}

#[must_use]
/// Renders confirm delete button markup. Emits client-side event bindings for its controls.
pub fn ConfirmDeleteButton(
    dialog_id: &str,
    action_url: &str,
    button_class: &str,
    button_text: &str,
) -> Markup {
    html! {
        button
            type="button"
            class=(buildDeleteButtonClasses(button_class))
            data-on:click=(format!("${dialog_id}Action = '{action_url}'; ${dialog_id}Open = true"))
        {
            (button_text)
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    /// Computes props for the component's markup or client-side bindings.
    fn props() -> ConfirmDialogProps {
        ConfirmDialogProps::default()
            .with_id("deleteUser")
            .with_title("<Delete>")
            .with_message("<Really?>")
            .with_confirm_text("Delete")
            .with_cancel_text("Cancel")
            .with_class("extra")
            .with_attribute("data-testid", "confirm")
    }

    #[test]
    /// Verifies confirm props helpers cover defaults signals classes attrs and text.
    fn confirm_props_helpers_cover_defaults_signals_classes_attrs_and_text() {
        let default_props = ConfirmDialogProps::default();
        assert_eq!(default_props.confirm_variant, shared::VARIANT_DESTRUCTIVE);
        assert_eq!(default_props.role, "alertdialog");
        assert_eq!(default_props.get_signal_name(), "confirmDialogOpen");
        assert_eq!(
            default_props.get_action_signal_name(),
            "confirmDialogAction"
        );
        assert_eq!(
            default_props.get_data_signals(),
            "{ confirmDialogOpen: false, confirmDialogAction: '' }"
        );
        assert_eq!(default_props.get_title_id(), "confirmDialogTitle");
        assert_eq!(
            default_props.get_description_id(),
            "confirmDialogDescription"
        );
        assert_eq!(
            default_props.build_overlay_classes(),
            "fixed inset-0 bg-overlay-bg transition-opacity"
        );
        assert_eq!(
            default_props.build_container_classes(),
            "fixed inset-0 z-50 flex items-center justify-center"
        );
        assert!(
            default_props
                .get_confirm_button_classes()
                .contains("bg-destructive")
        );
        assert_eq!(
            default_props.get_cancel_button_classes(),
            "px-4 py-2 rounded-md border border-input bg-background hover:bg-accent hover:text-accent-foreground transition-colors duration-150"
        );
        assert_eq!(default_props.get_confirm_text(), "");
        assert_eq!(default_props.get_cancel_text(), "");

        let configured = props()
            .with_confirm_variant(shared::VARIANT_PRIMARY)
            .with_aria_label("Confirm")
            .with_aria_described_by("desc")
            .with_aria_labelled_by("title")
            .with_role("dialog");
        assert_eq!(configured.get_signal_name(), "deleteUserOpen");
        assert_eq!(configured.get_action_signal_name(), "deleteUserAction");
        assert_eq!(
            configured.get_data_signals(),
            "{ deleteUserOpen: false, deleteUserAction: '' }"
        );
        assert_eq!(configured.get_title_id(), "deleteUserTitle");
        assert_eq!(configured.get_description_id(), "deleteUserDescription");
        assert!(configured.build_classes().contains("extra"));
        assert!(
            configured
                .get_confirm_button_classes()
                .contains("btn-primary-gradient")
        );
        let attrs = configured.build_attributes();
        assert_eq!(attr(&attrs, "role"), Some("dialog"));
        assert_eq!(attr(&attrs, "aria-modal"), Some("true"));
        assert_eq!(attr(&attrs, "aria-label"), Some("Confirm"));
        assert_eq!(attr(&attrs, "aria-describedby"), Some("desc"));
        assert_eq!(attr(&attrs, "aria-labelledby"), Some("title"));
        assert_eq!(attr(&attrs, "data-testid"), Some("confirm"));
        assert_eq!(
            attr(
                &ConfirmDialogProps::default()
                    .with_role("")
                    .build_attributes(),
                "role"
            ),
            Some("alertdialog")
        );
        assert!(
            ConfirmDialogProps::default()
                .with_confirm_variant("")
                .get_confirm_button_classes()
                .contains("bg-destructive")
        );

        let auto_attrs = props().build_attributes();
        assert_eq!(
            attr(&auto_attrs, "aria-describedby"),
            Some("deleteUserDescription")
        );
        assert_eq!(
            attr(&auto_attrs, "aria-labelledby"),
            Some("deleteUserTitle")
        );
        assert_eq!(close_expr(&props()), "$deleteUserOpen = false");
        assert!(buildDeleteButtonClasses("").ends_with("h-9 px-4 py-2"));
        assert!(buildDeleteButtonClasses("custom").ends_with("custom"));
    }

    #[test]
    /// Verifies confirm dialog renders shell children and aria.
    fn confirm_dialog_renders_shell_children_and_aria() {
        let html = ConfirmDialog(
            &props(),
            html! {
                button type="button" class="confirm" { "Confirm" }
            },
        )
        .into_string();
        assert!(
            html.starts_with("<div class=\"fixed inset-0 z-50 flex items-center justify-center\"")
        );
        assert!(html.contains("data-show=\"$deleteUserOpen\""));
        assert!(html.contains("style=\"display: none\""));
        assert!(html.contains("role=\"alertdialog\""));
        assert!(html.contains("aria-modal=\"true\""));
        assert!(html.contains("aria-describedby=\"deleteUserDescription\""));
        assert!(html.contains("aria-labelledby=\"deleteUserTitle\""));
        assert!(html.contains("data-testid=\"confirm\""));
        assert!(html.contains("data-on:click=\"$deleteUserOpen = false\""));
        assert!(html.contains("<h3 id=\"deleteUserTitle\" class=\"text-lg font-semibold text-foreground mb-2\">&lt;Delete&gt;</h3>"));
        assert!(html.contains("<p id=\"deleteUserDescription\" class=\"text-muted-foreground mb-6\">&lt;Really?&gt;</p>"));
        assert!(
            html.contains(
                "<button type=\"button\" class=\"px-4 py-2 rounded-md border border-input"
            )
        );
        assert!(html.contains(">Cancel</button>"));
        assert!(html.contains("<button type=\"button\" class=\"confirm\">Confirm</button>"));

        let empty = ConfirmDialog(
            &ConfirmDialogProps::default().with_cancel_text("No"),
            html! {},
        )
        .into_string();
        assert!(!empty.contains("<h3"));
        assert!(!empty.contains("<p id=\"confirmDialogDescription\""));
    }

    #[test]
    /// Verifies form variations and delete trigger render expected datastar and html.
    fn form_variations_and_delete_trigger_render_expected_datastar_and_html() {
        let form = ConfirmDialogWithForm(&props(), "/delete", "<csrf>", "csrf_token").into_string();
        assert!(form.contains("<form method=\"POST\" action=\"/delete\" class=\"inline\">"));
        assert!(
            form.contains("<input type=\"hidden\" name=\"csrf_token\" value=\"&lt;csrf&gt;\">")
        );
        assert!(form.contains("<button type=\"submit\" class=\"px-4 py-2 rounded-md font-medium"));
        assert!(form.contains(">Delete</button>"));

        let dynamic = ConfirmDialogWithDynamicForm(&props(), "csrf", "csrf_token").into_string();
        assert!(dynamic.contains(
            "<form method=\"POST\" class=\"inline\" data-attr:action=\"$deleteUserAction\">"
        ));
        assert!(dynamic.contains("data-on:click=\"$deleteUserOpen = false\""));
        assert!(dynamic.contains("<input type=\"hidden\" name=\"csrf_token\" value=\"csrf\">"));

        let trigger = ConfirmDeleteButton("deleteUser", "/delete/1", "", "<Delete>").into_string();
        assert!(trigger.starts_with(
            "<button type=\"button\" class=\"inline-flex items-center justify-center rounded-md"
        ));
        assert!(trigger.contains("bg-destructive text-destructive-foreground"));
        assert!(trigger.contains("h-9 px-4 py-2"));
        assert!(trigger.contains("data-on:click="));
        assert!(trigger.contains("$deleteUserAction ="));
        assert!(trigger.contains("/delete/1"));
        assert!(trigger.contains("$deleteUserOpen = true"));
        assert!(trigger.contains("&lt;Delete&gt;</button>"));

        let custom =
            ConfirmDeleteButton("deleteUser", "/delete/1", "custom", "Delete").into_string();
        assert!(custom.contains("custom"));
        assert!(!custom.contains("h-9 px-4 py-2"));
    }
}
