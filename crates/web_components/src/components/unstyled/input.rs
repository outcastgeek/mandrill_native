//! Input markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::unstyled::datepicker::DatePickerProps;
use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Input type text shared by component renderers.
pub const INPUT_TYPE_TEXT: &str = shared::INPUT_TYPE_TEXT;
/// Input type email shared by component renderers.
pub const INPUT_TYPE_EMAIL: &str = shared::INPUT_TYPE_EMAIL;
/// Input type password shared by component renderers.
pub const INPUT_TYPE_PASSWORD: &str = shared::INPUT_TYPE_PASSWORD;
/// Input type search shared by component renderers.
pub const INPUT_TYPE_SEARCH: &str = shared::INPUT_TYPE_SEARCH;
/// Input type url shared by component renderers.
pub const INPUT_TYPE_URL: &str = shared::INPUT_TYPE_URL;
/// Input type tel shared by component renderers.
pub const INPUT_TYPE_TEL: &str = shared::INPUT_TYPE_TEL;
/// Input type number shared by component renderers.
pub const INPUT_TYPE_NUMBER: &str = shared::INPUT_TYPE_NUMBER;
/// Input type date shared by component renderers.
pub const INPUT_TYPE_DATE: &str = shared::INPUT_TYPE_DATE;
/// Input type time shared by component renderers.
pub const INPUT_TYPE_TIME: &str = shared::INPUT_TYPE_TIME;
/// Input type hidden shared by component renderers.
pub const INPUT_TYPE_HIDDEN: &str = shared::INPUT_TYPE_HIDDEN;
/// Token selecting input type file (`file`).
pub const INPUT_TYPE_FILE: &str = "file";

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "CommandSearchInput",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "CommaSeparatedInputWithLabel",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "Input",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "InputWithLabel",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "FloatingInput",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "FloatingInputWithIcon",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "FloatingPasswordInput",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "TextArea",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "TextAreaWithLabel",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "InputWithIcon",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "SearchInput",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "EmailInput",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "PasswordInput",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "NumberInput",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "URLInput",
    },
    ComponentInfo {
        family: "unstyled",
        module: "input",
        name: "TelInput",
    },
];

/// Native control interaction flags, independently configurable.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct InputInteraction {
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
    /// Whether the input value is displayed without allowing edits.
    pub read_only: bool,
    /// Whether the form control requires a value for submission.
    pub required: bool,
}

/// Independent feedback states and error-message visibility.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct InputFeedback {
    /// Error content or state displayed by the component.
    pub error: bool,
    /// Whether to enable success for this component.
    pub success: bool,
    /// Whether to display error.
    pub show_error: bool,
}

