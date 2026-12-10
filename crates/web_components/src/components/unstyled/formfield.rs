//! Formfield markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "formfield",
        name: "FormField",
    },
    ComponentInfo {
        family: "unstyled",
        module: "formfield",
        name: "FormFieldWithIcon",
    },
    ComponentInfo {
        family: "unstyled",
        module: "formfield",
        name: "HorizontalFormField",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering form field markup.
pub struct FormFieldProps {
    /// Visible label displayed alongside the component's value or control.
    pub label: String,
    /// DOM identifier for the for element or controlled region.
    pub for_id: String,
    /// Supporting text displayed with the field or control.
    pub helper_text: String,
    /// Error content or state displayed by the component.
    pub error: String,
    /// Whether the form control requires a value for submission.
    pub required: bool,
    /// Whether to display the optional-field indication.
    pub optional: bool,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
    /// Layout used when rendering this component.
    pub layout: &'static str,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// IDs of elements that provide an accessible description.
    pub aria_described_by: String,
}

impl Default for FormFieldProps {
    /// Creates the initial property values with `required = false`, `optional = false`, `disabled = false`.
    fn default() -> Self {
        Self {
            label: String::new(),
            for_id: String::new(),
            helper_text: String::new(),
            error: String::new(),
            required: false,
            optional: false,
            disabled: false,
            layout: "vertical",
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_described_by: String::new(),
        }
    }
}

impl FormFieldProps {
    #[must_use]
    /// Sets `label` and returns the updated properties. Visible label displayed alongside the component's value or control.
    pub fn with_label(mut self, label: impl Into<String>) -> Self {
        self.label = label.into();
        self
    }

    #[must_use]
    /// Sets `for_id` and returns the updated properties.
    pub fn with_for(mut self, for_id: impl Into<String>) -> Self {
        self.for_id = for_id.into();
        self
    }

    #[must_use]
    /// Sets `helper_text` and returns the updated properties. Supporting text displayed with the field or control.
    pub fn with_helper_text(mut self, text: impl Into<String>) -> Self {
        self.helper_text = text.into();
        self
    }

    #[must_use]
    /// Sets `error` and returns the updated properties. Error content or state displayed by the component.
    pub fn with_error(mut self, error: impl Into<String>) -> Self {
        self.error = error.into();
        self
    }

    #[must_use]
    /// Sets `required` and returns the updated properties. Whether the form control requires a value for submission.
    pub const fn with_required(mut self, required: bool) -> Self {
        self.required = required;
        self
    }

    #[must_use]
    /// Sets `optional` and returns the updated properties. Whether to display the optional-field indication.
    pub const fn with_optional(mut self, optional: bool) -> Self {
        self.optional = optional;
        self
    }

    #[must_use]
    /// Sets `disabled` and returns the updated properties. Whether the control is rendered in its disabled state.
    pub const fn with_disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }

    #[must_use]
    /// Sets `layout` and returns the updated properties.
    pub const fn with_layout(mut self, layout: &'static str) -> Self {
        self.layout = layout;
        self
    }

    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, class: impl Into<String>) -> Self {
        self.class = class.into();
        self
    }

    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }

    #[must_use]
    /// Sets `aria_described_by` and returns the updated properties. IDs of elements that provide an accessible description.
    pub fn with_aria_described_by(mut self, described_by: impl Into<String>) -> Self {
        self.aria_described_by = described_by.into();
        self
    }

    #[must_use]
    /// Reports whether the component has error for the current configuration.
    pub const fn has_error(&self) -> bool {
        !self.error.is_empty()
    }

    #[must_use]
    /// Computes classes from `layout`, `has_error`, `disabled`, `class`.
    pub fn build_classes(&self) -> String {
        let layout_class = if self.layout == "horizontal" {
            "flex flex-row items-start gap-4"
        } else {
            "flex flex-col gap-1.5"
        };
        shared::build_classes(&[
            "form-field",
            layout_class,
            if self.has_error() {
                "form-field-error"
            } else {
                ""
            },
            if self.disabled {
                "opacity-50 pointer-events-none"
            } else {
                ""
            },
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Computes label classes from `has_error`.
    pub fn build_label_classes(&self) -> String {
        shared::build_classes(&[
            "text-sm font-medium",
            if self.has_error() {
                "text-destructive"
            } else {
                ""
            },
        ])
    }

    #[must_use]
    /// Computes helper classes for the selected configuration.
    pub const fn build_helper_classes(&self) -> &'static str {
        "text-xs text-muted-foreground"
    }

    #[must_use]
    /// Computes error classes for the selected configuration.
    pub const fn build_error_classes(&self) -> &'static str {
        "text-xs text-destructive"
    }

    #[must_use]
    /// Computes generate described by for the component's markup or client-side bindings.
    pub fn generate_described_by(&self) -> String {
        let mut parts = Vec::new();
        if !self.helper_text.is_empty() && !self.for_id.is_empty() {
            parts.push(format!("{}-helper", self.for_id));
        }
        if self.has_error() && !self.for_id.is_empty() {
            parts.push(format!("{}-error", self.for_id));
        }
        if !self.aria_described_by.is_empty() {
            parts.push(self.aria_described_by.clone());
        }
        parts.join(" ")
    }

    #[must_use]
    /// Computes helper id for the component's markup or client-side bindings.
    pub fn helper_id(&self) -> Option<String> {
        if self.for_id.is_empty() {
            None
        } else {
            Some(format!("{}-helper", self.for_id))
        }
    }

    #[must_use]
    /// Computes error id for the component's markup or client-side bindings.
    pub fn error_id(&self) -> Option<String> {
        if self.for_id.is_empty() {
            None
        } else {
            Some(format!("{}-error", self.for_id))
        }
    }
}

