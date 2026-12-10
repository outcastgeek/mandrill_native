//! Selectfield markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "selectfield",
        name: "Select",
    },
    ComponentInfo {
        family: "unstyled",
        module: "selectfield",
        name: "SelectWithGroups",
    },
    ComponentInfo {
        family: "unstyled",
        module: "selectfield",
        name: "SelectWithLabel",
    },
    ComponentInfo {
        family: "unstyled",
        module: "selectfield",
        name: "SelectWithGroupsAndLabel",
    },
];

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Value describing select option in component rendering.
pub struct SelectOption {
    /// Current value used to render the component.
    pub value: String,
    /// Visible label displayed alongside the component's value or control.
    pub label: String,
    /// Whether this item is currently selected.
    pub selected: bool,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
}

impl SelectOption {
    #[must_use]
    /// Constructs this value from the supplied configuration.
    pub fn new(value: impl Into<String>, label: impl Into<String>) -> Self {
        Self {
            value: value.into(),
            label: label.into(),
            ..Self::default()
        }
    }
    #[must_use]
    /// Sets `selected` and returns the updated properties. Whether this item is currently selected.
    pub const fn with_selected(mut self, selected: bool) -> Self {
        self.selected = selected;
        self
    }
    #[must_use]
    /// Sets `disabled` and returns the updated properties. Whether the control is rendered in its disabled state.
    pub const fn with_disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }
}

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Value describing select option group in component rendering.
pub struct SelectOptionGroup {
    /// Visible label displayed alongside the component's value or control.
    pub label: String,
    /// Ordered options rendered by this component.
    pub options: Vec<SelectOption>,
}