impl Default for InputFeedback {
    /// Creates the initial property values with `error = false`, `success = false`, `show_error = true`.
    fn default() -> Self {
        Self {
            error: false,
            success: false,
            show_error: true,
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering input markup.
pub struct InputProps {
    /// Native input type used for editing and validation.
    pub input_type: &'static str,
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Prompt displayed while the input has no value.
    pub placeholder: String,
    /// Current value used to render the component.
    pub value: String,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Disabled, read-only, and related interaction settings for the input.
    pub interaction: InputInteraction,
    /// Validation feedback configuration shown with the input.
    pub feedback: InputFeedback,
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
    /// Whether assistive technology should treat the field value as invalid.
    pub aria_invalid: bool,
    /// Lower bound used by the control or value calculation.
    pub min: String,
    /// Upper bound used by the control or value calculation.
    pub max: String,
    /// Increment used when choosing or changing the value.
    pub step: String,
    /// Pattern used when rendering this component.
    pub pattern: String,
    /// Autocomplete used when rendering this component.
    pub autocomplete: String,
}

impl Default for InputProps {
    /// Creates the initial property values with `size = shared::SIZE_MD`, `full_width = false`, `aria_invalid = false`.
    fn default() -> Self {
        Self {
            input_type: INPUT_TYPE_TEXT,
            name: String::new(),
            id: String::new(),
            placeholder: String::new(),
            value: String::new(),
            size: shared::SIZE_MD,
            interaction: InputInteraction::default(),
            feedback: InputFeedback::default(),
            error_message: String::new(),
            full_width: false,
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_label: String::new(),
            aria_described_by: String::new(),
            aria_invalid: false,
            min: String::new(),
            max: String::new(),
            step: String::new(),
            pattern: String::new(),
            autocomplete: String::new(),
        }
    }
}

impl InputProps {
    #[must_use]
    /// Sets `input_type` and returns the updated properties. Native input type used for editing and validation.
    pub const fn with_type(mut self, value: &'static str) -> Self {
        self.input_type = value;
        self
    }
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
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, value: &'static str) -> Self {
        self.size = value;
        self
    }
    #[must_use]
    /// Sets `interaction.disabled` and returns the updated properties.
    pub const fn with_disabled(mut self, value: bool) -> Self {
        self.interaction.disabled = value;
        self
    }
    #[must_use]
    /// Sets `interaction.read_only` and returns the updated properties.
    pub const fn with_read_only(mut self, value: bool) -> Self {
        self.interaction.read_only = value;
        self
    }
    #[must_use]
    /// Sets `interaction.required` and returns the updated properties.
    pub const fn with_required(mut self, value: bool) -> Self {
        self.interaction.required = value;
        self
    }
    #[must_use]
    /// Sets `error_message`, `aria_invalid` and returns the updated properties.
    pub fn with_error(mut self, error: bool, message: impl Into<String>) -> Self {
        self.feedback.error = error;
        self.error_message = message.into();
        self.aria_invalid = error;
        self
    }
    #[must_use]
    /// Sets `feedback.success` and returns the updated properties.
    pub const fn with_success(mut self, value: bool) -> Self {
        self.feedback.success = value;
        self
    }
    #[must_use]
    /// Sets `feedback.show_error` and returns the updated properties.
    pub const fn with_show_error(mut self, value: bool) -> Self {
        self.feedback.show_error = value;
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
    /// Sets `aria_invalid` and returns the updated properties. Whether assistive technology should treat the field value as invalid.
    pub const fn with_aria_invalid(mut self, value: bool) -> Self {
        self.aria_invalid = value;
        self
    }
    #[must_use]
    /// Sets `min` and returns the updated properties. Lower bound used by the control or value calculation.
    pub fn with_min(mut self, value: impl Into<String>) -> Self {
        self.min = value.into();
        self
    }
    #[must_use]
    /// Sets `max` and returns the updated properties. Upper bound used by the control or value calculation.
    pub fn with_max(mut self, value: impl Into<String>) -> Self {
        self.max = value.into();
        self
    }
    #[must_use]
    /// Sets `step` and returns the updated properties. Increment used when choosing or changing the value.
    pub fn with_step(mut self, value: impl Into<String>) -> Self {
        self.step = value.into();
        self
    }
    #[must_use]
    /// Sets `pattern` and returns the updated properties.
    pub fn with_pattern(mut self, value: impl Into<String>) -> Self {
        self.pattern = value.into();
        self
    }
    #[must_use]
    /// Sets `autocomplete` and returns the updated properties.
    pub fn with_autocomplete(mut self, value: impl Into<String>) -> Self {
        self.autocomplete = value.into();
        self
    }

    #[must_use]
    /// Computes base classes for the selected configuration.
    pub const fn base_classes(&self) -> &'static str {
        "flex w-full border border-input bg-transparent shadow-sm placeholder:text-muted-foreground input-hover-border focus-visible:outline-none focus-visible:border-ring focus-visible:shadow-[0_0_0_2px_var(--ring)] disabled:cursor-not-allowed disabled:opacity-50 transition-[border-color,box-shadow] duration-150"
    }

    #[must_use]
    /// Computes state classes from `feedback`.
    pub const fn state_classes(&self) -> &'static str {
        if self.feedback.error {
            "border-2 border-destructive focus-visible:shadow-[0_0_0_2px_var(--destructive)] animate-shake"
        } else if self.feedback.success {
            "border-2 border-success focus-visible:shadow-[0_0_0_2px_var(--success)]"
        } else {
            ""
        }
    }

    #[must_use]
    /// Computes classes from `base_classes`, `size`, `state_classes`, `full_width`, `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            self.base_classes(),
            shared::input_size_classes(self.size),
            self.state_classes(),
            if self.full_width { "w-full" } else { "" },
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Computes wrapper classes from `full_width`.
    pub fn build_wrapper_classes(&self) -> String {
        shared::build_classes(&["relative", if self.full_width { "w-full" } else { "" }])
    }

    #[must_use]
    /// Computes textarea classes from `base_classes`, `size`, `state_classes`, `full_width`, `class`.
    pub fn build_textarea_classes(&self) -> String {
        shared::build_classes(&[
            self.base_classes(),
            shared::textarea_size_classes(self.size),
            self.state_classes(),
            if self.full_width { "w-full" } else { "" },
            "resize-y min-h-[80px]",
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.min.is_empty() {
            attrs.insert("min".to_string(), self.min.clone());
        }
        if !self.max.is_empty() {
            attrs.insert("max".to_string(), self.max.clone());
        }
        if !self.step.is_empty() {
            attrs.insert("step".to_string(), self.step.clone());
        }
        if !self.pattern.is_empty() {
            attrs.insert("pattern".to_string(), self.pattern.clone());
        }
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
        if self.aria_invalid {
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

#[must_use]
/// Renders date picker props from input markup.
pub fn DatePickerPropsFromInput(props: &InputProps) -> DatePickerProps {
    let id = if props.id.is_empty() {
        props
            .attributes
            .get("id")
            .cloned()
            .unwrap_or_else(String::new)
    } else {
        props.id.clone()
    };

    DatePickerProps {
        name: props.name.clone(),
        id,
        placeholder: props.placeholder.clone(),
        value: props.value.clone(),
        size: props.size,
        interaction: props.interaction,
        feedback: InputFeedback {
            show_error: true,
            ..props.feedback
        },
        error_message: props.error_message.clone(),
        full_width: props.full_width,
        class: props.class.clone(),
        attributes: props.attributes.clone(),
        aria_label: props.aria_label.clone(),
        aria_described_by: props.aria_described_by.clone(),
        aria_invalid: props.aria_invalid,
        min: props.min.clone(),
        max: props.max.clone(),
        ..Default::default()
    }
}

/// Computes optional for the component's markup or client-side bindings.
const fn optional(value: &str) -> Option<&str> {
    if value.is_empty() { None } else { Some(value) }
}

#[must_use]
/// Computes label classes for the selected configuration.
pub fn label_classes(props: &InputProps) -> String {
    shared::build_classes(&[
        "text-sm font-medium leading-none peer-disabled:cursor-not-allowed peer-disabled:opacity-70",
        if props.feedback.error {
            "text-destructive"
        } else {
            ""
        },
    ])
}

/// Computes attrs described by for the component's markup or client-side bindings.
fn attrs_described_by<'a>(
    props: &'a InputProps,
    attrs: &'a BTreeMap<String, String>,
) -> Option<String> {
    if props.feedback.error && !props.get_error_id().is_empty() {
        Some(props.get_error_id())
    } else {
        shared::attr_value(attrs, "aria-describedby").map(str::to_string)
    }
}

#[must_use]
/// Renders input markup.
pub fn Input(props: &InputProps) -> Markup {
    render_input::<&str>(props, "", None)
}

/// Renders `Input` with an optional extra class appended without cloning props.
pub(crate) fn render_input_with_extra_class(props: &InputProps, extra_class: &str) -> Markup {
    render_input::<&str>(props, extra_class, None)
}

/// Render an additional borrowed/formatted attribute without an owned value copy.
#[must_use]
pub fn InputWithAttribute<V: maud::Render>(props: &InputProps, name: &str, value: &V) -> Markup {
    render_input(props, "", Some((name, value)))
}
/// Render input for the component's rendered output.
fn render_input<V: maud::Render>(
    props: &InputProps,
    extra_class: &str,
    extra: Option<(&str, &V)>,
) -> Markup {
    let mut attrs = props.build_attributes();
    if let Some(value) = attrs_described_by(props, &attrs) {
        attrs.insert("aria-describedby".into(), value);
    }
    let class_parts = [
        props.base_classes(),
        shared::input_size_classes(props.size),
        props.state_classes(),
        if props.full_width { "w-full" } else { "" },
        props.class.as_str(),
        extra_class,
    ];
    crate::html! {
        div class=(props.build_wrapper_classes()) {
            input
                type=(props.input_type)
                name=[optional(&props.name)]
                id=[optional(&props.id)]
                placeholder=[optional(&props.placeholder)]
                value=[optional(&props.value)]
                class=(shared::render_classes(&class_parts))
                disabled[props.interaction.disabled]
                readonly[props.interaction.read_only]
                required[props.interaction.required]
                s=[crate::html_spread::spread_rendered_opt(crate::html_spread::override_attribute(&attrs, extra))]
            {}
        }
        @if props.feedback.error && props.feedback.show_error && !props.error_message.is_empty() {
            p id=(props.get_error_id()) class="mt-1.5 text-xs text-destructive" role="alert" { (&props.error_message) }
        }
    }
}

#[must_use]
/// Renders input with label markup.
pub fn InputWithLabel(
    props: &InputProps,
    label: impl Into<String>,
    helper_text: impl Into<String>,
) -> Markup {
    let label = label.into();
    let helper_text = helper_text.into();
    html! {
        div class="space-y-1.5" {
            @if !label.is_empty() {
                label for=[optional(&props.id)] class=(label_classes(props)) {
                    (&label)
                    @if props.interaction.required {
                        span class="text-destructive ml-1" aria-label=(shared::default_strings().input_required_aria_label) {
                            (shared::default_strings().input_required_symbol)
                        }
                    }
                }
            }
            (Input(props))
            @if !helper_text.is_empty() && !props.feedback.error {
                p class="text-xs text-muted-foreground" { (&helper_text) }
            }
        }
    }
}

#[must_use]
/// Computes floating group classes for the component's markup or client-side bindings.
pub fn floatingGroupClasses(props: &InputProps) -> String {
    shared::build_classes(&[
        "floating-input-group",
        if props.feedback.error {
            "is-invalid"
        } else {
            ""
        },
    ])
}

#[must_use]
/// Computes floating input classes for the component's markup or client-side bindings.
pub fn floatingInputClasses(props: &InputProps) -> String {
    shared::build_classes(&["floating-input-field", "pl-3", props.class.as_str()])
}

#[must_use]
/// Computes floating input with icon classes for the component's markup or client-side bindings.
pub fn floatingInputWithIconClasses(props: &InputProps) -> String {
    shared::build_classes(&["floating-input-field", "pl-11", props.class.as_str()])
}

/// Computes floating error and helper for the component's markup or client-side bindings.
fn floating_error_and_helper(props: &InputProps, helper_text: &str) -> Markup {
    html! {
        @if !helper_text.is_empty() && !props.feedback.error {
            p class="text-xs text-muted-foreground mt-1.5" { (helper_text) }
        }
        @if props.feedback.error && props.feedback.show_error && !props.error_message.is_empty() {
            p id=(props.get_error_id()) class="mt-1.5 text-xs text-destructive" role="alert" { (&props.error_message) }
        }
    }
}

#[must_use]
/// Renders floating input markup.
pub fn FloatingInput(
    props: &InputProps,
    label: impl Into<String>,
    helper_text: impl Into<String>,
) -> Markup {
    let label = label.into();
    let helper_text = helper_text.into();
    let attrs = props.build_attributes();
    html! {
        div class=(floatingGroupClasses(props)) {
            input
                type=(props.input_type)
                name=[optional(&props.name)]
                id=[optional(&props.id)]
                placeholder=" "
                value=[optional(&props.value)]
                class=(floatingInputClasses(props))
                disabled[props.interaction.disabled]
                readonly[props.interaction.read_only]
                required[props.interaction.required]
                aria-describedby=[attrs_described_by(props, &attrs)]
                min=[shared::attr_value(&attrs, "min")]
                max=[shared::attr_value(&attrs, "max")]
                step=[shared::attr_value(&attrs, "step")]
                pattern=[shared::attr_value(&attrs, "pattern")]
                autocomplete=[shared::attr_value(&attrs, "autocomplete")]
                data-bind=[shared::attr_value(&attrs, "data-bind")]
            {}
            @if !label.is_empty() {
                label for=[optional(&props.id)] class="floating-input-label" {
                    (&label)
                    @if props.interaction.required {
                        span class="text-destructive ml-0.5" aria-label=(shared::default_strings().input_required_aria_label) {
                            (shared::default_strings().input_required_symbol)
                        }
                    }
                }
            }
        }
        (floating_error_and_helper(props, &helper_text))
    }
}

#[must_use]
/// Renders floating input with icon markup.
pub fn FloatingInputWithIcon(
    props: &InputProps,
    label: impl Into<String>,
    helper_text: impl Into<String>,
    icon: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let icon = icon.borrow();
    let label = label.into();
    let helper_text = helper_text.into();
    let attrs = props.build_attributes();
    html! {
        div class=(floatingGroupClasses(props)) {
            div class="floating-input-icon" { (icon) }
            input
                type=(props.input_type)
                name=[optional(&props.name)]
                id=[optional(&props.id)]
                placeholder=" "
                value=[optional(&props.value)]
                class=(floatingInputWithIconClasses(props))
                disabled[props.interaction.disabled]
                readonly[props.interaction.read_only]
                required[props.interaction.required]
                aria-describedby=[attrs_described_by(props, &attrs)]
                autocomplete=[shared::attr_value(&attrs, "autocomplete")]
            {}
            @if !label.is_empty() {
                label for=[optional(&props.id)] class="floating-input-label" style="left: 2.75rem;" {
                    (&label)
                    @if props.interaction.required {
                        span class="text-destructive ml-0.5" aria-label=(shared::default_strings().input_required_aria_label) {
                            (shared::default_strings().input_required_symbol)
                        }
                    }
                }
            }
        }
        (floating_error_and_helper(props, &helper_text))
    }
}

#[must_use]
/// Computes password signal init for the component's markup or client-side bindings.
pub fn passwordSignalInit(signal_name: &str) -> String {
    format!("{{ {signal_name}: false }}")
}

#[must_use]
/// Computes password input attributes for the component's markup or client-side bindings.
pub fn passwordInputAttributes(props: &InputProps, signal_name: &str) -> BTreeMap<String, String> {
    let mut attrs = props.build_attributes();
    attrs.insert(
        "data-attr:type".to_string(),
        format!("${signal_name} ? 'text' : 'password'"),
    );
    attrs
}

#[must_use]
/// Renders floating password input markup. Initializes the client-side signals used by its bindings. Emits client-side event bindings for its controls.
pub fn FloatingPasswordInput(
    props: &InputProps,
    label: impl Into<String>,
    helper_text: impl Into<String>,
    signal_name: &str,
) -> Markup {
    let label = label.into();
    let helper_text = helper_text.into();
    let attrs = passwordInputAttributes(props, signal_name);
    let show_expr = format!("${signal_name}");
    let hide_expr = format!("!${signal_name}");
    let toggle_expr = format!("${signal_name} = !${signal_name}");
    html! {
        div class=(floatingGroupClasses(props)) data-signals=(passwordSignalInit(signal_name)) {
            div class="floating-input-icon" {
                svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" {
                    rect width="18" height="11" x="3" y="11" rx="2" ry="2" {}
                    path d="M7 11V7a5 5 0 0 1 10 0v4" {}
                }
            }
            input
                name=[optional(&props.name)]
                id=[optional(&props.id)]
                placeholder=" "
                value=[optional(&props.value)]
                class=(shared::build_classes(&[floatingInputWithIconClasses(props).as_str(), "pr-11"]))
                disabled[props.interaction.disabled]
                readonly[props.interaction.read_only]
                required[props.interaction.required]
                aria-describedby=[attrs_described_by(props, &attrs)]
                autocomplete=[shared::attr_value(&attrs, "autocomplete")]
                data-attr:type=[shared::attr_value(&attrs, "data-attr:type")]
            {}
            @if !label.is_empty() {
                label for=[optional(&props.id)] class="floating-input-label" style="left: 2.75rem;" {
                    (&label)
                    @if props.interaction.required {
                        span class="text-destructive ml-0.5" aria-label=(shared::default_strings().input_required_aria_label) {
                            (shared::default_strings().input_required_symbol)
                        }
                    }
                }
            }
            button type="button" class="password-toggle" aria-label="Toggle password visibility" data-on:click=(toggle_expr) {
                svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" data-show=(hide_expr) {
                    path d="M2 12s3-7 10-7 10 7 10 7-3 7-10 7-10-7-10-7Z" {}
                    circle cx="12" cy="12" r="3" {}
                }
                svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" style="display:none" data-show=(show_expr) {
                    path d="M9.88 9.88a3 3 0 1 0 4.24 4.24" {}
                    path d="M10.73 5.08A10.43 10.43 0 0 1 12 5c7 0 10 7 10 7a13.16 13.16 0 0 1-1.67 2.68" {}
                    path d="M6.61 6.61A13.526 13.526 0 0 0 2 12s3 7 10 7a9.74 9.74 0 0 0 5.39-1.61" {}
                    line x1="2" x2="22" y1="2" y2="22" {}
                }
            }
        }
        (floating_error_and_helper(props, &helper_text))
    }
}

#[must_use]
/// Renders text area markup.
pub fn TextArea(props: &InputProps, rows: impl Into<i64>) -> Markup {
    let rows: i64 = rows.into();
    let mut attrs = props.build_attributes();
    if let Some(value) = attrs_described_by(props, &attrs) {
        attrs.insert("aria-describedby".into(), value);
    }
    crate::html! {
        div class=(props.build_wrapper_classes()) {
            textarea
                name=[optional(&props.name)]
                id=[optional(&props.id)]
                placeholder=[optional(&props.placeholder)]
                class=(props.build_textarea_classes())
                disabled[props.interaction.disabled]
                readonly[props.interaction.read_only]
                required[props.interaction.required]
                rows=(rows)
                ..(&attrs)
            { (&props.value) }
        }
        @if props.feedback.error && props.feedback.show_error && !props.error_message.is_empty() {
            p id=(props.get_error_id()) class="mt-1.5 text-xs text-destructive" role="alert" { (&props.error_message) }
        }
    }
}

#[must_use]
/// Renders text area with label markup.
pub fn TextAreaWithLabel(
    props: &InputProps,
    label: impl Into<String>,
    helper_text: impl Into<String>,
    rows: impl Into<i64>,
) -> Markup {
    let label = label.into();
    let helper_text = helper_text.into();
    html! {
        div class="space-y-1.5" {
            @if !label.is_empty() {
                label for=[optional(&props.id)] class=(label_classes(props)) {
                    (&label)
                    @if props.interaction.required {
                        span class="text-destructive ml-1" aria-label=(shared::default_strings().input_required_aria_label) {
                            (shared::default_strings().input_required_symbol)
                        }
                    }
                }
            }
            (TextArea(props, rows))
            @if !helper_text.is_empty() && !props.feedback.error {
                p class="text-xs text-muted-foreground" { (&helper_text) }
            }
        }
    }
}

#[must_use]
/// Renders input with icon markup.
pub fn InputWithIcon(
    props: &InputProps,
    icon_position: &str,
    icon: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let icon = icon.borrow();
    let attrs = props.build_attributes();
    let icon_left = icon_position == "left";
    html! {
        div class="relative" {
            @if icon_left {
                div class="absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" { (icon) }
            }
            input
                type=(props.input_type)
                name=[optional(&props.name)]
                id=[optional(&props.id)]
                placeholder=[optional(&props.placeholder)]
                value=[optional(&props.value)]
                class=(shared::build_classes(&[props.build_classes().as_str(), if icon_left { "pl-10" } else { "pr-10" }]))
                disabled[props.interaction.disabled]
                readonly[props.interaction.read_only]
                required[props.interaction.required]
                aria-describedby=[attrs_described_by(props, &attrs)]
                autocomplete=[shared::attr_value(&attrs, "autocomplete")]
            {}
            @if !icon_left {
                div class="absolute right-3 top-1/2 -translate-y-1/2 pointer-events-none" { (icon) }
            }
        }
        @if props.feedback.error && props.feedback.show_error && !props.error_message.is_empty() {
            p id=(props.get_error_id()) class="mt-1.5 text-xs text-destructive" role="alert" { (&props.error_message) }
        }
    }
}

#[must_use]
/// Renders search input markup.
pub fn SearchInput(id: &str, name: &str, placeholder: &str, size: &'static str) -> Markup {
    html! {
        div class="relative" {
            div class="absolute left-3 top-1/2 -translate-y-1/2 text-muted-foreground" {
                svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" {
                    circle cx="11" cy="11" r="8" {}
                    path d="m21 21-4.3-4.3" {}
                }
            }
            (Input(&InputProps::default()
                .with_type(INPUT_TYPE_SEARCH)
                .with_id(id)
                .with_name(name)
                .with_placeholder(placeholder)
                .with_size(size)
                .with_class("pl-10")
                .with_autocomplete("off")))
        }
    }
}

#[must_use]
/// Renders email input markup.
pub fn EmailInput(id: &str, name: &str, placeholder: &str, required: bool) -> Markup {
    InputWithLabel(
        &InputProps::default()
            .with_type(INPUT_TYPE_EMAIL)
            .with_id(id)
            .with_name(name)
            .with_placeholder(placeholder)
            .with_required(required)
            .with_autocomplete("email"),
        shared::default_strings().input_email_label,
        "",
    )
}

#[must_use]
/// Renders password input markup.
pub fn PasswordInput(id: &str, name: &str, placeholder: &str, required: bool) -> Markup {
    InputWithLabel(
        &InputProps::default()
            .with_type(INPUT_TYPE_PASSWORD)
            .with_id(id)
            .with_name(name)
            .with_placeholder(placeholder)
            .with_required(required)
            .with_autocomplete("current-password"),
        shared::default_strings().input_password_label,
        "",
    )
}

#[must_use]
/// Renders number input markup.
pub fn NumberInput(
    id: &str,
    name: &str,
    placeholder: &str,
    min: &str,
    max: &str,
    step: &str,
) -> Markup {
    Input(
        &InputProps::default()
            .with_type(INPUT_TYPE_NUMBER)
            .with_id(id)
            .with_name(name)
            .with_placeholder(placeholder)
            .with_min(min)
            .with_max(max)
            .with_step(step),
    )
}

#[must_use]
/// Renders urlinput markup.
pub fn URLInput(id: &str, name: &str, placeholder: &str) -> Markup {
    html! {
        div class="relative" {
            div class="absolute left-3 top-1/2 -translate-y-1/2 text-muted-foreground text-sm" {
                (shared::default_strings().input_url_prefix)
            }
            (Input(&InputProps::default()
                .with_type(INPUT_TYPE_URL)
                .with_id(id)
                .with_name(name)
                .with_placeholder(placeholder)
                .with_class("pl-20")
                .with_autocomplete("url")))
        }
    }
}

#[must_use]
/// Renders tel input markup.
pub fn TelInput(id: &str, name: &str, placeholder: &str) -> Markup {
    html! {
        div class="relative" {
            div class="absolute left-3 top-1/2 -translate-y-1/2 text-muted-foreground" {
                svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" {
                    path d="M22 16.92v3a2 2 0 0 1-2.18 2 19.79 19.79 0 0 1-8.63-3.07 19.5 19.5 0 0 1-6-6 19.79 19.79 0 0 1-3.07-8.67A2 2 0 0 1 4.11 2h3a2 2 0 0 1 2 1.72 12.84 12.84 0 0 0 .7 2.81 2 2 0 0 1-.45 2.11L8.09 9.91a16 16 0 0 0 6 6l1.27-1.27a2 2 0 0 1 2.11-.45 12.84 12.84 0 0 0 2.81.7A2 2 0 0 1 22 16.92z" {}
                }
            }
            (Input(&InputProps::default()
                .with_type(INPUT_TYPE_TEL)
                .with_id(id)
                .with_name(name)
                .with_placeholder(placeholder)
                .with_class("pl-10")
                .with_autocomplete("tel")))
        }
    }
}