/// Computes label for the component's markup or client-side bindings.
fn label(props: &FormFieldProps) -> Markup {
    let label_classes = [
        "text-sm font-medium",
        if props.has_error() {
            "text-destructive"
        } else {
            ""
        },
    ];
    html! {
        @if !props.label.is_empty() {
            label
                for=[if props.for_id.is_empty() { None } else { Some(props.for_id.as_str()) }]
                class=(shared::render_classes(&label_classes))
            {
                (&props.label)
                @if props.required {
                    span class="text-destructive ml-0.5" aria-label=(shared::default_strings().input_required_aria_label) {
                        (shared::default_strings().input_required_symbol)
                    }
                }
                @if props.optional && !props.required {
                    span class="text-muted-foreground ml-1 font-normal" {
                        (shared::default_strings().input_optional_text)
                    }
                }
            }
        }
    }
}

/// Computes helper or error for the component's markup or client-side bindings.
fn helper_or_error(props: &FormFieldProps) -> Markup {
    html! {
        @if !props.helper_text.is_empty() && !props.has_error() {
            p
                id=[props.helper_id()]
                class=(props.build_helper_classes())
            {
                (&props.helper_text)
            }
        }
        @if props.has_error() {
            div class="error-slide is-visible" {
                p
                    id=[props.error_id()]
                    class=(props.build_error_classes())
                    role="alert"
                    aria-live="polite"
                {
                    (&props.error)
                }
            }
        }
    }
}

/// Computes the class fragments for a form field container with an optional trailing class.
fn form_field_class_parts<'a>(props: &'a FormFieldProps, extra_class: &'a str) -> [&'a str; 6] {
    let layout_class = if props.layout == "horizontal" {
        "flex flex-row items-start gap-4"
    } else {
        "flex flex-col gap-1.5"
    };
    [
        "form-field",
        layout_class,
        if props.has_error() {
            "form-field-error"
        } else {
            ""
        },
        if props.disabled {
            "opacity-50 pointer-events-none"
        } else {
            ""
        },
        props.class.as_str(),
        extra_class,
    ]
}

/// Renders form field markup with an extra trailing class appended without cloning `props`.
pub(crate) fn render_form_field_with_extra_class(
    props: &FormFieldProps,
    extra_class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    let class_parts = form_field_class_parts(props, extra_class);
    html! {
        div class=(shared::render_classes(&class_parts)) {
            (label(props))
            div class="form-field-content" {
                (children)
            }
            (helper_or_error(props))
        }
    }
}

#[must_use]
/// Renders form field markup.
pub fn FormField(props: &FormFieldProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    render_form_field_with_extra_class(props, "", children)
}

#[must_use]
/// Renders form field with icon markup.
pub fn FormFieldWithIcon(
    props: &FormFieldProps,
    icon: impl std::borrow::Borrow<Markup>,
    icon_position: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let icon = icon.borrow();
    let children = children.borrow();
    let class_parts = form_field_class_parts(props, "");
    html! {
        div class=(shared::render_classes(&class_parts)) {
            (label(props))
            div class="form-field-content relative" {
                @if icon_position == "left" {
                    div class="absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" {
                        (icon)
                    }
                }
                (children)
                @if icon_position == "right" {
                    div class="absolute right-3 top-1/2 -translate-y-1/2 pointer-events-none" {
                        (icon)
                    }
                }
            }
            (helper_or_error(props))
        }
    }
}

