//! Radio markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, Render, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "radio",
        name: "Radio",
    },
    ComponentInfo {
        family: "unstyled",
        module: "radio",
        name: "RadioWithLabel",
    },
    ComponentInfo {
        family: "unstyled",
        module: "radio",
        name: "RadioGroup",
    },
    ComponentInfo {
        family: "unstyled",
        module: "radio",
        name: "RadioCard",
    },
    ComponentInfo {
        family: "unstyled",
        module: "radio",
        name: "RadioCardRich",
    },
    ComponentInfo {
        family: "unstyled",
        module: "radio",
        name: "RadioGroupCards",
    },
];

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Value describing radio option in component rendering.
pub struct RadioOption {
    /// Current value used to render the component.
    pub value: String,
    /// Visible label displayed alongside the component's value or control.
    pub label: String,
    /// Label html used when rendering this component.
    pub label_html: String,
    /// Initial checked state for the rendered control.
    pub checked: bool,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
    /// Displayed help text.
    pub help_text: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl RadioOption {
    #[must_use]
    /// Sets `value` and returns the updated properties. Current value used to render the component.
    pub fn with_value(mut self, value: impl Into<String>) -> Self {
        self.value = value.into();
        self
    }
    #[must_use]
    /// Sets `label` and returns the updated properties. Visible label displayed alongside the component's value or control.
    pub fn with_label(mut self, label: impl Into<String>) -> Self {
        self.label = label.into();
        self
    }
    #[must_use]
    /// Sets `label_html` and returns the updated properties.
    pub fn with_label_html(mut self, html: impl Into<String>) -> Self {
        self.label_html = html.into();
        self
    }
    #[must_use]
    /// Sets `checked` and returns the updated properties. Initial checked state for the rendered control.
    pub const fn with_checked(mut self, checked: bool) -> Self {
        self.checked = checked;
        self
    }
    #[must_use]
    /// Sets `disabled` and returns the updated properties. Whether the control is rendered in its disabled state.
    pub const fn with_disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }
    #[must_use]
    /// Sets `help_text` and returns the updated properties.
    pub fn with_help_text(mut self, text: impl Into<String>) -> Self {
        self.help_text = text.into();
        self
    }
    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
/// Value describing radio validation in component rendering.
pub struct RadioValidation {
    /// Error content or state displayed by the component.
    pub error: bool,
    /// Whether assistive technology should treat the field value as invalid.
    pub aria_invalid: bool,
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering radio markup.
pub struct RadioProps {
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Current value used to render the component.
    pub value: String,
    /// Initial checked state for the rendered control.
    pub checked: bool,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
    /// Whether the form control requires a value for submission.
    pub required: bool,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Validation configuration used by the form or field.
    pub validation: RadioValidation,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// IDs of elements that provide an accessible description.
    pub aria_described_by: String,
}

impl Default for RadioProps {
    /// Creates the initial property values with `checked = false`, `disabled = false`, `required = false`, `size = shared::SIZE_MD`.
    fn default() -> Self {
        Self {
            name: String::new(),
            id: String::new(),
            value: String::new(),
            checked: false,
            disabled: false,
            required: false,
            size: shared::SIZE_MD,
            validation: RadioValidation::default(),
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_label: String::new(),
            aria_described_by: String::new(),
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering radio group markup.
pub struct RadioGroupProps {
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// Whether the form control requires a value for submission.
    pub required: bool,
    /// Error content or state displayed by the component.
    pub error: bool,
    /// Validation message displayed for an invalid value.
    pub error_message: String,
    /// Axis along which the component lays out its content.
    pub orientation: &'static str,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
}

impl Default for RadioGroupProps {
    /// Creates the initial property values with `required = false`, `error = false`, `size = shared::SIZE_MD`.
    fn default() -> Self {
        Self {
            name: String::new(),
            required: false,
            error: false,
            error_message: String::new(),
            orientation: "vertical",
            size: shared::SIZE_MD,
            class: String::new(),
        }
    }
}

impl RadioProps {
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
    /// Sets `checked` and returns the updated properties. Initial checked state for the rendered control.
    pub const fn with_checked(mut self, checked: bool) -> Self {
        self.checked = checked;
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
    /// Sets `validation.error` and returns the updated properties.
    pub const fn with_error(mut self, error: bool) -> Self {
        self.validation.error = error;
        self.validation.aria_invalid = error;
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
            "rounded-full border-2 border-border text-primary focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 disabled:cursor-not-allowed disabled:opacity-50 transition-all duration-150 cursor-pointer",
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
        attrs
    }
}

impl RadioGroupProps {
    #[must_use]
    /// Sets `name` and returns the updated properties. Name used to identify this value in forms or component state.
    pub fn with_name(mut self, value: impl Into<String>) -> Self {
        self.name = value.into();
        self
    }
    #[must_use]
    /// Sets `required` and returns the updated properties. Whether the form control requires a value for submission.
    pub const fn with_required(mut self, required: bool) -> Self {
        self.required = required;
        self
    }
    #[must_use]
    /// Sets `error`, `error_message` and returns the updated properties.
    pub fn with_error(mut self, error: bool, message: impl Into<String>) -> Self {
        self.error = error;
        self.error_message = message.into();
        self
    }
    #[must_use]
    /// Sets `orientation` and returns the updated properties. Axis along which the component lays out its content.
    pub const fn with_orientation(mut self, orientation: &'static str) -> Self {
        self.orientation = orientation;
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
    /// Computes orientation classes from `orientation`.
    pub fn get_orientation_classes(&self) -> &'static str {
        if self.orientation == "horizontal" {
            "flex flex-wrap gap-4"
        } else {
            "space-y-2"
        }
    }
}

/// Renders radio markup with extra prefix classes inserted before `props.class` without cloning `props`.
pub(crate) fn render_radio_with_prefix_classes(
    props: &RadioProps,
    prefix_a: &str,
    prefix_b: &str,
) -> Markup {
    let class_parts = [
        "rounded-full border-2 border-border text-primary focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 disabled:cursor-not-allowed disabled:opacity-50 transition-all duration-150 cursor-pointer",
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
    html! {
        input
            type="radio"
            name=[shared::optional_attr(&props.name)]
            id=[shared::optional_attr(&props.id)]
            value=[shared::optional_attr(&props.value)]
            class=(shared::render_classes(&class_parts))
            checked[props.checked]
            disabled[props.disabled]
            required[props.required]
            aria-label=[shared::attr_or(&props.attributes, "aria-label", &props.aria_label)]
            aria-describedby=[shared::attr_or(&props.attributes, "aria-describedby", &props.aria_described_by)]
            aria-invalid=[if props.validation.aria_invalid { Some("true") } else { shared::attr_value(&props.attributes, "aria-invalid") }]
            data-testid=[shared::attr_value(&props.attributes, "data-testid")]
            data-on:change=[shared::attr_value(&props.attributes, "data-on:change")]
        {}
    }
}

#[must_use]
/// Renders radio markup. Emits client-side event bindings for its controls.
pub fn Radio(props: &RadioProps) -> Markup {
    render_radio_with_prefix_classes(props, "", "")
}

/// Renders radio with label markup using extra prefix classes without cloning `props`.
pub(crate) fn render_radio_with_label_with_prefix_classes(
    props: &RadioProps,
    prefix_a: &str,
    prefix_b: &str,
    label: &str,
    helper_text: &str,
) -> Markup {
    html! {
        div class="flex items-start space-x-2" {
            div class="flex items-center h-5" { (render_radio_with_prefix_classes(props, prefix_a, prefix_b)) }
            div class="flex flex-col" {
                @if !label.is_empty() {
                    label
                        for=[shared::optional_attr(&props.id)]
                        class="text-sm font-medium leading-none peer-disabled:cursor-not-allowed peer-disabled:opacity-70 cursor-pointer"
                    {
                        (label)
                        @if props.required {
                            span class="text-destructive ml-1" aria-label=(shared::default_strings().input_required_aria_label) {
                                (shared::default_strings().input_required_symbol)
                            }
                        }
                    }
                }
                @if !helper_text.is_empty() {
                    p class="text-sm text-muted-foreground mt-1" { (helper_text) }
                }
            }
        }
    }
}

#[must_use]
/// Renders radio with label markup.
pub fn RadioWithLabel(
    props: &RadioProps,
    label: impl Into<String>,
    helper_text: impl Into<String>,
) -> Markup {
    let label = label.into();
    let helper_text = helper_text.into();
    render_radio_with_label_with_prefix_classes(props, "", "", &label, &helper_text)
}

/// Computes option props for the component's markup or client-side bindings.
fn option_props(group: &RadioGroupProps, option: &RadioOption) -> RadioProps {
    RadioProps::default()
        .with_name(&group.name)
        .with_id(format!("{}-{}", group.name, option.value))
        .with_value(&option.value)
        .with_checked(option.checked)
        .with_disabled(option.disabled)
        .with_required(group.required)
        .with_size(group.size)
        .with_error(group.error)
        .with_attribute(
            "data-on:change",
            shared::attr_value(&option.attributes, "data-on:change").unwrap_or(""),
        )
}

#[must_use]
/// Renders radio group markup.
pub fn RadioGroup(
    group: &RadioGroupProps,
    legend: impl Into<String>,
    helper_text: impl Into<String>,
    options: &[RadioOption],
) -> Markup {
    let legend = legend.into();
    let helper_text = helper_text.into();
    html! {
        fieldset class="space-y-3" {
            (group_heading(group.required, &legend, &helper_text, group.error))
            div class=(group.get_orientation_classes()) {
                @for option in options {
                    (RadioWithLabel(&option_props(group, option), &option.label, &option.help_text))
                }
            }
            (group_error(group))
        }
    }
}

/// Computes group heading for the component's markup or client-side bindings.
fn group_heading(required: bool, legend: &str, helper_text: &str, has_error: bool) -> Markup {
    html! {
        @if !legend.is_empty() {
            legend class="text-sm font-medium leading-none mb-3" {
                (legend)
                @if required {
                    span class="text-destructive ml-1" aria-label=(shared::default_strings().input_required_aria_label) {
                        (shared::default_strings().input_required_symbol)
                    }
                }
            }
        }
        @if !helper_text.is_empty() && !has_error {
            p class="text-sm text-muted-foreground mb-3" { (helper_text) }
        }
    }
}

/// Computes group error for the component's markup or client-side bindings.
fn group_error(group: &RadioGroupProps) -> Markup {
    html! {
        @if group.error && !group.error_message.is_empty() {
            p class="text-sm text-destructive mt-2" role="alert" { (&group.error_message) }
        }
    }
}

/// Renders radio card markup using extra prefix classes without cloning `props`.
pub(crate) fn render_radio_card_with_prefix_classes(
    props: &RadioProps,
    prefix_a: &str,
    prefix_b: &str,
    title: &str,
    description: &str,
) -> Markup {
    html! {
        label
            for=[shared::optional_attr(&props.id)]
            class="relative flex cursor-pointer rounded-lg border border-border p-4 hover:bg-accent/50 transition-colors duration-150"
        {
            div class="flex items-start space-x-3 w-full" {
                div class="flex items-center h-5 mt-0.5" { (render_radio_with_prefix_classes(props, prefix_a, prefix_b)) }
                div class="flex-1" {
                    @if !title.is_empty() {
                        p class="font-medium text-sm" {
                            (title)
                            @if props.required {
                                span class="text-destructive ml-1" aria-label=(shared::default_strings().input_required_aria_label) {
                                    (shared::default_strings().input_required_symbol)
                                }
                            }
                        }
                    }
                    @if !description.is_empty() {
                        p class="text-sm text-muted-foreground mt-1" { (description) }
                    }
                }
            }
        }
    }
}

#[must_use]
/// Renders radio card markup.
pub fn RadioCard(
    props: &RadioProps,
    title: impl Into<String>,
    description: impl Into<String>,
) -> Markup {
    let title = title.into();
    let description = description.into();
    render_radio_card_with_prefix_classes(props, "", "", &title, &description)
}

/// Value describing raw html in component rendering.
struct RawHtml<'a>(/** Borrowed properties rendered by this adapter. */ &'a str);

impl Render for RawHtml<'_> {
    /// Appends the component's HTML representation to the supplied output buffer.
    fn render_to(&self, output: &mut String) {
        output.push_str(self.0);
    }
}

#[must_use]
/// Renders radio card rich markup.
pub fn RadioCardRich(
    props: &RadioProps,
    label_html: impl Into<String>,
    description_html: impl Into<String>,
) -> Markup {
    let label_html = label_html.into();
    let description_html = description_html.into();
    html! {
        label
            for=[shared::optional_attr(&props.id)]
            class="relative flex cursor-pointer rounded-lg border border-border p-4 hover:bg-accent/50 transition-colors duration-150 has-[:checked]:border-primary has-[:checked]:bg-primary/5"
        {
            div class="flex items-start space-x-3 w-full" {
                div class="flex items-center h-5 mt-0.5" { (Radio(props)) }
                div class="flex-1 prose prose-sm dark:prose-invert max-w-none rich-content [&>p]:m-0 [&>pre]:my-1" data-rich-content="true" {
                    @if !label_html.is_empty() {
                        (RawHtml(&label_html))
                    }
                    @if !description_html.is_empty() {
                        div class="text-muted-foreground mt-1" {
                            (RawHtml(&description_html))
                        }
                    }
                }
            }
        }
    }
}

#[must_use]
/// Renders radio group cards markup.
pub fn RadioGroupCards(
    group: &RadioGroupProps,
    legend: impl Into<String>,
    helper_text: impl Into<String>,
    options: &[RadioOption],
) -> Markup {
    let legend = legend.into();
    let helper_text = helper_text.into();
    html! {
        fieldset class="space-y-3" {
            (group_heading(group.required, &legend, &helper_text, group.error))
            div class="space-y-2" {
                @for option in options {
                    @if !option.label_html.is_empty() {
                        (RadioCardRich(&option_props(group, option), &option.label_html, &option.help_text))
                    } @else {
                        (RadioCard(&option_props(group, option), &option.label, &option.help_text))
                    }
                }
            }
            (group_error(group))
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
        assert_eq!(RadioProps::default().size, shared::SIZE_MD);
        assert_eq!(RadioGroupProps::default().orientation, "vertical");
        assert_eq!(
            RadioGroupProps::default().get_orientation_classes(),
            "space-y-2"
        );
        assert_eq!(
            RadioGroupProps::default()
                .with_orientation("horizontal")
                .get_orientation_classes(),
            "flex flex-wrap gap-4"
        );
        let group_builder = RadioGroupProps::default()
            .with_size(shared::SIZE_LG)
            .with_class("group-extra");
        assert_eq!(group_builder.size, shared::SIZE_LG);
        assert_eq!(group_builder.class, "group-extra");
        assert_eq!(RadioProps::default().get_size_classes(), "h-5 w-5");
        assert_eq!(
            RadioProps::default()
                .with_size(shared::SIZE_SM)
                .get_size_classes(),
            "h-4 w-4"
        );
        assert_eq!(
            RadioProps::default()
                .with_size(shared::SIZE_LG)
                .get_size_classes(),
            "h-6 w-6"
        );

        let props = RadioProps::default()
            .with_name("plan")
            .with_id("plan-basic")
            .with_value("basic")
            .with_checked(true)
            .with_disabled(true)
            .with_required(true)
            .with_error(true)
            .with_class("extra")
            .with_aria_label("Plan")
            .with_aria_described_by("help")
            .with_attribute("data-on:change", "$plan = 'basic'");
        assert!(
            props
                .build_classes()
                .contains("border-destructive focus-visible:ring-destructive extra")
        );
        let attrs = props.build_attributes();
        assert_eq!(attrs.get("aria-label").map(String::as_str), Some("Plan"));
        assert_eq!(
            attrs.get("aria-describedby").map(String::as_str),
            Some("help")
        );
        assert_eq!(attrs.get("aria-invalid").map(String::as_str), Some("true"));
        assert_eq!(
            attrs.get("data-on:change").map(String::as_str),
            Some("$plan = 'basic'")
        );
    }

    #[test]
    /// Verifies radio renders input and label variations.
    fn radio_renders_input_and_label_variations() {
        let props = RadioProps::default()
            .with_name("plan")
            .with_id("plan-basic")
            .with_value("<basic>")
            .with_checked(true)
            .with_disabled(true)
            .with_required(true)
            .with_error(true)
            .with_attribute("data-testid", "radio")
            .with_attribute("data-on:change", "$plan = 'basic'");
        let html = Radio(&props).into_string();
        assert!(html.starts_with("<input type=\"radio\""));
        assert!(html.contains("name=\"plan\""));
        assert!(html.contains("id=\"plan-basic\""));
        assert!(html.contains("value=\"&lt;basic&gt;\""));
        assert!(html.contains("checked"));
        assert!(html.contains("disabled"));
        assert!(html.contains("required"));
        assert!(html.contains("aria-invalid=\"true\""));
        assert!(html.contains("data-on:change=\"$plan = 'basic'\""));

        let labeled = RadioWithLabel(&props, "<Basic>", "Help").into_string();
        assert!(labeled.contains("for=\"plan-basic\""));
        assert!(labeled.contains("&lt;Basic&gt;"));
        assert!(labeled.contains("aria-label=\"required\">*</span>"));
        assert!(labeled.contains("<p class=\"text-sm text-muted-foreground mt-1\">Help</p>"));
    }

    #[test]
    /// Verifies groups and cards render options errors raw html and datastar attrs.
    fn groups_and_cards_render_options_errors_raw_html_and_datastar_attrs() {
        let group = RadioGroupProps::default()
            .with_name("plan")
            .with_required(true)
            .with_error(true, "<Required>")
            .with_orientation("horizontal");
        let options = vec![
            RadioOption::default()
                .with_value("a")
                .with_label("A")
                .with_checked(true)
                .with_attribute("data-on:change", "$plan = 'a'"),
            RadioOption::default()
                .with_value("b")
                .with_label("B")
                .with_disabled(true)
                .with_help_text("Help B"),
        ];
        let html = RadioGroup(&group, "Legend", "Hidden help", &options).into_string();
        assert!(html.starts_with("<fieldset class=\"space-y-3\">"));
        assert!(html.contains("Legend"));
        assert!(!html.contains("Hidden help"));
        assert!(html.contains("class=\"flex flex-wrap gap-4\""));
        assert!(html.contains("id=\"plan-a\""));
        assert!(html.contains("data-on:change=\"$plan = 'a'\""));
        assert!(html.contains("role=\"alert\">&lt;Required&gt;</p>"));

        let card = RadioCard(
            &RadioProps::default().with_id("x").with_required(true),
            "Title",
            "Desc",
        )
        .into_string();
        assert!(card.contains("relative flex cursor-pointer rounded-lg border border-border p-4"));
        assert!(card.contains("<p class=\"font-medium text-sm\">Title"));
        assert!(card.contains("<p class=\"text-sm text-muted-foreground mt-1\">Desc</p>"));

        let rich = RadioCardRich(
            &RadioProps::default().with_id("rich"),
            "<strong>Raw</strong>",
            "<em>Desc</em>",
        )
        .into_string();
        assert!(rich.contains("data-rich-content=\"true\""));
        assert!(rich.contains("<strong>Raw</strong>"));
        assert!(rich.contains("<div class=\"text-muted-foreground mt-1\"><em>Desc</em></div>"));

        let card_group = RadioGroupCards(
            &RadioGroupProps::default().with_name("card"),
            "Cards",
            "Pick one",
            &[RadioOption::default()
                .with_value("x")
                .with_label_html("<strong>X</strong>")
                .with_help_text("<em>Y</em>")],
        )
        .into_string();
        assert!(card_group.contains("<strong>X</strong>"));
        assert!(card_group.contains("<em>Y</em>"));

        let plain_card_group = RadioGroupCards(
            &RadioGroupProps::default().with_name("cards"),
            "Cards",
            "",
            &[RadioOption::default()
                .with_value("plain")
                .with_label("Plain")],
        )
        .into_string();
        assert!(plain_card_group.contains("id=\"cards-plain\""));
        assert!(plain_card_group.contains(">Plain</p>"));
    }
}