#[must_use]
/// Renders normalize comma separated values markup.
pub fn NormalizeCommaSeparatedValues(raw: &str) -> Vec<String> {
    let mut values = Vec::new();
    for part in raw.split(',') {
        let value = part.trim();
        if value.is_empty() || values.iter().any(|existing: &String| existing == value) {
            continue;
        }
        values.push(value.to_string());
    }
    values
}

#[must_use]
/// Renders comma separated value string markup.
pub fn CommaSeparatedValueString(raw: &str) -> String {
    NormalizeCommaSeparatedValues(raw).join(", ")
}

#[must_use]
/// Renders comma separated entry id markup.
pub fn CommaSeparatedEntryID(props: &InputProps) -> String {
    format!("{}-entry", commaSeparatedBaseID(props))
}

#[must_use]
/// Renders comma separated hidden id markup.
pub fn CommaSeparatedHiddenID(props: &InputProps) -> String {
    format!("{}-hidden", commaSeparatedBaseID(props))
}

#[must_use]
/// Renders comma separated container classes markup.
pub fn CommaSeparatedContainerClasses(props: &InputProps) -> String {
    shared::build_classes(&[
        props.base_classes(),
        "h-auto min-h-10 cursor-text flex-col items-stretch gap-2 rounded-md px-3 py-2",
        props.state_classes(),
        if props.full_width { "w-full" } else { "" },
        props.class.as_str(),
    ])
}

