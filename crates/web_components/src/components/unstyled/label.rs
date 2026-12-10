//! Label markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "label",
        name: "Label",
    },
    ComponentInfo {
        family: "unstyled",
        module: "label",
        name: "LabelWithHelperText",
    },
    ComponentInfo {
        family: "unstyled",
        module: "label",
        name: "FormField",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering label markup.
pub struct LabelProps {
    /// DOM identifier for the for element or controlled region.
    pub for_id: String,
    /// Whether the form control requires a value for submission.
    pub required: bool,
    /// Whether to display the optional-field indication.
    pub optional: bool,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
}

impl Default for LabelProps {
    /// Creates the initial property values with `required = false`, `optional = false`, `size = shared::SIZE_MD`.
    fn default() -> Self {
        Self {
            for_id: String::new(),
            required: false,
            optional: false,
            size: shared::SIZE_MD,
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_label: String::new(),
        }
    }
}

impl LabelProps {
    #[must_use]
    /// Sets `for_id` and returns the updated properties.
    pub fn with_for(mut self, for_id: impl Into<String>) -> Self {
        self.for_id = for_id.into();
        self
    }

    #[must_use]
    /// Sets `required`, `optional` and returns the updated properties.
    pub const fn with_required(mut self, required: bool) -> Self {
        self.required = required;
        if required {
            self.optional = false;
        }
        self
    }

    #[must_use]
    /// Sets `optional`, `required` and returns the updated properties.
    pub const fn with_optional(mut self, optional: bool) -> Self {
        self.optional = optional;
        if optional {
            self.required = false;
        }
        self
    }

    #[must_use]
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, size: &'static str) -> Self {
        self.size = size;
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
    /// Sets `aria_label` and returns the updated properties. Accessible name supplied to assistive technology.
    pub fn with_aria_label(mut self, aria_label: impl Into<String>) -> Self {
        self.aria_label = aria_label.into();
        self
    }

    #[must_use]
    /// Computes size classes from `size`.
    pub fn size_classes(&self) -> &'static str {
        match self.size {
            shared::SIZE_SM => "text-xs",
            shared::SIZE_LG => "text-base",
            _ => "text-sm",
        }
    }

    #[must_use]
    /// Computes classes from `size_classes`, `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "font-medium leading-none peer-disabled:cursor-not-allowed peer-disabled:opacity-70",
            self.size_classes(),
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.aria_label.is_empty() {
            attrs.insert("aria-label".to_string(), self.aria_label.clone());
        }
        attrs
    }
}

