//! Checkbox markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "checkbox",
        name: "Checkbox",
    },
    ComponentInfo {
        family: "unstyled",
        module: "checkbox",
        name: "CheckboxWithLabel",
    },
    ComponentInfo {
        family: "unstyled",
        module: "checkbox",
        name: "CheckboxGroup",
    },
    ComponentInfo {
        family: "unstyled",
        module: "checkbox",
        name: "CheckboxCard",
    },
];

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
/// Validation styling, error-message visibility, and accessible invalid state for a checkbox.
pub struct CheckboxValidation {
    /// Whether to apply error styling and associate the checkbox with its error-message ID.
    pub error: bool,
    /// Whether to render a nonempty error message when `error` is true; enabled by default.
    pub show_error: bool,
    /// Whether assistive technology should treat the field value as invalid.
    pub aria_invalid: bool,
}

impl Default for CheckboxValidation {
    /// Creates the initial property values with `error = false`, `show_error = true`, `aria_invalid = false`.
    fn default() -> Self {
        Self {
            error: false,
            show_error: true,
            aria_invalid: false,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
/// Initial native checked state and optional mixed-state presentation for a checkbox.
pub struct CheckboxSelection {
    /// Initial checked state for the rendered control.
    pub checked: bool,
    /// Whether to emit mixed-state accessibility and the indeterminate-state marker.
    pub indeterminate: bool,
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering checkbox markup.
pub struct CheckboxProps {
    /// Checked and mixed-state settings forwarded to the checkbox input.
    pub selection: CheckboxSelection,
    /// Error styling, error visibility, and invalid-state accessibility settings.
    pub validation: CheckboxValidation,
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Value submitted for this named checkbox when it is checked.
    pub value: String,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
    /// Whether the form control requires a value for submission.
    pub required: bool,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Validation message displayed for an invalid value.
    pub error_message: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// IDs of elements that provide an accessible description.
    pub aria_described_by: String,
}

impl Default for CheckboxProps {
    /// Creates the initial property values with `disabled = false`, `required = false`, `size = shared::SIZE_MD`.
    fn default() -> Self {
        Self {
            selection: CheckboxSelection::default(),
            validation: CheckboxValidation::default(),
            name: String::new(),
            id: String::new(),
            value: String::new(),
            disabled: false,
            required: false,
            size: shared::SIZE_MD,
            error_message: String::new(),
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_label: String::new(),
            aria_described_by: String::new(),
        }
    }
}

impl CheckboxProps {
    #[must_use]
    /// Sets `name` and returns the updated properties. Name used to identify this value in forms or component state.
    pub fn with_name(mut self, value: impl Into<String>) -> Self {
        self.name = value.into();
        self
    }
    #[must_use]
    /// Sets `id` and returns the updated properties. DOM identifier used to associate this element with labels and controls.
    pub fn with_id(mut self, value: impl Into<String>) -> Self {
        self.id = value.into();
        self
    }
    #[must_use]
    /// Sets `value` and returns the updated properties. Current value used to render the component.
    pub fn with_value(mut self, value: impl Into<String>) -> Self {
        self.value = value.into();
        self
    }
    #[must_use]
    /// Sets the initial native checked state and returns the updated properties.
    pub const fn with_checked(mut self, checked: bool) -> Self {
        self.selection.checked = checked;
        self
    }
    #[must_use]
    /// Sets the mixed-state marker and accessibility state, independently of the checked value.
    pub const fn with_indeterminate(mut self, indeterminate: bool) -> Self {
        self.selection.indeterminate = indeterminate;
        self
    }
    #[must_use]
    /// Sets `disabled` and returns the updated properties. Whether the control is rendered in its disabled state.
    pub const fn with_disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }
    #[must_use]
    /// Sets `required` and returns the updated properties. Whether the form control requires a value for submission.
    pub const fn with_required(mut self, required: bool) -> Self {
        self.required = required;
        self
    }
    #[must_use]
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, size: &'static str) -> Self {
        self.size = size;
        self
    }
    #[must_use]
    /// Sets `error_message` and returns the updated properties. Validation message displayed for an invalid value.
    pub fn with_error(mut self, error: bool, message: impl Into<String>) -> Self {
        self.validation.error = error;
        self.error_message = message.into();
        self.validation.aria_invalid = error;
        self
    }
    #[must_use]
    /// Sets `validation.show_error` and returns the updated properties.
    pub const fn with_show_error(mut self, show: bool) -> Self {
        self.validation.show_error = show;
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
    /// Computes classes from `get_size_classes`, `validation`, `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "rounded border-2 border-border text-primary focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 disabled:cursor-not-allowed disabled:opacity-50 transition-all duration-150 cursor-pointer",
            self.get_size_classes(),
            if self.validation.error {
                "border-destructive focus-visible:ring-destructive"
            } else {
                ""
            },
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Computes size classes from `size`.
    pub fn get_size_classes(&self) -> &'static str {
        match self.size {
            shared::SIZE_SM => "h-4 w-4",
            shared::SIZE_LG => "h-6 w-6",
            _ => "h-5 w-5",
        }
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.aria_label.is_empty() {
            attrs.insert("aria-label".to_string(), self.aria_label.clone());
        }
        if !self.aria_described_by.is_empty() {
            attrs.insert(
                "aria-describedby".to_string(),
                self.aria_described_by.clone(),
            );
        }
        if self.validation.aria_invalid {
            attrs.insert("aria-invalid".to_string(), "true".to_string());
        }
        if self.selection.indeterminate {
            attrs.insert("aria-checked".to_string(), "mixed".to_string());
        }
        attrs
    }

    #[must_use]
    /// Returns the checkbox ID followed by `-error`, or an empty string when no ID was supplied.
    pub fn get_error_id(&self) -> String {
        if self.id.is_empty() {
            String::new()
        } else {
            format!("{}-error", self.id)
        }
    }
}

/// Renders `Checkbox` with optional prefix classes before `props.class` without cloning props or attributes.
pub(crate) fn render_checkbox_with_prefixes(
    props: &CheckboxProps,
    prefix_a: &str,
    prefix_b: &str,
) -> Markup {
    let attrs = &props.attributes;
    let class_parts = [
        "rounded border-2 border-border text-primary focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 disabled:cursor-not-allowed disabled:opacity-50 transition-all duration-150 cursor-pointer",
        props.get_size_classes(),
        if props.validation.error {
            "border-destructive focus-visible:ring-destructive"
        } else {
            ""
        },
        prefix_a,
        prefix_b,
        props.class.as_str(),
    ];
    let described_by: Option<std::borrow::Cow<'_, str>> =
        if props.validation.error && !props.id.is_empty() {
            Some(std::borrow::Cow::Owned(format!("{}-error", props.id)))
        } else {
            shared::attr_or(attrs, "aria-describedby", &props.aria_described_by)
                .map(std::borrow::Cow::Borrowed)
        };
    html! {
        input
            type="checkbox"
            name=[shared::optional_attr(&props.name)]
            id=[shared::optional_attr(&props.id)]
            value=[shared::optional_attr(&props.value)]
            class=(shared::render_classes(&class_parts))
            checked[props.selection.checked]
            disabled[props.disabled]
            required[props.required]
            data-indeterminate=[if props.selection.indeterminate { Some("true") } else { None }]
            aria-describedby=[described_by.as_deref()]
            aria-label=[shared::attr_or(attrs, "aria-label", &props.aria_label)]
            aria-invalid=[if props.validation.aria_invalid { Some("true") } else { shared::attr_value(attrs, "aria-invalid") }]
            aria-checked=[if props.selection.indeterminate { Some("mixed") } else { shared::attr_value(attrs, "aria-checked") }]
            data-testid=[shared::attr_value(attrs, "data-testid")]
            data-bind=[shared::attr_value(attrs, "data-bind")]
            data-attr:disabled=[shared::attr_value(attrs, "data-attr:disabled")]
        {}
        @if props.validation.error && props.validation.show_error && !props.error_message.is_empty() {
            p id=(props.get_error_id()) class="mt-1 text-sm text-destructive" role="alert" {
                (&props.error_message)
            }
        }
    }
}

#[must_use]
/// Renders a native checkbox with checked, required, and disabled attributes. Mixed state emits `aria-checked="mixed"` and `data-indeterminate`; enabled error messages appear after the input.
pub fn Checkbox(props: &CheckboxProps) -> Markup {
    render_checkbox_with_prefixes(props, "", "")
}

/// Renders `CheckboxWithLabel` with optional prefix classes before `props.class` without cloning props.
pub(crate) fn render_checkbox_with_label_prefixes(
    props: &CheckboxProps,
    prefix_a: &str,
    prefix_b: &str,
    label: impl Into<String>,
    helper_text: impl Into<String>,
) -> Markup {
    let label = label.into();
    let helper_text = helper_text.into();
    html! {
        div class="flex items-start space-x-2" {
            div class="flex items-center h-5" { (render_checkbox_with_prefixes(props, prefix_a, prefix_b)) }
            div class="flex flex-col" {
                @if !label.is_empty() {
                    label
                        for=[shared::optional_attr(&props.id)]
                        class="text-sm font-medium leading-none peer-disabled:cursor-not-allowed peer-disabled:opacity-70 cursor-pointer"
                    {
                        (&label)
                        @if props.required {
                            span class="text-destructive ml-1" aria-label=(shared::default_strings().input_required_aria_label) {
                                (shared::default_strings().input_required_symbol)
                            }
                        }
                    }
                }
                @if !helper_text.is_empty() && !props.validation.error {
                    p class="text-sm text-muted-foreground mt-1" { (&helper_text) }
                }
            }
        }
    }
}

#[must_use]
/// Renders the checkbox alongside a label and optional helper text, preserving the supplied validation state.
pub fn CheckboxWithLabel(
    props: &CheckboxProps,
    label: impl Into<String>,
    helper_text: impl Into<String>,
) -> Markup {
    render_checkbox_with_label_prefixes(props, "", "", label, helper_text)
}

#[must_use]
/// Groups checkbox markup in a fieldset with a legend and optional helper text.
pub fn CheckboxGroup(
    legend: impl Into<String>,
    helper_text: impl Into<String>,
    required: bool,
    has_error: bool,
    error_message: impl Into<String>,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    let legend = legend.into();
    let helper_text = helper_text.into();
    let error_message = error_message.into();
    html! {
        fieldset class="space-y-3" {
            @if !legend.is_empty() {
                legend class="text-sm font-medium leading-none mb-3" {
                    (&legend)
                    @if required {
                        span class="text-destructive ml-1" aria-label=(shared::default_strings().input_required_aria_label) {
                            (shared::default_strings().input_required_symbol)
                        }
                    }
                }
            }
            @if !helper_text.is_empty() && !has_error {
                p class="text-sm text-muted-foreground mb-3" { (&helper_text) }
            }
            div class="space-y-2" { (children) }
            @if has_error && !error_message.is_empty() {
                p class="text-sm text-destructive mt-2" role="alert" { (&error_message) }
            }
        }
    }
}

/// Renders `CheckboxCard` with optional prefix classes before `props.class` without cloning props.
pub(crate) fn render_checkbox_card_prefixes(
    props: &CheckboxProps,
    prefix_a: &str,
    prefix_b: &str,
    title: impl Into<String>,
    description: impl Into<String>,
) -> Markup {
    let title = title.into();
    let description = description.into();
    html! {
        label
            for=[shared::optional_attr(&props.id)]
            class="relative flex cursor-pointer rounded-lg border border-border p-4 hover:bg-accent/50 transition-colors duration-150"
        {
            div class="flex items-start space-x-3 w-full" {
                div class="flex items-center h-5 mt-0.5" { (render_checkbox_with_prefixes(props, prefix_a, prefix_b)) }
                div class="flex-1" {
                    @if !title.is_empty() {
                        p class="font-medium text-sm" {
                            (&title)
                            @if props.required {
                                span class="text-destructive ml-1" aria-label=(shared::default_strings().input_required_aria_label) {
                                    (shared::default_strings().input_required_symbol)
                                }
                            }
                        }
                    }
                    @if !description.is_empty() {
                        p class="text-sm text-muted-foreground mt-1" { (&description) }
                    }
                }
            }
        }
    }
}

#[must_use]
/// Renders a checkbox beside title and description content inside a bordered card.
pub fn CheckboxCard(
    props: &CheckboxProps,
    title: impl Into<String>,
    description: impl Into<String>,
) -> Markup {
    render_checkbox_card_prefixes(props, "", "", title, description)
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies defaults helpers and attributes match go behavior.
    fn defaults_helpers_and_attributes_match_go_behavior() {
        let props = CheckboxProps::default();
        assert_eq!(props.size, shared::SIZE_MD);
        assert!(props.validation.show_error);
        assert_eq!(props.get_size_classes(), "h-5 w-5");
        assert_eq!(
            CheckboxProps::default()
                .with_size(shared::SIZE_SM)
                .get_size_classes(),
            "h-4 w-4"
        );
        assert_eq!(
            CheckboxProps::default()
                .with_size(shared::SIZE_LG)
                .get_size_classes(),
            "h-6 w-6"
        );
        assert!(
            !CheckboxProps::default()
                .with_show_error(false)
                .validation
                .show_error
        );
        assert_eq!(CheckboxProps::default().get_error_id(), "");

        let props = CheckboxProps::default()
            .with_name("accept")
            .with_id("accept")
            .with_value("yes")
            .with_checked(true)
            .with_indeterminate(true)
            .with_disabled(true)
            .with_required(true)
            .with_error(true, "Bad")
            .with_class("extra")
            .with_aria_label("Accept")
            .with_aria_described_by("external")
            .with_attribute("data-bind", "accept");
        assert!(
            props
                .build_classes()
                .contains("border-destructive focus-visible:ring-destructive extra")
        );
        let attrs = props.build_attributes();
        assert_eq!(attrs.get("aria-label").map(String::as_str), Some("Accept"));
        assert_eq!(
            attrs.get("aria-describedby").map(String::as_str),
            Some("external")
        );
        assert_eq!(attrs.get("aria-invalid").map(String::as_str), Some("true"));
        assert_eq!(attrs.get("aria-checked").map(String::as_str), Some("mixed"));
        assert_eq!(attrs.get("data-bind").map(String::as_str), Some("accept"));
        assert_eq!(props.get_error_id(), "accept-error");
    }

    #[test]
    /// Verifies checkbox renders all boolean aria error and datastar bind variations.
    fn checkbox_renders_all_boolean_aria_error_and_datastar_bind_variations() {
        let html = Checkbox(
            &CheckboxProps::default()
                .with_name("accept")
                .with_id("accept")
                .with_value("<yes>")
                .with_checked(true)
                .with_indeterminate(true)
                .with_disabled(true)
                .with_required(true)
                .with_error(true, "<Bad>")
                .with_attribute("data-testid", "checkbox")
                .with_attribute("data-bind", "accept"),
        )
        .into_string();
        assert!(html.starts_with("<input type=\"checkbox\""));
        assert!(html.contains("name=\"accept\""));
        assert!(html.contains("id=\"accept\""));
        assert!(html.contains("value=\"&lt;yes&gt;\""));
        assert!(html.contains("checked"));
        assert!(html.contains("disabled"));
        assert!(html.contains("required"));
        assert!(html.contains("data-indeterminate=\"true\""));
        assert!(html.contains("aria-describedby=\"accept-error\""));
        assert!(html.contains("aria-invalid=\"true\""));
        assert!(html.contains("aria-checked=\"mixed\""));
        assert!(html.contains("data-bind=\"accept\""));
        assert!(html.contains("<p id=\"accept-error\" class=\"mt-1 text-sm text-destructive\" role=\"alert\">&lt;Bad&gt;</p>"));
    }

    #[test]
    /// Verifies checkbox label group and card render expected html.
    fn checkbox_label_group_and_card_render_expected_html() {
        let props = CheckboxProps::default().with_id("a").with_required(true);
        let labeled = CheckboxWithLabel(&props, "<Label>", "Help").into_string();
        assert!(labeled.contains("for=\"a\""));
        assert!(labeled.contains("&lt;Label&gt;"));
        assert!(labeled.contains("aria-label=\"required\">*</span>"));
        assert!(labeled.contains("<p class=\"text-sm text-muted-foreground mt-1\">Help</p>"));

        let group = CheckboxGroup("Legend", "Help", true, true, "<Error>", html! { input {} })
            .into_string();
        assert!(group.starts_with("<fieldset class=\"space-y-3\">"));
        assert!(group.contains("Legend"));
        assert!(!group.contains(">Help</p>"));
        assert!(group.contains("role=\"alert\">&lt;Error&gt;</p>"));

        let card = CheckboxCard(&props, "Title", "Desc").into_string();
        assert!(card.contains("relative flex cursor-pointer rounded-lg border border-border p-4"));
        assert!(card.contains("<p class=\"font-medium text-sm\">Title"));
        assert!(card.contains("<p class=\"text-sm text-muted-foreground mt-1\">Desc</p>"));
    }
}