#[must_use]
/// Renders comma separated entry classes markup.
pub fn CommaSeparatedEntryClasses(props: &InputProps) -> String {
    let size_class = match props.size {
        shared::SIZE_LG => "text-base",
        shared::SIZE_SM => "text-xs",
        _ => "text-sm",
    };
    shared::build_classes(&[
        "comma-token-input-entry h-7 w-full min-w-0 border-0 bg-transparent p-0 text-foreground placeholder:text-muted-foreground shadow-none outline-none focus:outline-none focus:ring-0",
        size_class,
    ])
}

#[must_use]
/// Renders comma separated values signal markup.
pub fn CommaSeparatedValuesSignal(props: &InputProps) -> String {
    format!("{}_values", commaSeparatedSignalStem(props))
}

#[must_use]
/// Renders comma separated draft signal markup.
pub fn CommaSeparatedDraftSignal(props: &InputProps) -> String {
    format!("{}_draft", commaSeparatedSignalStem(props))
}

#[must_use]
/// Renders comma separated csvsignal markup.
pub fn CommaSeparatedCSVSignal(props: &InputProps) -> String {
    format!("{}_csv", commaSeparatedSignalStem(props))
}

#[must_use]
/// Renders comma separated signals markup.
pub fn CommaSeparatedSignals(props: &InputProps) -> String {
    let stem = commaSeparatedSignalStem(props);
    comma_separated_signals(props, &stem)
}

/// Builds the comma-separated signals object literal reusing a precomputed signal stem.
fn comma_separated_signals(props: &InputProps, stem: &str) -> String {
    let normalized = NormalizeCommaSeparatedValues(&props.value);
    let mut output = String::with_capacity(stem.len() * 3 + props.value.len() * 2 + 48);
    output.push_str("{ ");
    output.push_str(stem);
    output.push_str("_values: [");
    for (idx, value) in normalized.iter().enumerate() {
        if idx > 0 {
            output.push(',');
        }
        output.push('"');
        push_js_string_content(&mut output, value);
        output.push('"');
    }
    output.push_str("], ");
    output.push_str(stem);
    output.push_str("_draft: '', ");
    output.push_str(stem);
    output.push_str("_csv: '");
    for (idx, value) in normalized.iter().enumerate() {
        if idx > 0 {
            output.push_str(", ");
        }
        push_js_string_content(&mut output, value);
    }
    output.push_str("' }");
    output
}

#[must_use]
/// Renders comma separated root attributes markup. Initializes the client-side signals used by its bindings.
pub fn CommaSeparatedRootAttributes(props: &InputProps) -> BTreeMap<String, String> {
    let stem = commaSeparatedSignalStem(props);
    let values_expr = comma_separated_normalized_values_expr(&stem);
    comma_separated_root_attrs(props, &stem, &values_expr)
}

/// Builds comma-separated root attributes reusing a precomputed stem and normalized-values expression.
fn comma_separated_root_attrs(
    props: &InputProps,
    stem: &str,
    values_expr: &str,
) -> BTreeMap<String, String> {
    let mut attrs = BTreeMap::from([
        ("data-comma-token-input".to_string(), "true".to_string()),
        (
            "data-signals".to_string(),
            comma_separated_signals(props, stem),
        ),
        (
            "data-effect".to_string(),
            format!("${stem}_csv = ({values_expr}).join(', ')"),
        ),
    ]);
    if props.interaction.disabled || props.interaction.read_only {
        attrs.insert("data-comma-token-locked".to_string(), "true".to_string());
    }
    attrs
}

#[must_use]
/// Renders comma separated hidden attributes markup.
pub fn CommaSeparatedHiddenAttributes(props: &InputProps) -> BTreeMap<String, String> {
    let stem = commaSeparatedSignalStem(props);
    comma_separated_hidden_attrs(props, &stem)
}

/// Builds comma-separated hidden input attributes reusing a precomputed signal stem.
fn comma_separated_hidden_attrs(props: &InputProps, stem: &str) -> BTreeMap<String, String> {
    let mut attrs = props.build_attributes();
    attrs.insert("data-bind".to_string(), format!("{stem}_csv"));
    attrs
}

#[must_use]
/// Renders comma separated shell attributes markup. Emits client-side event bindings for its controls.
pub fn CommaSeparatedShellAttributes(props: &InputProps) -> BTreeMap<String, String> {
    let stem = commaSeparatedSignalStem(props);
    let values_expr = comma_separated_normalized_values_expr(&stem);
    comma_separated_shell_attrs(&stem, &values_expr)
}

/// Builds comma-separated shell attributes reusing a precomputed stem and normalized-values expression.
fn comma_separated_shell_attrs(stem: &str, values_expr: &str) -> BTreeMap<String, String> {
    BTreeMap::from([
        ("data-comma-token-shell".to_string(), "true".to_string()),
        (
            "data-on:click".to_string(),
            comma_separated_shell_click_expr(stem, values_expr),
        ),
    ])
}

#[must_use]
/// Renders comma separated list attributes markup.
pub fn CommaSeparatedListAttributes(props: &InputProps) -> BTreeMap<String, String> {
    let stem = commaSeparatedSignalStem(props);
    let values_expr = comma_separated_normalized_values_expr(&stem);
    comma_separated_list_attrs(&values_expr)
}

/// Builds comma-separated list attributes reusing a precomputed normalized-values expression.
fn comma_separated_list_attrs(values_expr: &str) -> BTreeMap<String, String> {
    BTreeMap::from([
        ("data-comma-token-list".to_string(), "true".to_string()),
        (
            "data-effect".to_string(),
            comma_separated_render_effect_expr(values_expr),
        ),
    ])
}

#[must_use]
/// Renders comma separated entry attributes markup. Emits client-side event bindings for its controls.
pub fn CommaSeparatedEntryAttributes(props: &InputProps) -> BTreeMap<String, String> {
    let stem = commaSeparatedSignalStem(props);
    let values_expr = comma_separated_normalized_values_expr(&stem);
    comma_separated_entry_attrs(props, &stem, &values_expr)
}