#[must_use]
/// Renders horizontal form field markup.
pub fn HorizontalFormField(
    label: impl Into<String>,
    for_id: impl Into<String>,
    helper_text: impl Into<String>,
    error_msg: impl Into<String>,
    required: bool,
    children: Markup,
) -> Markup {
    FormField(
        &FormFieldProps::default()
            .with_label(label)
            .with_for(for_id)
            .with_helper_text(helper_text)
            .with_error(error_msg)
            .with_required(required)
            .with_layout("horizontal"),
        children,
    )
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies defaults and helpers match go behavior.
    fn defaults_and_helpers_match_go_behavior() {
        let props = FormFieldProps::default();
        assert_eq!(props.layout, "vertical");
        assert!(!props.required);
        assert!(!props.disabled);
        assert!(!props.optional);
        assert!(!props.has_error());
        assert_eq!(props.build_classes(), "form-field flex flex-col gap-1.5");
        assert_eq!(props.build_label_classes(), "text-sm font-medium");
        assert_eq!(
            props.build_helper_classes(),
            "text-xs text-muted-foreground"
        );
        assert_eq!(props.build_error_classes(), "text-xs text-destructive");
        assert_eq!(props.helper_id(), None);
        assert_eq!(props.error_id(), None);
        let identified = FormFieldProps::default().with_for("email");
        assert_eq!(identified.helper_id().as_deref(), Some("email-helper"));
        assert_eq!(identified.error_id().as_deref(), Some("email-error"));
    }

    #[test]
    /// Verifies helpers cover error disabled horizontal and describedby combinations.
    fn helpers_cover_error_disabled_horizontal_and_describedby_combinations() {
        let props = FormFieldProps::default()
            .with_for("email")
            .with_helper_text("Help")
            .with_error("Error")
            .with_disabled(true)
            .with_layout("horizontal")
            .with_class("extra")
            .with_aria_described_by("external")
            .with_attribute("title", "Field");
        assert!(props.has_error());
        assert_eq!(
            props.build_classes(),
            "form-field flex flex-row items-start gap-4 form-field-error opacity-50 pointer-events-none extra"
        );
        assert_eq!(
            props.build_label_classes(),
            "text-sm font-medium text-destructive"
        );
        assert_eq!(
            props.generate_described_by(),
            "email-helper email-error external"
        );
        assert_eq!(
            props.attributes.get("title").map(String::as_str),
            Some("Field")
        );

        assert_eq!(
            FormFieldProps::default()
                .with_aria_described_by("external")
                .generate_described_by(),
            "external"
        );
    }

    #[test]
    /// Verifies form field renders label helper error required optional and children.
    fn form_field_renders_label_helper_error_required_optional_and_children() {
        let html = FormField(
            &FormFieldProps::default()
                .with_label("<Email>")
                .with_for("email")
                .with_helper_text("<Help>")
                .with_required(true),
            html! { input id="email" {} },
        )
        .into_string();
        assert!(html.starts_with("<div class=\"form-field flex flex-col gap-1.5\">"));
        assert!(html.contains("<label for=\"email\""));
        assert!(html.contains("&lt;Email&gt;"));
        assert!(html.contains("aria-label=\"required\">*</span>"));
        assert!(html.contains("<div class=\"form-field-content\">"));
        assert!(html.contains("<input id=\"email\">"));
        assert!(html.contains("id=\"email-helper\""));
        assert!(html.contains("&lt;Help&gt;"));

        let optional = FormField(
            &FormFieldProps::default()
                .with_label("Name")
                .with_optional(true),
            html! {},
        )
        .into_string();
        assert!(optional.contains("(optional)"));

        let error = FormField(
            &FormFieldProps::default()
                .with_for("name")
                .with_helper_text("Hidden")
                .with_error("<Bad>"),
            html! {},
        )
        .into_string();
        assert!(!error.contains("Hidden"));
        assert!(error.contains("<div class=\"error-slide is-visible\">"));
        assert!(error.contains("id=\"name-error\""));
        assert!(error.contains("role=\"alert\" aria-live=\"polite\""));
        assert!(error.contains("&lt;Bad&gt;"));
    }

    #[test]
    /// Verifies form field with icon and horizontal variant render expected html.
    fn form_field_with_icon_and_horizontal_variant_render_expected_html() {
        let left = FormFieldWithIcon(
            &FormFieldProps::default().with_label("Search"),
            html! { svg class="icon" {} },
            "left",
            html! { input {} },
        )
        .into_string();
        assert!(left.contains("form-field-content relative"));
        assert!(left.contains("absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none"));
        assert!(left.contains("<svg class=\"icon\"></svg>"));

        let right = FormFieldWithIcon(
            &FormFieldProps::default(),
            html! { svg class="icon" {} },
            "right",
            html! { input {} },
        )
        .into_string();
        assert!(right.contains("absolute right-3 top-1/2 -translate-y-1/2 pointer-events-none"));

        let horizontal =
            HorizontalFormField("Label", "id", "Help", "", true, html! { input {} }).into_string();
        assert!(horizontal.contains("flex flex-row items-start gap-4"));
        assert!(horizontal.contains("for=\"id\""));
        assert!(horizontal.contains("id=\"id-helper\""));
    }
}