impl SelectOptionGroup {
    #[must_use]
    /// Constructs this value from the supplied configuration.
    pub fn new(label: impl Into<String>, options: Vec<SelectOption>) -> Self {
        Self {
            label: label.into(),
            options,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
/// Value describing select input state in component rendering.
pub struct SelectInputState {
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
    /// Whether the form control requires a value for submission.
    pub required: bool,
    /// Whether more than one value can be selected.
    pub multiple: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
/// Value describing select validation in component rendering.
pub struct SelectValidation {
    /// Error content or state displayed by the component.
    pub error: bool,
    /// Whether to display error.
    pub show_error: bool,
    /// Whether assistive technology should treat the field value as invalid.
    pub aria_invalid: bool,
}

impl Default for SelectValidation {
    /// Creates the initial property values with `error = false`, `show_error = true`, `aria_invalid = false`.
    fn default() -> Self {
        Self {
            error: false,
            show_error: true,
            aria_invalid: false,
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering select markup.
pub struct SelectProps {
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Input used when rendering this component.
    pub input: SelectInputState,
    /// Validation configuration used by the form or field.
    pub validation: SelectValidation,
    /// Validation message displayed for an invalid value.
    pub error_message: String,
    /// Prompt displayed while the input has no value.
    pub placeholder: String,
    /// Whether the component stretches to the full width of its container.
    pub full_width: bool,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// IDs of elements that provide an accessible description.
    pub aria_described_by: String,
    /// Autocomplete used when rendering this component.
    pub autocomplete: String,
}

impl Default for SelectProps {
    /// Creates the initial property values with `size = shared::SIZE_MD`, `full_width = false`.
    fn default() -> Self {
        Self {
            name: String::new(),
            id: String::new(),
            size: shared::SIZE_MD,
            input: SelectInputState::default(),
            validation: SelectValidation::default(),
            error_message: String::new(),
            placeholder: String::new(),
            full_width: false,
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_label: String::new(),
            aria_described_by: String::new(),
            autocomplete: String::new(),
        }
    }
}

impl SelectProps {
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
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, value: &'static str) -> Self {
        self.size = value;
        self
    }
    #[must_use]
    /// Sets `input.disabled` and returns the updated properties.
    pub const fn with_disabled(mut self, value: bool) -> Self {
        self.input.disabled = value;
        self
    }
    #[must_use]
    /// Sets `input.required` and returns the updated properties.
    pub const fn with_required(mut self, value: bool) -> Self {
        self.input.required = value;
        self
    }
    #[must_use]
    /// Sets `input.multiple` and returns the updated properties.
    pub const fn with_multiple(mut self, value: bool) -> Self {
        self.input.multiple = value;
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
    pub const fn with_show_error(mut self, value: bool) -> Self {
        self.validation.show_error = value;
        self
    }
    #[must_use]
    /// Sets `placeholder` and returns the updated properties. Prompt displayed while the input has no value.
    pub fn with_placeholder(mut self, value: impl Into<String>) -> Self {
        self.placeholder = value.into();
        self
    }
    #[must_use]
    /// Sets `full_width` and returns the updated properties. Whether the component stretches to the full width of its container.
    pub const fn with_full_width(mut self, value: bool) -> Self {
        self.full_width = value;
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
    /// Sets `autocomplete` and returns the updated properties.
    pub fn with_autocomplete(mut self, value: impl Into<String>) -> Self {
        self.autocomplete = value.into();
        self
    }

    #[must_use]
    /// Computes classes from `size`, `validation`, `full_width`, `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "w-full border-0 bg-transparent focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 disabled:cursor-not-allowed disabled:opacity-50 transition-all duration-150 appearance-none",
            shared::input_size_classes(self.size),
            if self.validation.error {
                "border-destructive focus-visible:ring-destructive"
            } else {
                ""
            },
            if self.full_width { "w-full" } else { "" },
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Computes wrapper classes from `full_width`.
    pub fn build_wrapper_classes(&self) -> String {
        shared::build_classes(&[
            "relative inline-flex items-center",
            if self.full_width { "w-full" } else { "" },
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.autocomplete.is_empty() {
            attrs.insert("autocomplete".to_string(), self.autocomplete.clone());
        }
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
        attrs
    }

    #[must_use]
    /// Returns error id for the current component configuration.
    pub fn get_error_id(&self) -> String {
        if self.id.is_empty() {
            String::new()
        } else {
            format!("{}-error", self.id)
        }
    }
}

/// Computes chevron for the component's markup or client-side bindings.
fn chevron() -> Markup {
    html! {
        div class="absolute right-3 top-1/2 -translate-y-1/2 pointer-events-none text-muted-foreground" {
            svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" {
                polyline points="6 9 12 15 18 9" {}
            }
        }
    }
}

/// Computes `aria-describedby` without cloning `props.attributes`.
fn aria_described_by(props: &SelectProps) -> Option<std::borrow::Cow<'_, str>> {
    if props.validation.error && !props.id.is_empty() {
        Some(std::borrow::Cow::Owned(format!("{}-error", props.id)))
    } else {
        shared::attr_or(
            &props.attributes,
            "aria-describedby",
            &props.aria_described_by,
        )
        .map(std::borrow::Cow::Borrowed)
    }
}

/// Renders select markup with extra prefix classes inserted before `props.class` without cloning `props`.
pub(crate) fn render_select_with_prefix_classes(
    props: &SelectProps,
    prefix_a: &str,
    prefix_b: &str,
    options: &[SelectOption],
) -> Markup {
    let wrapper_classes = [
        "relative inline-flex items-center",
        if props.full_width { "w-full" } else { "" },
    ];
    let class_parts = [
        "w-full border-0 bg-transparent focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 disabled:cursor-not-allowed disabled:opacity-50 transition-all duration-150 appearance-none",
        shared::input_size_classes(props.size),
        if props.validation.error {
            "border-destructive focus-visible:ring-destructive"
        } else {
            ""
        },
        if props.full_width { "w-full" } else { "" },
        prefix_a,
        prefix_b,
        props.class.as_str(),
    ];
    let described_by = aria_described_by(props);
    html! {
        div class=(shared::render_classes(&wrapper_classes)) {
            select
                name=[shared::optional_attr(&props.name)]
                id=[shared::optional_attr(&props.id)]
                class=(shared::render_classes(&class_parts))
                disabled[props.input.disabled]
                required[props.input.required]
                multiple[props.input.multiple]
                aria-describedby=[described_by.as_deref()]
                aria-label=[shared::attr_or(&props.attributes, "aria-label", &props.aria_label)]
                aria-invalid=[if props.validation.aria_invalid { Some("true") } else { shared::attr_value(&props.attributes, "aria-invalid") }]
                autocomplete=[shared::attr_or(&props.attributes, "autocomplete", &props.autocomplete)]
                data-testid=[shared::attr_value(&props.attributes, "data-testid")]
                data-on:change=[shared::attr_value(&props.attributes, "data-on:change")]
            {
                @if !props.placeholder.is_empty() {
                    option value="" disabled selected { (&props.placeholder) }
                }
                @for option in options {
                    option value=(&option.value) selected[option.selected] disabled[option.disabled] {
                        (&option.label)
                    }
                }
            }
            (chevron())
        }
        (error_message(props))
    }
}

#[must_use]
/// Renders select markup. Emits client-side event bindings for its controls.
pub fn Select(props: &SelectProps, options: &[SelectOption]) -> Markup {
    render_select_with_prefix_classes(props, "", "", options)
}

/// Renders select-with-groups markup using extra prefix classes without cloning `props`.
pub(crate) fn render_select_with_groups_with_prefix_classes(
    props: &SelectProps,
    prefix_a: &str,
    prefix_b: &str,
    groups: &[SelectOptionGroup],
) -> Markup {
    let wrapper_classes = [
        "relative inline-flex items-center",
        if props.full_width { "w-full" } else { "" },
    ];
    let class_parts = [
        "w-full border-0 bg-transparent focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 disabled:cursor-not-allowed disabled:opacity-50 transition-all duration-150 appearance-none",
        shared::input_size_classes(props.size),
        if props.validation.error {
            "border-destructive focus-visible:ring-destructive"
        } else {
            ""
        },
        if props.full_width { "w-full" } else { "" },
        prefix_a,
        prefix_b,
        props.class.as_str(),
    ];
    let described_by = aria_described_by(props);
    html! {
        div class=(shared::render_classes(&wrapper_classes)) {
            select
                name=[shared::optional_attr(&props.name)]
                id=[shared::optional_attr(&props.id)]
                class=(shared::render_classes(&class_parts))
                disabled[props.input.disabled]
                required[props.input.required]
                multiple[props.input.multiple]
                aria-describedby=[described_by.as_deref()]
                aria-label=[shared::attr_or(&props.attributes, "aria-label", &props.aria_label)]
                aria-invalid=[if props.validation.aria_invalid { Some("true") } else { shared::attr_value(&props.attributes, "aria-invalid") }]
                autocomplete=[shared::attr_or(&props.attributes, "autocomplete", &props.autocomplete)]
            {
                @if !props.placeholder.is_empty() {
                    option value="" disabled selected { (&props.placeholder) }
                }
                @for group in groups {
                    optgroup label=(&group.label) {
                        @for option in &group.options {
                            option value=(&option.value) selected[option.selected] disabled[option.disabled] {
                                (&option.label)
                            }
                        }
                    }
                }
            }
            (chevron())
        }
        (error_message(props))
    }
}

#[must_use]
/// Renders select with groups markup.
pub fn SelectWithGroups(props: &SelectProps, groups: &[SelectOptionGroup]) -> Markup {
    render_select_with_groups_with_prefix_classes(props, "", "", groups)
}

/// Computes error message for the component's markup or client-side bindings.
fn error_message(props: &SelectProps) -> Markup {
    html! {
        @if props.validation.error && props.validation.show_error && !props.error_message.is_empty() {
            p id=(props.get_error_id()) class="mt-1 text-sm text-destructive" role="alert" {
                (&props.error_message)
            }
        }
    }
}

/// Renders select-with-label markup using extra prefix classes without cloning `props`.
pub(crate) fn render_select_with_label_with_prefix_classes(
    props: &SelectProps,
    prefix_a: &str,
    prefix_b: &str,
    options: &[SelectOption],
    label: &str,
    helper_text: &str,
) -> Markup {
    html! {
        div class="space-y-2" {
            (select_label(props, label))
            (render_select_with_prefix_classes(props, prefix_a, prefix_b, options))
            @if !helper_text.is_empty() && !props.validation.error {
                p class="text-sm text-muted-foreground" { (helper_text) }
            }
        }
    }
}

#[must_use]
/// Renders select with label markup.
pub fn SelectWithLabel(
    props: &SelectProps,
    options: &[SelectOption],
    label: impl Into<String>,
    helper_text: impl Into<String>,
) -> Markup {
    let label = label.into();
    let helper_text = helper_text.into();
    render_select_with_label_with_prefix_classes(props, "", "", options, &label, &helper_text)
}

/// Renders select-with-groups-and-label markup using extra prefix classes without cloning `props`.
pub(crate) fn render_select_with_groups_and_label_with_prefix_classes(
    props: &SelectProps,
    prefix_a: &str,
    prefix_b: &str,
    groups: &[SelectOptionGroup],
    label: &str,
    helper_text: &str,
) -> Markup {
    html! {
        div class="space-y-2" {
            (select_label(props, label))
            (render_select_with_groups_with_prefix_classes(props, prefix_a, prefix_b, groups))
            @if !helper_text.is_empty() && !props.validation.error {
                p class="text-sm text-muted-foreground" { (helper_text) }
            }
        }
    }
}

#[must_use]
/// Renders select with groups and label markup.
pub fn SelectWithGroupsAndLabel(
    props: &SelectProps,
    groups: &[SelectOptionGroup],
    label: impl Into<String>,
    helper_text: impl Into<String>,
) -> Markup {
    let label = label.into();
    let helper_text = helper_text.into();
    render_select_with_groups_and_label_with_prefix_classes(
        props,
        "",
        "",
        groups,
        &label,
        &helper_text,
    )
}

/// Computes select label for the component's markup or client-side bindings.
fn select_label(props: &SelectProps, label: &str) -> Markup {
    html! {
        @if !label.is_empty() {
            label
                for=[shared::optional_attr(&props.id)]
                class="text-sm font-medium leading-none peer-disabled:cursor-not-allowed peer-disabled:opacity-70"
            {
                (label)
                @if props.input.required {
                    span class="text-destructive ml-1" aria-label=(shared::default_strings().input_required_aria_label) {
                        (shared::default_strings().input_required_symbol)
                    }
                }
            }
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies defaults helpers and attrs match go behavior.
    fn defaults_helpers_and_attrs_match_go_behavior() {
        let props = SelectProps::default();
        assert_eq!(props.size, shared::SIZE_MD);
        assert!(props.validation.show_error);
        assert!(!props.full_width);
        assert_eq!(
            props.build_wrapper_classes(),
            "relative inline-flex items-center"
        );
        assert!(
            props
                .build_classes()
                .contains(shared::input_size_classes(shared::SIZE_MD))
        );
        assert!(
            !SelectProps::default()
                .with_show_error(false)
                .validation
                .show_error
        );
        assert_eq!(SelectProps::default().get_error_id(), "");
        let props = SelectProps::default()
            .with_name("country")
            .with_id("country")
            .with_size(shared::SIZE_LG)
            .with_disabled(true)
            .with_required(true)
            .with_multiple(true)
            .with_error(true, "Bad")
            .with_full_width(true)
            .with_class("extra")
            .with_aria_label("Country")
            .with_aria_described_by("help")
            .with_autocomplete("country")
            .with_attribute("data-on:change", "$country = evt.target.value");
        assert_eq!(
            props.build_wrapper_classes(),
            "relative inline-flex items-center w-full"
        );
        assert!(
            props
                .build_classes()
                .contains("border-destructive focus-visible:ring-destructive w-full extra")
        );
        let attrs = props.build_attributes();
        assert_eq!(
            attrs.get("autocomplete").map(String::as_str),
            Some("country")
        );
        assert_eq!(attrs.get("aria-label").map(String::as_str), Some("Country"));
        assert_eq!(
            attrs.get("aria-describedby").map(String::as_str),
            Some("help")
        );
        assert_eq!(attrs.get("aria-invalid").map(String::as_str), Some("true"));
        assert_eq!(props.get_error_id(), "country-error");
    }

    #[test]
    /// Verifies select renders options chevron error and label variations.
    fn select_renders_options_chevron_error_and_label_variations() {
        let props = SelectProps::default()
            .with_name("country")
            .with_id("country")
            .with_placeholder("<Pick>")
            .with_required(true)
            .with_error(true, "<Bad>")
            .with_attribute("data-testid", "select")
            .with_attribute("data-on:change", "$country = evt.target.value");
        let options = vec![
            SelectOption::new("ca", "<Canada>").with_selected(true),
            SelectOption::new("us", "USA").with_disabled(true),
        ];
        let html = Select(&props, &options).into_string();
        assert!(html.starts_with("<div class=\"relative inline-flex items-center\">"));
        assert!(html.contains("<select "));
        assert!(html.contains("name=\"country\""));
        assert!(html.contains("id=\"country\""));
        assert!(html.contains("required"));
        assert!(html.contains("aria-describedby=\"country-error\""));
        assert!(html.contains("data-on:change=\"$country = evt.target.value\""));
        assert!(html.contains("<option value=\"\" disabled selected>&lt;Pick&gt;</option>"));
        assert!(html.contains("<option value=\"ca\" selected>&lt;Canada&gt;</option>"));
        assert!(html.contains("<option value=\"us\" disabled>USA</option>"));
        assert!(html.contains("<polyline points=\"6 9 12 15 18 9\"></polyline>"));
        assert!(html.contains("<p id=\"country-error\" class=\"mt-1 text-sm text-destructive\" role=\"alert\">&lt;Bad&gt;</p>"));

        let labeled = SelectWithLabel(&props, &options, "<Country>", "Hidden").into_string();
        assert!(labeled.contains("<label for=\"country\""));
        assert!(labeled.contains("&lt;Country&gt;"));
        assert!(labeled.contains("aria-label=\"required\">*</span>"));
        assert!(!labeled.contains(">Hidden</p>"));
    }

    #[test]
    /// Verifies select with groups and label renders optgroups and helper.
    fn select_with_groups_and_label_renders_optgroups_and_helper() {
        let props = SelectProps::default()
            .with_id("state")
            .with_name("state")
            .with_placeholder("Pick");
        let groups = vec![SelectOptionGroup::new(
            "North",
            vec![
                SelectOption::new("on", "Ontario"),
                SelectOption::new("qc", "Quebec").with_disabled(true),
            ],
        )];
        let html = SelectWithGroups(&props, &groups).into_string();
        assert!(html.contains("<optgroup label=\"North\">"));
        assert!(html.contains("<option value=\"on\">Ontario</option>"));
        assert!(html.contains("<option value=\"qc\" disabled>Quebec</option>"));

        let labeled =
            SelectWithGroupsAndLabel(&props, &groups, "State", "Choose one").into_string();
        assert!(labeled.starts_with("<div class=\"space-y-2\">"));
        assert!(labeled.contains("<label for=\"state\""));
        assert!(labeled.contains("<p class=\"text-sm text-muted-foreground\">Choose one</p>"));
    }
}