/// Builds comma-separated entry attributes reusing a precomputed stem and normalized-values expression.
fn comma_separated_entry_attrs(
    props: &InputProps,
    stem: &str,
    values_expr: &str,
) -> BTreeMap<String, String> {
    let commit = comma_separated_commit_expr(stem, values_expr, "evt.target.value");
    let keydown = format!(
        "if ((evt.key === 'Enter' || evt.key === ',') && !evt.isComposing) {{\n  evt.preventDefault();\n  {commit}\n}} else if (evt.key === 'Backspace' && String(${stem}_draft || '').trim() === '' && ({values_expr}).length > 0) {{\n  ${stem}_values = ({values_expr}).slice(0, -1);\n}}"
    );
    let input_expr = format!("if (/[,\\n]/.test(String(evt.target.value || ''))) {{ {commit} }}");
    let mut attrs = BTreeMap::from([
        ("data-comma-token-entry".to_string(), "true".to_string()),
        ("data-bind".to_string(), format!("{stem}_draft")),
        ("data-on:keydown".to_string(), keydown),
        ("data-on:input".to_string(), input_expr),
        ("data-on:blur".to_string(), commit),
        ("autocomplete".to_string(), "off".to_string()),
        ("spellcheck".to_string(), "false".to_string()),
    ]);
    if props.feedback.error && !props.id.is_empty() {
        attrs.insert("aria-describedby".to_string(), props.get_error_id());
    }
    if props.feedback.error {
        attrs.insert("aria-invalid".to_string(), "true".to_string());
    }
    attrs
}

/// Borrows the trimmed base ID for comma-separated inputs without allocating.
fn comma_separated_base_id_str(props: &InputProps) -> &str {
    let id = props.id.trim();
    if !id.is_empty() {
        return id;
    }
    let name = props.name.trim();
    if !name.is_empty() {
        return name;
    }
    "comma-values"
}

#[must_use]
/// Computes comma separated base id for the component's markup or client-side bindings.
pub fn commaSeparatedBaseID(props: &InputProps) -> String {
    comma_separated_base_id_str(props).to_string()
}

#[must_use]
/// Computes comma separated signal stem for the component's markup or client-side bindings.
pub fn commaSeparatedSignalStem(props: &InputProps) -> String {
    let base = comma_separated_base_id_str(props);
    let mut chars = base.chars();
    let Some(first_alnum) = chars.find(char::is_ascii_alphanumeric) else {
        return "comma_values".to_string();
    };
    let prefix_len = usize::from(first_alnum.is_ascii_digit()) * 4;
    let mut stem = String::with_capacity(prefix_len + base.len());
    if first_alnum.is_ascii_digit() {
        stem.push_str("csv_");
    }
    stem.push(first_alnum.to_ascii_lowercase());
    let mut pending_underscore = false;
    for ch in chars {
        if ch.is_ascii_alphanumeric() {
            if pending_underscore {
                stem.push('_');
                pending_underscore = false;
            }
            stem.push(ch.to_ascii_lowercase());
        } else {
            pending_underscore = true;
        }
    }
    stem
}

/// Builds the shell click handler expression from a precomputed signal stem and values expression.
fn comma_separated_shell_click_expr(stem: &str, values_expr: &str) -> String {
    format!(
        "if (el.dataset.commaTokenLocked === 'true') {{ return; }}\nconst remove = evt.target instanceof HTMLElement ? evt.target.closest('[data-comma-token-remove=\"true\"]') : null;\nif (remove instanceof HTMLButtonElement) {{\n  evt.preventDefault();\n  const index = Number(remove.dataset.commaTokenIndex || '-1');\n  if (index >= 0) {{\n    ${stem}_values = ({values_expr}).filter((_, itemIndex) => itemIndex !== index);\n  }}\n  return;\n}}\nif (!(evt.target instanceof HTMLElement && evt.target.closest('[data-comma-token-entry=\"true\"]'))) {{\n  const entry = el.querySelector('[data-comma-token-entry=\"true\"]');\n  if (entry instanceof HTMLInputElement) {{\n    entry.focus();\n  }}\n}}"
    )
}

#[must_use]
/// Computes comma separated shell click expr for the component's markup or client-side bindings.
pub fn commaSeparatedShellClickExpr(props: &InputProps) -> String {
    let stem = commaSeparatedSignalStem(props);
    let values_expr = comma_separated_normalized_values_expr(&stem);
    comma_separated_shell_click_expr(&stem, &values_expr)
}

#[must_use]
/// Computes comma separated entry keydown expr for the component's markup or client-side bindings.
pub fn commaSeparatedEntryKeydownExpr(props: &InputProps) -> String {
    let stem = commaSeparatedSignalStem(props);
    let values_expr = comma_separated_normalized_values_expr(&stem);
    let commit = comma_separated_commit_expr(&stem, &values_expr, "evt.target.value");
    format!(
        "if ((evt.key === 'Enter' || evt.key === ',') && !evt.isComposing) {{\n  evt.preventDefault();\n  {commit}\n}} else if (evt.key === 'Backspace' && String(${stem}_draft || '').trim() === '' && ({values_expr}).length > 0) {{\n  ${stem}_values = ({values_expr}).slice(0, -1);\n}}"
    )
}

#[must_use]
/// Computes comma separated entry input expr for the component's markup or client-side bindings.
pub fn commaSeparatedEntryInputExpr(props: &InputProps) -> String {
    format!(
        "if (/[,\\n]/.test(String(evt.target.value || ''))) {{ {} }}",
        commaSeparatedCommitExpr(props, "evt.target.value")
    )
}

#[must_use]
/// Computes comma separated entry blur expr for the component's markup or client-side bindings.
pub fn commaSeparatedEntryBlurExpr(props: &InputProps) -> String {
    commaSeparatedCommitExpr(props, "evt.target.value")
}

/// Builds the commit expression from a precomputed signal stem and normalized-values expression.
fn comma_separated_commit_expr(stem: &str, values_expr: &str, source_expr: &str) -> String {
    format!(
        "const raw = String({source_expr} || '').trim();\nif (raw === '') {{\n  ${stem}_draft = '';\n}} else {{\n  const next = raw.split(/[,\\n]/g).map((value) => value.trim()).filter((value) => value !== '');\n  if (next.length === 0) {{\n    ${stem}_draft = '';\n  }} else {{\n    const seen = new Set({values_expr});\n    const additions = next.filter((value) => {{\n      if (seen.has(value)) {{\n        return false;\n      }}\n      seen.add(value);\n      return true;\n    }});\n    ${stem}_values = [...({values_expr}), ...additions];\n    ${stem}_draft = '';\n  }}\n}}"
    )
}

#[must_use]
/// Computes comma separated commit expr for the component's markup or client-side bindings.
pub fn commaSeparatedCommitExpr(props: &InputProps, source_expr: &str) -> String {
    let stem = commaSeparatedSignalStem(props);
    let values_expr = comma_separated_normalized_values_expr(&stem);
    comma_separated_commit_expr(&stem, &values_expr, source_expr)
}

/// Builds the list render effect expression from a precomputed normalized-values expression.
fn comma_separated_render_effect_expr(values_expr: &str) -> String {
    format!(
        "const root = el.closest('[data-comma-token-input=\"true\"]');\nconst template = root instanceof HTMLElement ? root.querySelector('template[data-comma-token-template=\"true\"]') : null;\nif (!(root instanceof HTMLElement) || !(template instanceof HTMLTemplateElement)) {{\n  return;\n}}\nel.replaceChildren();\nconst values = {values_expr};\nfor (let index = 0; index < values.length; index += 1) {{\n  const value = values[index];\n  const fragment = template.content.cloneNode(true);\n  const label = fragment.querySelector('[data-comma-token-label=\"true\"]');\n  const remove = fragment.querySelector('[data-comma-token-remove=\"true\"]');\n  if (label instanceof HTMLElement) {{\n    label.textContent = value;\n  }}\n  if (remove instanceof HTMLButtonElement) {{\n    remove.dataset.commaTokenIndex = String(index);\n    remove.dataset.commaTokenValue = value;\n    const templateText = root.dataset.commaTokenRemoveLabelTemplate || 'Remove %s';\n    remove.setAttribute('aria-label', templateText.replace('%s', value));\n  }}\n  el.appendChild(fragment);\n}}\nroot.dataset.commaTokenEmpty = values.length === 0 ? 'true' : 'false';"
    )
}

#[must_use]
/// Computes comma separated render effect expr for the component's markup or client-side bindings.
pub fn commaSeparatedRenderEffectExpr(props: &InputProps) -> String {
    let stem = commaSeparatedSignalStem(props);
    let values_expr = comma_separated_normalized_values_expr(&stem);
    comma_separated_render_effect_expr(&values_expr)
}

/// Builds the normalized-values expression from a precomputed signal stem.
fn comma_separated_normalized_values_expr(stem: &str) -> String {
    format!(
        "(Array.isArray(${stem}_values) ? ${stem}_values : String(${stem}_values || '').split(',').map((value) => value.trim()).filter((value) => value !== ''))"
    )
}

