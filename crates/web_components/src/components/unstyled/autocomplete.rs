//! Autocomplete markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "autocomplete",
        name: "Autocomplete",
    },
    ComponentInfo {
        family: "unstyled",
        module: "autocomplete",
        name: "AutocompleteWithLabel",
    },
    ComponentInfo {
        family: "unstyled",
        module: "autocomplete",
        name: "AutocompleteWithDatastar",
    },
    ComponentInfo {
        family: "unstyled",
        module: "autocomplete",
        name: "AutocompleteWithDatastarAndLabel",
    },
];

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Value describing option in component rendering.
pub struct Option {
    /// Visible label displayed alongside the component's value or control.
    pub label: String,
    /// Current value used to render the component.
    pub value: String,
    /// Description used when rendering this component.
    pub description: String,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
}

impl Option {
    #[must_use]
    /// Constructs this value from the supplied configuration.
    pub fn new(label: impl Into<String>, value: impl Into<String>) -> Self {
        Self {
            label: label.into(),
            value: value.into(),
            ..Self::default()
        }
    }
    #[must_use]
    /// Sets `description` and returns the updated properties.
    pub fn with_description(mut self, value: impl Into<String>) -> Self {
        self.description = value.into();
        self
    }
    #[must_use]
    /// Sets `disabled` and returns the updated properties. Whether the control is rendered in its disabled state.
    pub const fn with_disabled(mut self, value: bool) -> Self {
        self.disabled = value;
        self
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
/// Value describing autocomplete validation in component rendering.
pub struct AutocompleteValidation {
    /// Error content or state displayed by the component.
    pub error: bool,
    /// Whether to display error.
    pub show_error: bool,
    /// Whether assistive technology should treat the field value as invalid.
    pub aria_invalid: bool,
}

impl Default for AutocompleteValidation {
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
/// Configuration for rendering autocomplete markup.
pub struct AutocompleteProps {
    /// Validation configuration used by the form or field.
    pub validation: AutocompleteValidation,
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Prompt displayed while the input has no value.
    pub placeholder: String,
    /// Current value used to render the component.
    pub value: String,
    /// DOM identifier for the datalist element or controlled region.
    pub datalist_id: String,
    /// Ordered options rendered by this component.
    pub options: Vec<Option>,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
    /// Whether the form control requires a value for submission.
    pub required: bool,
    /// Validation message displayed for an invalid value.
    pub error_message: String,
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
    /// Hidden field name used when rendering this component.
    pub hidden_field_name: String,
    /// DOM identifier for the hidden field element or controlled region.
    pub hidden_field_id: String,
}

impl Default for AutocompleteProps {
    /// Creates the initial property values with `size = shared::SIZE_MD`, `disabled = false`, `required = false`, `full_width = false`.
    fn default() -> Self {
        Self {
            validation: AutocompleteValidation::default(),
            name: String::new(),
            id: String::new(),
            placeholder: String::new(),
            value: String::new(),
            datalist_id: String::new(),
            options: Vec::new(),
            size: shared::SIZE_MD,
            disabled: false,
            required: false,
            error_message: String::new(),
            full_width: false,
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_label: String::new(),
            aria_described_by: String::new(),
            hidden_field_name: String::new(),
            hidden_field_id: String::new(),
        }
    }
}

impl AutocompleteProps {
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
    /// Sets `placeholder` and returns the updated properties. Prompt displayed while the input has no value.
    pub fn with_placeholder(mut self, value: impl Into<String>) -> Self {
        self.placeholder = value.into();
        self
    }
    #[must_use]
    /// Sets `value` and returns the updated properties. Current value used to render the component.
    pub fn with_value(mut self, value: impl Into<String>) -> Self {
        self.value = value.into();
        self
    }
    #[must_use]
    /// Sets `datalist_id` and returns the updated properties.
    pub fn with_datalist_id(mut self, value: impl Into<String>) -> Self {
        self.datalist_id = value.into();
        self
    }
    #[must_use]
    /// Sets `options` and returns the updated properties.
    pub fn with_options(mut self, value: Vec<Option>) -> Self {
        self.options = value;
        self
    }
    #[must_use]
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, value: &'static str) -> Self {
        self.size = value;
        self
    }
    #[must_use]
    /// Sets `disabled` and returns the updated properties. Whether the control is rendered in its disabled state.
    pub const fn with_disabled(mut self, value: bool) -> Self {
        self.disabled = value;
        self
    }
    #[must_use]
    /// Sets `required` and returns the updated properties. Whether the form control requires a value for submission.
    pub const fn with_required(mut self, value: bool) -> Self {
        self.required = value;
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
    /// Sets `validation.aria_invalid` and returns the updated properties.
    pub const fn with_aria_invalid(mut self, value: bool) -> Self {
        self.validation.aria_invalid = value;
        self
    }
    #[must_use]
    /// Sets `hidden_field_name`, `hidden_field_id` and returns the updated properties.
    pub fn with_hidden_field(mut self, name: impl Into<String>, id: impl Into<String>) -> Self {
        self.hidden_field_name = name.into();
        self.hidden_field_id = id.into();
        self
    }

    #[must_use]
    /// Computes classes from `size`, `validation`, `full_width`, `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "w-full rounded-md border border-input bg-background px-3 py-2 text-sm ring-offset-background placeholder:text-muted-foreground focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 disabled:cursor-not-allowed disabled:opacity-50 transition-all duration-150",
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
    /// Returns datalist id for the current component configuration.
    pub fn get_datalist_id(&self) -> String {
        if !self.datalist_id.is_empty() {
            self.datalist_id.clone()
        } else if !self.id.is_empty() {
            format!("{}List", self.id)
        } else {
            format!("{}List", self.name)
        }
    }

    #[must_use]
    /// Returns hidden field id for the current component configuration.
    pub fn get_hidden_field_id(&self) -> String {
        if !self.hidden_field_id.is_empty() {
            self.hidden_field_id.clone()
        } else if !self.id.is_empty() {
            format!("{}Value", self.id)
        } else {
            format!("{}Value", self.name)
        }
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

/// Computes optional for the component's markup or client-side bindings.
const fn optional(value: &str) -> std::option::Option<&str> {
    if value.is_empty() { None } else { Some(value) }
}

/// Computes attr for the component's markup or client-side bindings.
fn attr<'a>(attrs: &'a BTreeMap<String, String>, name: &str) -> std::option::Option<&'a str> {
    shared::attr_value(attrs, name)
}

/// Computes `aria-describedby` without cloning `props.attributes`.
fn described_by(props: &AutocompleteProps) -> std::option::Option<std::borrow::Cow<'_, str>> {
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

#[must_use]
/// Computes build options map signal for the component's markup or client-side bindings.
pub fn buildOptionsMapSignal(signal_name: &str, options: &[Option]) -> String {
    let mut output = String::with_capacity(signal_name.len() + 8 + options.len() * 24);
    output.push_str("{ ");
    output.push_str(signal_name);
    output.push_str(": {");
    let mut first = true;
    for option in options {
        if option.disabled || option.value.is_empty() {
            continue;
        }
        if !first {
            output.push(',');
        }
        first = false;
        output.push('"');
        push_json_escaped(&mut output, &option.label);
        output.push_str("\":\"");
        push_json_escaped(&mut output, &option.value);
        output.push('"');
    }
    output.push_str("} }");
    output
}

/// Appends `value` escaped for double-quoted JS/JSON strings (`\`, `"`, `\n`, `\r`) in one byte scan.
fn push_json_escaped(output: &mut String, value: &str) {
    let mut last = 0;
    for (index, byte) in value.bytes().enumerate() {
        let escaped = match byte {
            b'\\' => "\\\\",
            b'"' => "\\\"",
            b'\n' => "\\n",
            b'\r' => "\\r",
            _ => continue,
        };
        if index > last
            && let Some(chunk) = value.get(last..index)
        {
            output.push_str(chunk);
        }
        output.push_str(escaped);
        last = index + 1;
    }
    if let Some(tail) = value.get(last..) {
        output.push_str(tail);
    }
}

/// Renders autocomplete markup with an extra trailing class appended without cloning `props`.
pub(crate) fn render_autocomplete_with_extra_class(
    props: &AutocompleteProps,
    extra_class: &str,
) -> Markup {
    render_autocomplete(props, extra_class, None)
}

#[must_use]
/// Renders autocomplete markup.
pub fn Autocomplete(props: &AutocompleteProps) -> Markup {
    render_autocomplete(props, "", None)
}

#[must_use]
/// Renders autocomplete with datastar markup.
pub fn AutocompleteWithDatastar(props: &AutocompleteProps, signal_name: &str) -> Markup {
    render_autocomplete(props, "", Some(signal_name))
}

/// Render autocomplete for the component's rendered output.
fn render_autocomplete(
    props: &AutocompleteProps,
    extra_class: &str,
    signal_name: std::option::Option<&str>,
) -> Markup {
    let wrapper_classes = [
        "relative inline-flex items-center",
        if props.full_width { "w-full" } else { "" },
    ];
    let class_parts = [
        "w-full rounded-md border border-input bg-background px-3 py-2 text-sm ring-offset-background placeholder:text-muted-foreground focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 disabled:cursor-not-allowed disabled:opacity-50 transition-all duration-150",
        shared::input_size_classes(props.size),
        if props.validation.error {
            "border-destructive focus-visible:ring-destructive"
        } else {
            ""
        },
        if props.full_width { "w-full" } else { "" },
        props.class.as_str(),
        extra_class,
    ];
    let datalist_id: std::borrow::Cow<'_, str> = if !props.datalist_id.is_empty() {
        std::borrow::Cow::Borrowed(&props.datalist_id)
    } else if !props.id.is_empty() {
        std::borrow::Cow::Owned(format!("{}List", props.id))
    } else {
        std::borrow::Cow::Owned(format!("{}List", props.name))
    };
    let described = described_by(props);
    let input_expr =
        signal_name.map(|name| format!("${name} = ${name}Map[evt.target.value] || ''"));
    let signal_map =
        signal_name.map(|name| buildOptionsMapSignal(&format!("{name}Map"), &props.options));
    html! {
        div class=(shared::render_classes(&wrapper_classes)) data-signals=[signal_map] {
            input
                type="text"
                name=[optional(&props.name)]
                id=[optional(&props.id)]
                placeholder=[optional(&props.placeholder)]
                value=[optional(&props.value)]
                list=(datalist_id.as_ref())
                class=(shared::render_classes(&class_parts))
                disabled[props.disabled]
                required[props.required]
                autocomplete="off"
                aria-label=[shared::attr_or(&props.attributes, "aria-label", &props.aria_label)]
                aria-describedby=[described.as_deref()]
                aria-invalid=[if props.validation.aria_invalid { Some("true") } else { attr(&props.attributes, "aria-invalid") }]
                data-testid=[attr(&props.attributes, "data-testid")]
                data-on:input=[input_expr.as_deref()]
                data-on:change=[input_expr.as_deref()]
            {}
            datalist id=(datalist_id.as_ref()) {
                @for option in &props.options {
                    @if !option.disabled {
                        option value=(&option.label) data-value=[if signal_name.is_none() { optional(&option.value) } else { None }] {}
                    }
                }
            }
            @if !props.hidden_field_name.is_empty() {
                input
                    type="hidden"
                    name=(&props.hidden_field_name)
                    id=(props.get_hidden_field_id())
                    required[props.required]
                    data-bind=[signal_name]
                {}
            }
        }
        @if props.validation.error && props.validation.show_error && !props.error_message.is_empty() {
            p id=(props.get_error_id()) class="mt-1 text-sm text-destructive" role="alert" {
                (&props.error_message)
            }
        }
    }
}

#[must_use]
/// Renders autocomplete with label markup.
pub fn AutocompleteWithLabel(
    props: &AutocompleteProps,
    label: impl Into<String>,
    helper_text: impl Into<String>,
) -> Markup {
    let label = label.into();
    let helper_text = helper_text.into();
    html! {
        div class="space-y-2" {
            @if !label.is_empty() {
                label for=[optional(&props.id)] class="text-sm font-medium leading-none peer-disabled:cursor-not-allowed peer-disabled:opacity-70" {
                    (&label)
                    @if props.required {
                        span class="text-destructive ml-1" aria-label=(shared::default_strings().input_required_aria_label) {
                            (shared::default_strings().input_required_symbol)
                        }
                    }
                }
            }
            (Autocomplete(props))
            @if !helper_text.is_empty() && !props.validation.error {
                p class="text-sm text-muted-foreground" { (&helper_text) }
            }
        }
    }
}

#[must_use]
/// Renders autocomplete with datastar and label markup.
pub fn AutocompleteWithDatastarAndLabel(
    props: &AutocompleteProps,
    signal_name: &str,
    label: impl Into<String>,
    helper_text: impl Into<String>,
) -> Markup {
    let label = label.into();
    let helper_text = helper_text.into();
    html! {
        div class="space-y-2" {
            @if !label.is_empty() {
                label for=[optional(&props.id)] class="text-sm font-medium leading-none peer-disabled:cursor-not-allowed peer-disabled:opacity-70" {
                    (&label)
                    @if props.required {
                        span class="text-destructive ml-1" aria-label=(shared::default_strings().input_required_aria_label) {
                            (shared::default_strings().input_required_symbol)
                        }
                    }
                }
            }
            (AutocompleteWithDatastar(props, signal_name))
            @if !helper_text.is_empty() && !props.validation.error {
                p class="text-sm text-muted-foreground" { (&helper_text) }
            }
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    /// Computes options for the component's markup or client-side bindings.
    fn options() -> Vec<Option> {
        vec![
            Option::new("<Alpha>", "a").with_description("First"),
            Option::new("Beta", "b").with_disabled(true),
            Option::new("Gamma", ""),
            Option::new("Quote", "a\"b"),
        ]
    }

    #[test]
    /// Verifies autocomplete helpers cover defaults ids attrs classes and json signal.
    fn autocomplete_helpers_cover_defaults_ids_attrs_classes_and_json_signal() {
        let props = AutocompleteProps::default();
        assert_eq!(props.size, shared::SIZE_MD);
        assert!(props.validation.show_error);
        assert_eq!(props.get_datalist_id(), "List");
        assert_eq!(props.get_hidden_field_id(), "Value");
        assert_eq!(props.get_error_id(), "");
        assert!(
            props
                .build_classes()
                .contains("h-10 px-3 py-2 text-sm rounded-md")
        );
        assert_eq!(
            props.build_wrapper_classes(),
            "relative inline-flex items-center"
        );

        let props = AutocompleteProps::default()
            .with_name("city")
            .with_id("city")
            .with_placeholder("City")
            .with_value("Toronto")
            .with_datalist_id("cities")
            .with_options(options())
            .with_size(shared::SIZE_LG)
            .with_disabled(true)
            .with_required(true)
            .with_error(true, "Bad")
            .with_show_error(false)
            .with_full_width(true)
            .with_class("extra")
            .with_aria_label("City")
            .with_aria_described_by("city-help")
            .with_aria_invalid(true)
            .with_hidden_field("city_id", "city-value")
            .with_attribute("data-testid", "autocomplete");
        assert_eq!(props.get_datalist_id(), "cities");
        assert_eq!(props.get_hidden_field_id(), "city-value");
        assert_eq!(props.get_error_id(), "city-error");
        assert!(
            props
                .build_classes()
                .contains("h-12 px-4 py-3 text-base rounded-lg")
        );
        assert!(
            props
                .build_classes()
                .contains("border-destructive focus-visible:ring-destructive")
        );
        assert!(props.build_classes().contains("w-full extra"));
        assert!(props.build_wrapper_classes().contains("w-full"));
        let attrs = props.build_attributes();
        assert_eq!(attr(&attrs, "aria-label"), Some("City"));
        assert_eq!(attr(&attrs, "aria-describedby"), Some("city-help"));
        assert_eq!(attr(&attrs, "aria-invalid"), Some("true"));
        assert_eq!(attr(&attrs, "data-testid"), Some("autocomplete"));

        assert_eq!(
            AutocompleteProps::default()
                .with_id("thing")
                .get_datalist_id(),
            "thingList"
        );
        assert_eq!(
            AutocompleteProps::default()
                .with_name("thing")
                .get_hidden_field_id(),
            "thingValue"
        );
        let signal = buildOptionsMapSignal("selectedMap", &options());
        assert!(signal.contains("\"<Alpha>\":\"a\""));
        assert!(signal.contains("\"Quote\":\"a\\\"b\""));
        assert!(!signal.contains("Beta"));
        assert!(!signal.contains("Gamma"));
    }

    #[test]
    /// Verifies native autocomplete renders options hidden field errors and label variations.
    fn native_autocomplete_renders_options_hidden_field_errors_and_label_variations() {
        let props = AutocompleteProps::default()
            .with_name("city")
            .with_id("city")
            .with_placeholder("<City>")
            .with_value("<Alpha>")
            .with_options(options())
            .with_required(true)
            .with_error(true, "<Bad>")
            .with_hidden_field("city_id", "")
            .with_attribute("data-testid", "auto");
        let html = Autocomplete(&props).into_string();
        assert!(html.starts_with("<div class=\"relative inline-flex items-center\">"));
        assert!(html.contains("type=\"text\""));
        assert!(html.contains("name=\"city\""));
        assert!(html.contains("id=\"city\""));
        assert!(html.contains("placeholder=\"&lt;City&gt;\""));
        assert!(html.contains("value=\"&lt;Alpha&gt;\""));
        assert!(html.contains("list=\"cityList\""));
        assert!(html.contains("required"));
        assert!(html.contains("autocomplete=\"off\""));
        assert!(html.contains("aria-describedby=\"city-error\""));
        assert!(html.contains("data-testid=\"auto\""));
        assert!(html.contains("<datalist id=\"cityList\">"));
        assert!(html.contains("<option value=\"&lt;Alpha&gt;\" data-value=\"a\"></option>"));
        assert!(!html.contains("value=\"Beta\""));
        assert!(html.contains("<option value=\"Gamma\"></option>"));
        assert!(
            html.contains("<input type=\"hidden\" name=\"city_id\" id=\"cityValue\" required>")
        );
        assert!(html.contains("<p id=\"city-error\" class=\"mt-1 text-sm text-destructive\" role=\"alert\">&lt;Bad&gt;</p>"));

        let labeled = AutocompleteWithLabel(&props, "<City>", "Hidden").into_string();
        assert!(labeled.contains("<label for=\"city\""));
        assert!(labeled.contains("&lt;City&gt;"));
        assert!(labeled.contains("aria-label=\"required\">*</span>"));
        assert!(!labeled.contains(">Hidden</p>"));

        let helper =
            AutocompleteWithLabel(&AutocompleteProps::default().with_id("ok"), "City", "Help")
                .into_string();
        assert!(helper.contains("<p class=\"text-sm text-muted-foreground\">Help</p>"));
    }

    #[test]
    /// Verifies datastar autocomplete renders signal map value only bind and label.
    fn datastar_autocomplete_renders_signal_map_value_only_bind_and_label() {
        let props = AutocompleteProps::default()
            .with_name("city")
            .with_id("city")
            .with_options(options())
            .with_hidden_field("city_id", "city-id")
            .with_required(true);
        let html = AutocompleteWithDatastar(&props, "selectedCity").into_string();
        assert!(html.contains("data-signals=\"{ selectedCityMap: {"));
        assert!(html.contains("data-on:input="));
        assert!(html.contains("data-on:change="));
        assert!(html.contains("$selectedCity = $selectedCityMap[evt.target.value]"));
        assert!(html.contains("<option value=\"&lt;Alpha&gt;\"></option>"));
        assert!(!html.contains("data-value=\"a\""));
        assert!(html.contains("<input type=\"hidden\" name=\"city_id\" id=\"city-id\" required data-bind=\"selectedCity\">"));
        assert!(!html.contains("data-bind:selectedCity"));

        let labeled =
            AutocompleteWithDatastarAndLabel(&props, "selectedCity", "City", "Help").into_string();
        assert!(labeled.starts_with("<div class=\"space-y-2\">"));
        assert!(labeled.contains("<label for=\"city\""));
        assert!(labeled.contains("data-bind=\"selectedCity\""));
        assert!(labeled.contains("<p class=\"text-sm text-muted-foreground\">Help</p>"));
    }
}