#[must_use]
/// Renders label markup.
pub fn Label(props: &LabelProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children = children.borrow();
    let attrs = &props.attributes;
    html! {
        label
            for=[shared::optional_attr(&props.for_id)]
            class=(shared::render_classes(&[
                "font-medium leading-none peer-disabled:cursor-not-allowed peer-disabled:opacity-70",
                props.size_classes(),
                props.class.as_str(),
            ]))
            id=[shared::attr_value(attrs, "id")]
            title=[shared::attr_value(attrs, "title")]
            aria-label=[shared::attr_or(attrs, "aria-label", &props.aria_label)]
            data-show=[shared::attr_value(attrs, "data-show")]
        {
            (children)
            @if props.required {
                span class="text-destructive ml-1" aria-label=(shared::default_strings().input_required_aria_label) {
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

#[must_use]
/// Renders label with helper text markup.
pub fn LabelWithHelperText(props: &LabelProps, helper_text: &str, children: Markup) -> Markup {
    html! {
        div class="space-y-1" {
            (Label(props, children))
            @if !helper_text.is_empty() {
                p class="text-xs text-muted-foreground font-normal" {
                    (helper_text)
                }
            }
        }
    }
}

#[must_use]
/// Renders form field markup.
pub fn FormField(
    props: &LabelProps,
    helper_text: &str,
    error_message: &str,
    show_error: bool,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    html! {
        div class="space-y-2" {
            @if !helper_text.is_empty() {
                (LabelWithHelperText(props, helper_text, children.clone()))
            } @else {
                (Label(props, children.clone()))
            }
            div class="field-content" {
                (children)
            }
            @if show_error && !error_message.is_empty() {
                p class="text-sm text-destructive" role="alert" {
                    (error_message)
                }
            }
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    /// Supported sizes exercised by the rendering contract checks.
    const SIZES: &[(&str, &str)] = &[
        (shared::SIZE_SM, "text-xs"),
        (shared::SIZE_MD, "text-sm"),
        (shared::SIZE_LG, "text-base"),
        (shared::SIZE_XL, "text-sm"),
    ];

    #[test]
    /// Verifies default props match go defaults.
    fn default_props_match_go_defaults() {
        let props = LabelProps::default();
        assert_eq!(props.size, shared::SIZE_MD);
        assert!(!props.required);
        assert!(!props.optional);
        assert!(props.for_id.is_empty());
    }

    #[test]
    /// Verifies required and optional builders are mutually exclusive.
    fn required_and_optional_builders_are_mutually_exclusive() {
        let required = LabelProps::default()
            .with_optional(true)
            .with_required(true);
        assert!(required.required);
        assert!(!required.optional);

        let optional = LabelProps::default()
            .with_required(true)
            .with_optional(true);
        assert!(optional.optional);
        assert!(!optional.required);
    }

    #[test]
    /// Verifies helper classes and attributes cover sizes and aria.
    fn helper_classes_and_attributes_cover_sizes_and_aria() {
        for &(size, expected) in SIZES {
            let props = LabelProps::default()
                .with_size(size)
                .with_class("custom")
                .with_aria_label("Name")
                .with_attribute("data-show", "$visible");
            assert_eq!(props.size_classes(), expected);
            assert!(props.build_classes().contains(expected));
            assert!(props.build_classes().contains("custom"));
            let attrs = props.build_attributes();
            assert_eq!(attrs.get("aria-label"), Some(&"Name".to_string()));
            assert_eq!(attrs.get("data-show"), Some(&"$visible".to_string()));
        }
    }

    #[test]
    /// Verifies label renders for required optional and escaped children.
    fn label_renders_for_required_optional_and_escaped_children() {
        let required = Label(
            &LabelProps::default()
                .with_for("email")
                .with_required(true)
                .with_attribute("title", "\"Email\" & label"),
            html! { "<Email>" },
        )
        .into_string();
        assert!(required.starts_with(r#"<label for="email" class=""#));
        assert!(required.contains(r#"title="&quot;Email&quot; &amp; label""#));
        assert!(required.contains("&lt;Email&gt;"));
        assert!(
            required
                .contains(r#"<span class="text-destructive ml-1" aria-label="required">*</span>"#)
        );
        assert!(!required.contains("(optional)"));

        let optional =
            Label(&LabelProps::default().with_optional(true), html! { "Name" }).into_string();
        assert!(
            optional.contains(
                r#"<span class="text-muted-foreground ml-1 font-normal">(optional)</span>"#
            )
        );
        assert!(!optional.contains("text-destructive ml-1"));
    }

    #[test]
    /// Verifies label with helper text renders helper only when present.
    fn label_with_helper_text_renders_helper_only_when_present() {
        let with_helper =
            LabelWithHelperText(&LabelProps::default(), "Helpful", html! { "Label" }).into_string();
        assert!(with_helper.starts_with(r#"<div class="space-y-1"><label "#));
        assert!(
            with_helper
                .contains(r#"<p class="text-xs text-muted-foreground font-normal">Helpful</p>"#)
        );

        let without_helper =
            LabelWithHelperText(&LabelProps::default(), "", html! { "Label" }).into_string();
        assert!(!without_helper.contains("<p "));
    }

    #[test]
    /// Verifies form field renders helper error and repeated children combinations.
    fn form_field_renders_helper_error_and_repeated_children_combinations() {
        for helper_text in ["", "Help"] {
            for show_error in [false, true] {
                let html = FormField(
                    &LabelProps::default(),
                    helper_text,
                    "Invalid",
                    show_error,
                    html! { "Field" },
                )
                .into_string();

                assert!(html.starts_with(r#"<div class="space-y-2">"#));
                assert_eq!(html.matches("Field").count(), 2);
                assert_eq!(html.contains("Help"), !helper_text.is_empty());
                assert_eq!(
                    html.contains(
                        r#"<p class="text-sm text-destructive" role="alert">Invalid</p>"#
                    ),
                    show_error
                );
            }
        }
    }
}