#[must_use]
/// Computes comma separated normalized values expr for the component's markup or client-side bindings.
pub fn commaSeparatedNormalizedValuesExpr(props: &InputProps) -> String {
    let stem = commaSeparatedSignalStem(props);
    comma_separated_normalized_values_expr(&stem)
}

/// Appends `value` escaped for JS string literals (`\`, `'`, `"`) in a single byte scan.
fn push_js_string_content(output: &mut String, value: &str) {
    let mut last = 0;
    for (index, byte) in value.bytes().enumerate() {
        let escaped = match byte {
            b'\\' => "\\\\",
            b'\'' => "\\'",
            b'"' => "\\\"",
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

#[must_use]
/// Renders comma separated input with label markup.
pub fn CommaSeparatedInputWithLabel(
    props: &InputProps,
    label: impl Into<String>,
    helper_text: impl Into<String>,
) -> Markup {
    let label = label.into();
    let helper_text = helper_text.into();
    let stem = commaSeparatedSignalStem(props);
    let values_expr = comma_separated_normalized_values_expr(&stem);
    let root_attrs = comma_separated_root_attrs(props, &stem, &values_expr);
    let hidden_attrs = comma_separated_hidden_attrs(props, &stem);
    let shell_attrs = comma_separated_shell_attrs(&stem, &values_expr);
    let list_attrs = comma_separated_list_attrs(&values_expr);
    let entry_attrs = comma_separated_entry_attrs(props, &stem, &values_expr);
    let entry_id = CommaSeparatedEntryID(props);
    crate::html! {
        div class="space-y-1.5" {
            @if !label.is_empty() {
                label for=(&entry_id) class=(label_classes(props)) {
                    (&label)
                    @if props.interaction.required {
                        span class="text-destructive ml-1" aria-label=(shared::default_strings().input_required_aria_label) {
                            (shared::default_strings().input_required_symbol)
                        }
                    }
                }
            }
            div
                class="space-y-2"
                data-comma-token-remove-label-template=(shared::default_strings().badge_remove_aria_label)
                ..(&root_attrs)
            {
                input
                    type="hidden"
                    name=[optional(&props.name)]
                    id=(CommaSeparatedHiddenID(props))
                    value=(CommaSeparatedValueString(&props.value))
                ..(&hidden_attrs)
                {}
                div
                    class=(CommaSeparatedContainerClasses(props))
                ..(&shell_attrs)
                {
                    div
                        class="flex flex-wrap items-center gap-2"
                ..(&list_attrs)
                    {}
                    input
                        type="text"
                        id=(&entry_id)
                        class=(CommaSeparatedEntryClasses(props))
                        placeholder=[optional(&props.placeholder)]
                        disabled[props.interaction.disabled]
                        readonly[props.interaction.read_only]
                        aria-label=(&label)
                ..(&entry_attrs)
                    {}
                }
                template data-comma-token-template="true" {
                    span class="inline-flex items-center rounded-full bg-primary text-primary-foreground px-2 py-0.5 text-xs font-medium gap-1.5 pr-1 max-w-full" data-comma-token-chip-template="true" {
                        span class="truncate max-w-[12rem]" data-comma-token-label="true" {}
                        button type="button" class="inline-flex size-5 items-center justify-center rounded-full bg-primary-foreground/15 text-primary-foreground transition-colors hover:bg-primary-foreground/25 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-foreground/35" data-comma-token-remove="true" aria-label=(shared::default_strings().badge_remove_aria_label) {
                            "×"
                        }
                    }
                }
            }
            @if !helper_text.is_empty() && !props.feedback.error {
                p class="text-xs text-muted-foreground" { (&helper_text) }
            }
            @if props.feedback.error && props.feedback.show_error && !props.error_message.is_empty() {
                p id=(props.get_error_id()) class="mt-1.5 text-xs text-destructive" role="alert" { (&props.error_message) }
            }
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    /// Computes html icon for the component's markup or client-side bindings.
    fn html_icon() -> Markup {
        html! { span class="icon" { "I" } }
    }

    #[test]
    /// Verifies input props helpers cover defaults states attrs and labels.
    fn input_props_helpers_cover_defaults_states_attrs_and_labels() {
        let props = InputProps::default();
        assert_eq!(props.input_type, INPUT_TYPE_TEXT);
        assert_eq!(props.size, shared::SIZE_MD);
        assert!(props.feedback.show_error);
        assert_eq!(
            props.base_classes(),
            "flex w-full border border-input bg-transparent shadow-sm placeholder:text-muted-foreground input-hover-border focus-visible:outline-none focus-visible:border-ring focus-visible:shadow-[0_0_0_2px_var(--ring)] disabled:cursor-not-allowed disabled:opacity-50 transition-[border-color,box-shadow] duration-150"
        );
        assert_eq!(props.state_classes(), "");
        assert_eq!(props.build_wrapper_classes(), "relative");
        assert!(
            props
                .build_classes()
                .contains("h-10 px-3 py-2 text-sm rounded-md")
        );
        assert!(
            props
                .build_textarea_classes()
                .contains("resize-y min-h-[80px]")
        );
        assert_eq!(props.get_error_id(), "");

        let props = InputProps::default()
            .with_type(INPUT_TYPE_NUMBER)
            .with_name("age")
            .with_id("age")
            .with_placeholder("Age")
            .with_value("42")
            .with_size(shared::SIZE_LG)
            .with_disabled(true)
            .with_read_only(true)
            .with_required(true)
            .with_error(true, "Bad")
            .with_show_error(false)
            .with_full_width(true)
            .with_class("extra")
            .with_aria_label("Age field")
            .with_aria_described_by("age-help")
            .with_aria_invalid(true)
            .with_min("1")
            .with_max("100")
            .with_step("1")
            .with_pattern("[0-9]+")
            .with_autocomplete("off")
            .with_attribute("data-testid", "age-input");
        assert_eq!(props.get_error_id(), "age-error");
        assert_eq!(
            props.state_classes(),
            "border-2 border-destructive focus-visible:shadow-[0_0_0_2px_var(--destructive)] animate-shake"
        );
        assert!(
            props
                .build_classes()
                .contains("h-12 px-4 py-3 text-base rounded-lg")
        );
        assert!(props.build_classes().contains("w-full extra"));
        assert_eq!(
            label_classes(&props),
            "text-sm font-medium leading-none peer-disabled:cursor-not-allowed peer-disabled:opacity-70 text-destructive"
        );
        let attrs = props.build_attributes();
        assert_eq!(shared::attr_value(&attrs, "min"), Some("1"));
        assert_eq!(shared::attr_value(&attrs, "max"), Some("100"));
        assert_eq!(shared::attr_value(&attrs, "step"), Some("1"));
        assert_eq!(shared::attr_value(&attrs, "pattern"), Some("[0-9]+"));
        assert_eq!(shared::attr_value(&attrs, "autocomplete"), Some("off"));
        assert_eq!(shared::attr_value(&attrs, "aria-label"), Some("Age field"));
        assert_eq!(
            shared::attr_value(&attrs, "aria-describedby"),
            Some("age-help")
        );
        assert_eq!(shared::attr_value(&attrs, "aria-invalid"), Some("true"));
        assert_eq!(shared::attr_value(&attrs, "data-testid"), Some("age-input"));

        let date_props = DatePickerPropsFromInput(&props);
        assert_eq!(date_props.name, "age");
        assert_eq!(date_props.id, "age");
        assert_eq!(date_props.placeholder, "Age");
        assert_eq!(date_props.value, "42");
        assert_eq!(date_props.size, shared::SIZE_LG);
        assert!(date_props.interaction.disabled);
        assert!(date_props.interaction.read_only);
        assert!(date_props.interaction.required);
        assert!(date_props.feedback.error);
        assert!(date_props.feedback.show_error);
        assert!(date_props.full_width);
        assert_eq!(date_props.class, "extra");
        assert_eq!(date_props.aria_label, "Age field");
        assert_eq!(date_props.aria_described_by, "age-help");
        assert!(date_props.aria_invalid);
        assert_eq!(date_props.min, "1");
        assert_eq!(date_props.max, "100");
        assert_eq!(
            date_props.attributes.get("data-testid").map(String::as_str),
            Some("age-input")
        );

        let attr_id_props = DatePickerPropsFromInput(
            &InputProps::default()
                .with_name("birthdate")
                .with_attribute("id", "birthdate-id"),
        );
        assert_eq!(attr_id_props.id, "birthdate-id");
        assert_eq!(attr_id_props.name, "birthdate");

        let success = InputProps::default().with_success(true);
        assert_eq!(
            success.state_classes(),
            "border-2 border-success focus-visible:shadow-[0_0_0_2px_var(--success)]"
        );
    }

    #[test]
    /// Verifies input textarea and labeled variations render real html.
    fn input_textarea_and_labeled_variations_render_real_html() {
        let props = InputProps::default()
            .with_type(INPUT_TYPE_EMAIL)
            .with_id("email")
            .with_name("email")
            .with_placeholder("<Email>")
            .with_value("a@example.com")
            .with_required(true)
            .with_error(true, "<Bad>")
            .with_autocomplete("email")
            .with_attribute("data-on:input", "$email = evt.target.value");
        let rendered = Input(&props).into_string();
        assert!(rendered.starts_with("<div class=\"relative\">"));
        assert!(rendered.contains("type=\"email\""));
        assert!(rendered.contains("name=\"email\""));
        assert!(rendered.contains("placeholder=\"&lt;Email&gt;\""));
        assert!(rendered.contains("value=\"a@example.com\""));
        assert!(rendered.contains("required"));
        assert!(rendered.contains("autocomplete=\"email\""));
        assert!(rendered.contains("aria-describedby=\"email-error\""));
        assert!(rendered.contains("data-on:input=\"$email = evt.target.value\""));
        assert!(rendered.contains("<p id=\"email-error\" class=\"mt-1.5 text-xs text-destructive\" role=\"alert\">&lt;Bad&gt;</p>"));

        let labeled = InputWithLabel(&props, "<Email>", "hidden while error").into_string();
        assert!(labeled.contains("<label for=\"email\" class=\"text-sm font-medium"));
        assert!(labeled.contains("&lt;Email&gt;"));
        assert!(labeled.contains("aria-label=\"required\">*</span>"));
        assert!(!labeled.contains("hidden while error"));

        let textarea_props = InputProps::default()
            .with_id("bio")
            .with_name("bio")
            .with_placeholder("Bio")
            .with_value("<hello>")
            .with_required(true)
            .with_full_width(true)
            .with_attribute("data-bind", "bio");
        let textarea = TextAreaWithLabel(&textarea_props, "Bio", "Help", 5).into_string();
        assert!(textarea.contains("<textarea name=\"bio\" id=\"bio\" placeholder=\"Bio\""));
        assert!(textarea.contains(r#"aria-label="required">*"#));
        assert!(textarea.contains("rows=\"5\""));
        assert!(textarea.contains("data-bind=\"bio\""));
        assert!(textarea.contains("&lt;hello&gt;</textarea>"));
        assert!(textarea.contains("<p class=\"text-xs text-muted-foreground\">Help</p>"));

        let textarea_error = TextArea(
            &InputProps::default()
                .with_id("bio-error")
                .with_error(true, "Bad bio"),
            3,
        )
        .into_string();
        assert!(textarea_error.contains(r#"id="bio-error-error""#));
        assert!(textarea_error.contains("Bad bio"));
    }

    #[test]
    /// Verifies floating icon password and convenience inputs render expected html.
    fn floating_icon_password_and_convenience_inputs_render_expected_html() {
        let props = InputProps::default()
            .with_id("pwd")
            .with_name("pwd")
            .with_required(true)
            .with_error(true, "Required")
            .with_class("custom")
            .with_autocomplete("current-password");
        assert_eq!(
            floatingGroupClasses(&props),
            "floating-input-group is-invalid"
        );
        assert_eq!(
            floatingInputClasses(&props),
            "floating-input-field pl-3 custom"
        );
        assert_eq!(
            floatingInputWithIconClasses(&props),
            "floating-input-field pl-11 custom"
        );
        assert_eq!(passwordSignalInit("showPwd"), "{ showPwd: false }");
        assert_eq!(
            passwordInputAttributes(&props, "showPwd")
                .get("data-attr:type")
                .map(String::as_str),
            Some("$showPwd ? 'text' : 'password'")
        );

        let floating = FloatingInput(&props, "Password", "").into_string();
        assert!(floating.contains("class=\"floating-input-group is-invalid\""));
        assert!(floating.contains("placeholder=\" \""));
        assert!(floating.contains("class=\"floating-input-label\""));
        assert!(floating.contains("role=\"alert\">Required</p>"));

        let with_icon = FloatingInputWithIcon(&props, "Password", "", html_icon()).into_string();
        assert!(
            with_icon
                .contains("<div class=\"floating-input-icon\"><span class=\"icon\">I</span></div>")
        );
        assert!(with_icon.contains("style=\"left: 2.75rem;\""));

        let password = FloatingPasswordInput(&props, "Password", "", "showPwd").into_string();
        assert!(password.contains("data-signals=\"{ showPwd: false }\""));
        assert!(password.contains("data-attr:type="));
        assert!(password.contains("$showPwd ?"));
        assert!(password.contains("text"));
        assert!(password.contains("password"));
        assert!(password.contains("data-on:click=\"$showPwd = !$showPwd\""));
        assert!(password.contains("data-show=\"!$showPwd\""));
        assert!(password.contains("data-show=\"$showPwd\""));

        assert!(
            SearchInput("q", "q", "Search", shared::SIZE_SM)
                .into_string()
                .contains("type=\"search\"")
        );
        assert!(
            EmailInput("email", "email", "Email", true)
                .into_string()
                .contains("autocomplete=\"email\"")
        );
        assert!(
            PasswordInput("password", "password", "Password", false)
                .into_string()
                .contains("type=\"password\"")
        );
        let number = NumberInput("age", "age", "Age", "1", "10", "1").into_string();
        assert!(number.contains("type=\"number\""));
        assert!(number.contains("min=\"1\""));
        assert!(number.contains("max=\"10\""));
        assert!(number.contains("step=\"1\""));
        assert!(
            URLInput("site", "site", "Site")
                .into_string()
                .contains("https://")
        );
        assert!(
            TelInput("phone", "phone", "Phone")
                .into_string()
                .contains("type=\"tel\"")
        );
    }

    #[test]
    /// Verifies icon input variations render left right and errors.
    fn icon_input_variations_render_left_right_and_errors() {
        let props = InputProps::default()
            .with_id("search")
            .with_name("search")
            .with_placeholder("Search")
            .with_error(true, "Bad");
        let left = InputWithIcon(&props, "left", html_icon()).into_string();
        assert!(left.contains("absolute left-3 top-1/2"));
        assert!(left.contains("pl-10"));
        assert!(left.contains("id=\"search-error\""));

        let right = InputWithIcon(&props, "right", html_icon()).into_string();
        assert!(right.contains("pr-10"));
        assert!(right.contains("absolute right-3 top-1/2"));
    }

    #[test]
    /// Verifies comma separated helpers cover normalization signals attrs and expressions.
    fn comma_separated_helpers_cover_normalization_signals_attrs_and_expressions() {
        let props = InputProps::default()
            .with_id("Team Tags")
            .with_name("tags")
            .with_value(" alpha, beta, alpha, ,gamma ")
            .with_placeholder("Add tag")
            .with_size(shared::SIZE_SM)
            .with_full_width(true)
            .with_error(true, "Bad")
            .with_read_only(true);
        assert_eq!(
            NormalizeCommaSeparatedValues(" a, b, a,, c "),
            vec!["a", "b", "c"]
        );
        assert_eq!(CommaSeparatedValueString(" a, b, a,, c "), "a, b, c");
        assert_eq!(CommaSeparatedEntryID(&props), "Team Tags-entry");
        assert_eq!(CommaSeparatedHiddenID(&props), "Team Tags-hidden");
        assert_eq!(commaSeparatedBaseID(&props), "Team Tags");
        assert_eq!(commaSeparatedSignalStem(&props), "team_tags");
        assert_eq!(
            commaSeparatedBaseID(&InputProps::default().with_name("Only Name")),
            "Only Name"
        );
        assert_eq!(
            commaSeparatedSignalStem(&InputProps::default().with_id("A---B")),
            "a_b"
        );
        assert_eq!(
            commaSeparatedSignalStem(&InputProps::default().with_id("!!!")),
            "comma_values"
        );
        assert_eq!(CommaSeparatedValuesSignal(&props), "team_tags_values");
        assert_eq!(CommaSeparatedDraftSignal(&props), "team_tags_draft");
        assert_eq!(CommaSeparatedCSVSignal(&props), "team_tags_csv");
        assert!(CommaSeparatedContainerClasses(&props).contains("w-full"));
        assert!(CommaSeparatedContainerClasses(&props).contains("border-destructive"));
        assert!(CommaSeparatedEntryClasses(&props).contains("text-xs"));
        assert!(
            CommaSeparatedSignals(&props)
                .contains("team_tags_values: [\"alpha\",\"beta\",\"gamma\"]")
        );
        assert!(CommaSeparatedSignals(&props).contains("team_tags_csv: 'alpha, beta, gamma'"));
        assert_eq!(
            CommaSeparatedRootAttributes(&props)
                .get("data-comma-token-locked")
                .map(String::as_str),
            Some("true")
        );
        assert_eq!(
            CommaSeparatedHiddenAttributes(&props)
                .get("data-bind")
                .map(String::as_str),
            Some("team_tags_csv")
        );
        assert_eq!(
            CommaSeparatedShellAttributes(&props)
                .get("data-comma-token-shell")
                .map(String::as_str),
            Some("true")
        );
        assert_eq!(
            CommaSeparatedListAttributes(&props)
                .get("data-comma-token-list")
                .map(String::as_str),
            Some("true")
        );
        assert_eq!(
            CommaSeparatedEntryAttributes(&props)
                .get("data-bind")
                .map(String::as_str),
            Some("team_tags_draft")
        );
        assert_eq!(
            CommaSeparatedEntryAttributes(&props)
                .get("aria-invalid")
                .map(String::as_str),
            Some("true")
        );
        assert!(commaSeparatedShellClickExpr(&props).contains("data-comma-token-remove"));
        assert!(commaSeparatedEntryKeydownExpr(&props).contains("evt.key === 'Enter'"));
        assert!(commaSeparatedEntryInputExpr(&props).contains("/[,\\n]/"));
        assert!(
            commaSeparatedEntryBlurExpr(&props).contains("const raw = String(evt.target.value")
        );
        assert!(
            commaSeparatedCommitExpr(&props, "source")
                .contains("const raw = String(source || '').trim();")
        );
        assert!(
            commaSeparatedRenderEffectExpr(&props).contains("template[data-comma-token-template")
        );
        assert!(commaSeparatedNormalizedValuesExpr(&props).contains("$team_tags_values"));

        let numeric = InputProps::default().with_id("123 start");
        assert_eq!(commaSeparatedSignalStem(&numeric), "csv_123_start");
        let fallback = InputProps::default();
        assert_eq!(commaSeparatedSignalStem(&fallback), "comma_values");
    }

    #[test]
    /// Verifies comma separated component renders all interactive datastar parts.
    fn comma_separated_component_renders_all_interactive_datastar_parts() {
        let props = InputProps::default()
            .with_name("tags")
            .with_id("tags")
            .with_value("red, blue")
            .with_placeholder("Add")
            .with_required(true);
        let rendered =
            CommaSeparatedInputWithLabel(&props, "Tags", "Comma separated").into_string();
        assert!(rendered.starts_with("<div class=\"space-y-1.5\">"));
        assert!(rendered.contains("<label for=\"tags-entry\""));
        assert!(rendered.contains("aria-label=\"required\">*</span>"));
        assert!(rendered.contains("data-comma-token-input=\"true\""));
        assert!(rendered.contains("data-signals=\"{ tags_values: ["));
        assert!(rendered.contains("data-effect=\"$tags_csv = "));
        assert!(rendered.contains("<input type=\"hidden\" name=\"tags\" id=\"tags-hidden\" value=\"red, blue\" data-bind=\"tags_csv\""));
        assert!(rendered.contains("data-comma-token-shell=\"true\""));
        assert!(rendered.contains("data-on:click=\"if (el.dataset.commaTokenLocked"));
        assert!(rendered.contains("data-comma-token-list=\"true\""));
        assert!(rendered.contains("data-comma-token-entry=\"true\""));
        assert!(rendered.contains("data-bind=\"tags_draft\""));
        assert!(rendered.contains("data-on:keydown=\"if ((evt.key ==="));
        assert!(rendered.contains("Enter"));
        assert!(rendered.contains("<template data-comma-token-template=\"true\">"));
        assert!(rendered.contains("data-comma-token-chip-template=\"true\""));
        assert!(rendered.contains("data-comma-token-label=\"true\""));
        assert!(rendered.contains("data-comma-token-remove=\"true\""));
        assert!(
            rendered.contains("<p class=\"text-xs text-muted-foreground\">Comma separated</p>")
        );

        let error = CommaSeparatedInputWithLabel(
            &InputProps::default()
                .with_id("tags")
                .with_error(true, "Invalid tags"),
            "Tags",
            "Hidden",
        )
        .into_string();
        assert!(error.contains(r#"id="tags-error""#));
        assert!(error.contains("Invalid tags"));
        assert!(!error.contains("Hidden"));
    }
}

/// Reusable command-key search input and shortcut state.
#[derive(Clone, Debug, Default)]
pub struct CommandSearchInputProps {
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// Current value used to render the component.
    pub value: String,
    /// Prompt displayed while the input has no value.
    pub placeholder: String,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// Client-side signal bound to the input value.
    pub bind_signal: String,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Displayed shortcut label.
    pub shortcut_label: String,
    /// Prefix used when rendering this component.
    pub prefix: String,
    /// Whether to enable enable global shortcut for this component.
    pub enable_global_shortcut: bool,
    /// Whether the component stretches to the full width of its container.
    pub full_width: bool,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for the input element.
    pub input_class: String,
    /// Additional CSS classes for the shortcut element.
    pub shortcut_class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Named HTML attributes supplied for the input element.
    pub input_attributes: BTreeMap<String, String>,
}
#[must_use]
/// Renders command search input id markup.
pub fn CommandSearchInputID(p: &CommandSearchInputProps) -> String {
    if !p.id.trim().is_empty() {
        p.id.trim().into()
    } else if !p.name.trim().is_empty() {
        format!("{}-search", p.name.trim())
    } else {
        "command-search".into()
    }
}
/// Escapes `\`, `'`, `\n`, and `\r` for a single-quoted JS string in a single byte scan.
fn escape_js_single_quoted(value: &str) -> std::borrow::Cow<'_, str> {
    if !value
        .bytes()
        .any(|byte| matches!(byte, b'\\' | b'\'' | b'\n' | b'\r'))
    {
        return std::borrow::Cow::Borrowed(value);
    }
    let mut output = String::with_capacity(value.len() + 8);
    let mut last = 0;
    for (index, byte) in value.bytes().enumerate() {
        let escaped = match byte {
            b'\\' => "\\\\",
            b'\'' => "\\'",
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
    std::borrow::Cow::Owned(output)
}

#[must_use]
/// Renders command search input attributes markup. Emits client-side event bindings for its controls.
pub fn CommandSearchInputAttributes(p: &CommandSearchInputProps) -> BTreeMap<String, String> {
    let mut attrs = p.input_attributes.clone();
    attrs.insert("aria-keyshortcuts".into(), "Control+K Meta+K".into());
    if !p.bind_signal.trim().is_empty() {
        attrs.insert("data-bind".into(), p.bind_signal.trim().into());
    }
    attrs.entry("data-on:keydown".into()).or_insert_with(||"if (evt.key === 'Enter') { evt.preventDefault(); evt.currentTarget.form?.requestSubmit(); }".into());
    if p.enable_global_shortcut {
        let raw_id = CommandSearchInputID(p);
        let id = escape_js_single_quoted(&raw_id);
        attrs.insert("data-on:keydown__window".into(),format!("if ((evt.ctrlKey || evt.metaKey) && evt.key && evt.key.toLowerCase() === 'k') {{ evt.preventDefault(); document.getElementById('{id}')?.focus(); }}"));
    }
    attrs
}
#[must_use]
/// Renders command search input markup.
pub fn CommandSearchInput(p: &CommandSearchInputProps) -> Markup {
    let attrs = CommandSearchInputAttributes(p);
    let size = if matches!(p.size, shared::SIZE_LG | shared::SIZE_XL) {
        "h-12 text-sm"
    } else {
        "h-10 text-sm"
    };
    let classes = shared::build_classes(&[
        size,
        "w-full min-w-0 rounded-xl border border-[var(--control-border,var(--input))] bg-card pl-10 pr-10 font-mono text-foreground caret-primary shadow-sm transition-[border-color,box-shadow,background-color] duration-150 placeholder:text-muted-foreground hover:border-ring focus:border-ring focus:outline-none focus:ring-0 focus:shadow-[0_0_0_2px_var(--ring)] focus-visible:border-ring focus-visible:outline-none focus-visible:ring-0 focus-visible:shadow-[0_0_0_2px_var(--ring)] disabled:cursor-not-allowed disabled:opacity-50 sm:pr-28",
        &p.input_class,
    ]);
    crate::html! {div class=(shared::build_classes(&["group relative min-w-0",if p.full_width{"w-full"}else{"max-w-xl"},&p.class])) ..(&p.attributes) {
        span aria-hidden="true" class="pointer-events-none absolute left-4 top-1/2 -translate-y-1/2 select-none font-mono text-lg font-bold leading-none text-primary" {(if p.prefix.trim().is_empty(){">"}else{p.prefix.trim()})}
        input type="search" name=[optional(&p.name)] id=(CommandSearchInputID(p)) value=[optional(&p.value)] placeholder=[optional(&p.placeholder)] class=(classes) autocomplete="off" aria-label=(if p.aria_label.is_empty(){"Search"}else{&p.aria_label}) ..(&attrs);
        div class="pointer-events-none absolute right-3 top-1/2 -translate-y-1/2 flex items-center gap-1" {
            kbd aria-hidden="true" class=(shared::build_classes(&["hidden max-w-[7.25rem] select-none items-center justify-center rounded-md border border-[var(--control-border,var(--input))] bg-muted px-2 py-0.5 font-mono text-xs leading-5 text-muted-foreground shadow-sm sm:inline-flex",&p.shortcut_class])) {(if p.shortcut_label.trim().is_empty(){"Ctrl/Cmd+K"}else{p.shortcut_label.trim()})}
        }
    }}
}
