//! Textarea markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "textarea",
        name: "Textarea",
    },
    ComponentInfo {
        family: "unstyled",
        module: "textarea",
        name: "TextareaWithLabel",
    },
    ComponentInfo {
        family: "unstyled",
        module: "textarea",
        name: "AutoGrowTextarea",
    },
    ComponentInfo {
        family: "unstyled",
        module: "textarea",
        name: "TextareaWithCharCount",
    },
    ComponentInfo {
        family: "unstyled",
        module: "textarea",
        name: "RichTextarea",
    },
];

/// Token selecting resize none (`none`).
pub const RESIZE_NONE: &str = "none";
/// Token selecting resize vertical (`vertical`).
pub const RESIZE_VERTICAL: &str = "vertical";
/// Token selecting resize horizontal (`horizontal`).
pub const RESIZE_HORIZONTAL: &str = "horizontal";
/// Token selecting resize both (`both`).
pub const RESIZE_BOTH: &str = "both";

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
/// Value describing textarea input state in component rendering.
pub struct TextareaInputState {
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
    /// Whether the input value is displayed without allowing edits.
    pub read_only: bool,
    /// Whether the form control requires a value for submission.
    pub required: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
/// Value describing textarea validation in component rendering.
pub struct TextareaValidation {
    /// Error content or state displayed by the component.
    pub error: bool,
    /// Whether to display error.
    pub show_error: bool,
    /// Whether assistive technology should treat the field value as invalid.
    pub aria_invalid: bool,
}

impl Default for TextareaValidation {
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
/// Configuration for rendering textarea markup.
pub struct TextareaProps {
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Prompt displayed while the input has no value.
    pub placeholder: String,
    /// Current value used to render the component.
    pub value: String,
    /// Rows used when rendering this component.
    pub rows: i32,
    /// Cols used when rendering this component.
    pub cols: i32,
    /// Resize used when rendering this component.
    pub resize: &'static str,
    /// Upper limit for length.
    pub max_length: i32,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Input used when rendering this component.
    pub input: TextareaInputState,
    /// Validation configuration used by the form or field.
    pub validation: TextareaValidation,
    /// Validation message displayed for an invalid value.
    pub error_message: String,
    /// Whether the textarea resizes as its content changes.
    pub auto_grow: bool,
    /// Whether to display char count.
    pub show_char_count: bool,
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
}

impl Default for TextareaProps {
    /// Creates the initial property values with `cols = 0`, `max_length = 0`, `size = shared::SIZE_MD`, `auto_grow = false`, `show_char_count = false`.
    fn default() -> Self {
        Self {
            name: String::new(),
            id: String::new(),
            placeholder: String::new(),
            value: String::new(),
            rows: 4,
            cols: 0,
            resize: RESIZE_VERTICAL,
            max_length: 0,
            size: shared::SIZE_MD,
            input: TextareaInputState::default(),
            validation: TextareaValidation::default(),
            error_message: String::new(),
            auto_grow: false,
            show_char_count: false,
            full_width: true,
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_label: String::new(),
            aria_described_by: String::new(),
        }
    }
}

impl TextareaProps {
    #[must_use]
    /// Sets `name` and returns the updated properties. Name used to identify this value in forms or component state.
    pub fn with_name(mut self, name: impl Into<String>) -> Self {
        self.name = name.into();
        self
    }

    #[must_use]
    /// Sets `id` and returns the updated properties. DOM identifier used to associate this element with labels and controls.
    pub fn with_id(mut self, id: impl Into<String>) -> Self {
        self.id = id.into();
        self
    }

    #[must_use]
    /// Sets `placeholder` and returns the updated properties. Prompt displayed while the input has no value.
    pub fn with_placeholder(mut self, placeholder: impl Into<String>) -> Self {
        self.placeholder = placeholder.into();
        self
    }

    #[must_use]
    /// Sets `value` and returns the updated properties. Current value used to render the component.
    pub fn with_value(mut self, value: impl Into<String>) -> Self {
        self.value = value.into();
        self
    }

    #[must_use]
    /// Sets `rows` and returns the updated properties.
    pub const fn with_rows(mut self, rows: i32) -> Self {
        self.rows = rows;
        self
    }

    #[must_use]
    /// Sets `cols` and returns the updated properties.
    pub const fn with_cols(mut self, cols: i32) -> Self {
        self.cols = cols;
        self
    }

    #[must_use]
    /// Sets `resize` and returns the updated properties.
    pub const fn with_resize(mut self, resize: &'static str) -> Self {
        self.resize = resize;
        self
    }

    #[must_use]
    /// Sets `max_length` and returns the updated properties.
    pub const fn with_max_length(mut self, max_length: i32) -> Self {
        self.max_length = max_length;
        self
    }

    #[must_use]
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, size: &'static str) -> Self {
        self.size = size;
        self
    }

    #[must_use]
    /// Sets `input.disabled` and returns the updated properties.
    pub const fn with_disabled(mut self, disabled: bool) -> Self {
        self.input.disabled = disabled;
        self
    }

    #[must_use]
    /// Sets `input.read_only` and returns the updated properties.
    pub const fn with_read_only(mut self, read_only: bool) -> Self {
        self.input.read_only = read_only;
        self
    }

    #[must_use]
    /// Sets `input.required` and returns the updated properties.
    pub const fn with_required(mut self, required: bool) -> Self {
        self.input.required = required;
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
    pub const fn with_show_error(mut self, show_error: bool) -> Self {
        self.validation.show_error = show_error;
        self
    }

    #[must_use]
    /// Sets `auto_grow` and returns the updated properties. Whether the textarea resizes as its content changes.
    pub const fn with_auto_grow(mut self, auto_grow: bool) -> Self {
        self.auto_grow = auto_grow;
        self
    }

    #[must_use]
    /// Sets `show_char_count` and returns the updated properties.
    pub const fn with_show_char_count(mut self, show: bool) -> Self {
        self.show_char_count = show;
        self
    }

    #[must_use]
    /// Sets `full_width` and returns the updated properties. Whether the component stretches to the full width of its container.
    pub const fn with_full_width(mut self, full_width: bool) -> Self {
        self.full_width = full_width;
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
    pub fn with_aria_label(mut self, label: impl Into<String>) -> Self {
        self.aria_label = label.into();
        self
    }

    #[must_use]
    /// Sets `aria_described_by` and returns the updated properties. IDs of elements that provide an accessible description.
    pub fn with_aria_described_by(mut self, described_by: impl Into<String>) -> Self {
        self.aria_described_by = described_by.into();
        self
    }

    #[must_use]
    /// Computes classes from `size`, `get_resize_classes`, `validation`, `full_width`, `auto_grow`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "w-full border-0 bg-transparent focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 placeholder:text-muted-foreground disabled:cursor-not-allowed disabled:opacity-50 transition-all duration-150",
            shared::textarea_size_classes(self.size),
            self.get_resize_classes(),
            if self.validation.error {
                "border-destructive focus-visible:ring-destructive"
            } else {
                ""
            },
            if self.full_width { "w-full" } else { "" },
            if self.auto_grow { "min-h-[80px]" } else { "" },
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Computes resize classes from `resize`.
    pub fn get_resize_classes(&self) -> &'static str {
        match self.resize {
            RESIZE_NONE => "resize-none",
            RESIZE_HORIZONTAL => "resize-x",
            RESIZE_BOTH => "resize",
            _ => "resize-y",
        }
    }

    #[must_use]
    /// Computes wrapper classes from `full_width`.
    pub fn build_wrapper_classes(&self) -> String {
        shared::build_classes(&["relative", if self.full_width { "w-full" } else { "" }])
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
    /// Returns char count id for the current component configuration.
    pub fn get_char_count_id(&self) -> String {
        if self.id.is_empty() {
            String::new()
        } else {
            format!("{}-char-count", self.id)
        }
    }

    #[must_use]
    /// Returns current char count for the current component configuration.
    pub const fn get_current_char_count(&self) -> usize {
        self.value.len()
    }

    #[must_use]
    /// Reports whether at max length for the current configuration.
    pub const fn is_at_max_length(&self) -> bool {
        self.max_length > 0
            && self.get_current_char_count() >= self.max_length.cast_unsigned() as usize
    }
}

#[cfg(test)]
/// Computes textarea described by for the component's markup or client-side bindings.
fn textarea_described_by(
    props: &TextareaProps,
    attrs: &BTreeMap<String, String>,
) -> Option<String> {
    if props.show_char_count && !props.get_char_count_id().is_empty() {
        Some(props.get_char_count_id())
    } else if props.validation.error && !props.get_error_id().is_empty() {
        Some(props.get_error_id())
    } else {
        shared::attr_value(attrs, "aria-describedby").map(str::to_string)
    }
}

/// Resolves `aria-describedby` without cloning `props.attributes`.
fn resolve_textarea_described_by(props: &TextareaProps) -> Option<std::borrow::Cow<'_, str>> {
    if props.show_char_count && !props.id.is_empty() {
        Some(std::borrow::Cow::Owned(format!("{}-char-count", props.id)))
    } else if props.validation.error && !props.id.is_empty() {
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

/// Computes textarea element for the component's markup or client-side bindings.
fn textarea_element(
    props: &TextareaProps,
    prefix_a: &str,
    prefix_b: &str,
    auto_grow_style: bool,
) -> Markup {
    let class_parts = [
        "w-full border-0 bg-transparent focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 placeholder:text-muted-foreground disabled:cursor-not-allowed disabled:opacity-50 transition-all duration-150",
        shared::textarea_size_classes(props.size),
        props.get_resize_classes(),
        if props.validation.error {
            "border-destructive focus-visible:ring-destructive"
        } else {
            ""
        },
        if props.full_width { "w-full" } else { "" },
        if props.auto_grow { "min-h-[80px]" } else { "" },
        prefix_a,
        prefix_b,
        props.class.as_str(),
    ];
    let described_by = resolve_textarea_described_by(props);
    html! {
        textarea
            name=[shared::optional_attr(&props.name)]
            id=[shared::optional_attr(&props.id)]
            placeholder=[if props.placeholder.is_empty() { None } else { Some(props.placeholder.as_str()) }]
            class=(shared::render_classes(&class_parts))
            disabled[props.input.disabled]
            readonly[props.input.read_only]
            required[props.input.required]
            rows=[if props.rows > 0 { Some(props.rows) } else { None }]
            cols=[if props.cols > 0 { Some(props.cols) } else { None }]
            maxlength=[if props.max_length > 0 { Some(props.max_length) } else { None }]
            aria-describedby=[described_by.as_deref()]
            aria-label=[shared::attr_or(&props.attributes, "aria-label", &props.aria_label)]
            aria-invalid=[if props.validation.aria_invalid { Some("true") } else { shared::attr_value(&props.attributes, "aria-invalid") }]
            data-testid=[shared::attr_value(&props.attributes, "data-testid")]
            data-bind=[shared::attr_value(&props.attributes, "data-bind")]
            style=[if auto_grow_style { Some("field-sizing: content; min-height: 80px;") } else { shared::attr_value(&props.attributes, "style") }]
        {
            (&props.value)
        }
    }
}

/// Renders textarea markup with extra prefix classes inserted before `props.class` without cloning `props`.
pub(crate) fn render_textarea_with_prefix_classes(
    props: &TextareaProps,
    prefix_a: &str,
    prefix_b: &str,
) -> Markup {
    let wrapper_classes = ["relative", if props.full_width { "w-full" } else { "" }];
    html! {
        div class=(shared::render_classes(&wrapper_classes)) {
            (textarea_element(props, prefix_a, prefix_b, false))
            @if props.show_char_count && props.max_length > 0 {
                div id=(props.get_char_count_id()) class="absolute bottom-2 right-2 text-xs text-muted-foreground pointer-events-none" {
                    span class=[if props.is_at_max_length() { Some("text-destructive") } else { None }] {
                        (props.get_current_char_count())
                    }
                    "/"
                    (props.max_length)
                }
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
/// Renders textarea markup.
pub fn Textarea(props: &TextareaProps) -> Markup {
    render_textarea_with_prefix_classes(props, "", "")
}

/// Renders textarea-with-label markup using extra prefix classes without cloning `props`.
pub(crate) fn render_textarea_with_label_with_prefix_classes(
    props: &TextareaProps,
    prefix_a: &str,
    prefix_b: &str,
    label: &str,
    helper_text: &str,
) -> Markup {
    html! {
        div class="space-y-2" {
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
                    @if props.max_length > 0 && props.show_char_count {
                        span class="text-muted-foreground text-xs font-normal ml-2" {
                            "(" (props.get_current_char_count()) "/" (props.max_length) ")"
                        }
                    }
                }
            }
            (render_textarea_with_prefix_classes(props, prefix_a, prefix_b))
            @if !helper_text.is_empty() && !props.validation.error {
                p class="text-sm text-muted-foreground" { (helper_text) }
            }
        }
    }
}

#[must_use]
/// Renders textarea with label markup.
pub fn TextareaWithLabel(
    props: &TextareaProps,
    label: impl Into<String>,
    helper_text: impl Into<String>,
) -> Markup {
    let label = label.into();
    let helper_text = helper_text.into();
    render_textarea_with_label_with_prefix_classes(props, "", "", &label, &helper_text)
}

/// Renders auto-grow textarea markup using extra prefix classes without cloning `props`.
pub(crate) fn render_auto_grow_textarea_with_prefix_classes(
    props: &TextareaProps,
    prefix_a: &str,
    prefix_b: &str,
) -> Markup {
    let wrapper_classes = ["relative", if props.full_width { "w-full" } else { "" }];
    html! {
        div class=(shared::render_classes(&wrapper_classes)) data-auto-grow="true" {
            (textarea_element(props, prefix_a, prefix_b, true))
        }
        @if props.validation.error && props.validation.show_error && !props.error_message.is_empty() {
            p id=(props.get_error_id()) class="mt-1 text-sm text-destructive" role="alert" {
                (&props.error_message)
            }
        }
    }
}

#[must_use]
/// Renders auto grow textarea markup.
pub fn AutoGrowTextarea(props: &TextareaProps) -> Markup {
    render_auto_grow_textarea_with_prefix_classes(props, "", "")
}

/// Renders textarea-with-char-count markup using extra prefix classes without cloning `props`.
pub(crate) fn render_textarea_with_char_count_with_prefix_classes(
    props: &TextareaProps,
    prefix_a: &str,
    prefix_b: &str,
    label: &str,
) -> Markup {
    html! {
        div class="space-y-2" {
            @if !label.is_empty() {
                div class="flex justify-between items-center" {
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
                    @if props.max_length > 0 {
                        span class=(shared::render_classes(&[
                            if props.is_at_max_length() { "text-destructive" } else { "" },
                            "text-xs text-muted-foreground",
                        ])) {
                            (props.get_current_char_count()) " / " (props.max_length)
                        }
                    }
                }
            }
            (render_textarea_with_prefix_classes(props, prefix_a, prefix_b))
        }
    }
}

#[must_use]
/// Renders textarea with char count markup.
pub fn TextareaWithCharCount(props: &TextareaProps, label: impl Into<String>) -> Markup {
    let label = label.into();
    render_textarea_with_char_count_with_prefix_classes(props, "", "", &label)
}

/// Renders rich textarea markup using extra prefix classes without cloning `props`.
pub(crate) fn render_rich_textarea_with_prefix_classes(
    props: &TextareaProps,
    prefix_a: &str,
    prefix_b: &str,
    label: &str,
    toolbar_actions: Option<Markup>,
) -> Markup {
    html! {
        div class="space-y-2" {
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
            div class="border border-border rounded-lg overflow-hidden" {
                @if let Some(toolbar) = toolbar_actions {
                    div class="border-b border-border p-2 bg-muted/50" {
                        (toolbar)
                    }
                }
                div class="p-2" {
                    (render_textarea_with_prefix_classes(props, prefix_a, prefix_b))
                }
            }
        }
    }
}

#[must_use]
/// Renders rich textarea markup.
pub fn RichTextarea(
    props: &TextareaProps,
    label: impl Into<String>,
    toolbar_actions: Option<Markup>,
) -> Markup {
    let label = label.into();
    render_rich_textarea_with_prefix_classes(props, "", "", &label, toolbar_actions)
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies defaults match go defaults.
    fn defaults_match_go_defaults() {
        let props = TextareaProps::default();
        assert_eq!(props.size, shared::SIZE_MD);
        assert_eq!(props.rows, 4);
        assert_eq!(props.cols, 0);
        assert_eq!(props.resize, RESIZE_VERTICAL);
        assert!(props.validation.show_error);
        assert!(props.full_width);
        assert!(!props.input.disabled);
        assert!(!props.input.read_only);
        assert!(!props.input.required);
        assert!(!props.validation.error);
    }

    #[test]
    /// Verifies helpers cover resize classes wrapper attrs ids counts and builders.
    fn helpers_cover_resize_classes_wrapper_attrs_ids_counts_and_builders() {
        for (resize, expected) in [
            (RESIZE_NONE, "resize-none"),
            (RESIZE_VERTICAL, "resize-y"),
            (RESIZE_HORIZONTAL, "resize-x"),
            (RESIZE_BOTH, "resize"),
            ("bad", "resize-y"),
        ] {
            assert_eq!(
                TextareaProps::default()
                    .with_resize(resize)
                    .get_resize_classes(),
                expected
            );
        }

        let props = TextareaProps::default()
            .with_name("body")
            .with_id("body")
            .with_placeholder("Write")
            .with_value("hello")
            .with_rows(5)
            .with_cols(20)
            .with_max_length(5)
            .with_size(shared::SIZE_LG)
            .with_disabled(true)
            .with_read_only(true)
            .with_required(true)
            .with_error(true, "Bad")
            .with_show_error(false)
            .with_auto_grow(true)
            .with_show_char_count(true)
            .with_full_width(false)
            .with_class("extra")
            .with_aria_label("Body")
            .with_aria_described_by("external")
            .with_attribute("data-testid", "textarea");

        assert!(props.build_classes().contains(
            "resize-y border-destructive focus-visible:ring-destructive min-h-[80px] extra"
        ));
        assert_eq!(props.build_wrapper_classes(), "relative");
        let attrs = props.build_attributes();
        assert_eq!(attrs.get("aria-label").map(String::as_str), Some("Body"));
        assert_eq!(
            attrs.get("aria-describedby").map(String::as_str),
            Some("external")
        );
        assert_eq!(attrs.get("aria-invalid").map(String::as_str), Some("true"));
        assert_eq!(props.get_error_id(), "body-error");
        assert_eq!(props.get_char_count_id(), "body-char-count");
        assert_eq!(props.get_current_char_count(), 5);
        assert!(props.is_at_max_length());
        assert_eq!(TextareaProps::default().get_error_id(), "");
        assert_eq!(TextareaProps::default().get_char_count_id(), "");
        let described = TextareaProps::default().with_attribute("aria-describedby", "external");
        assert_eq!(
            textarea_described_by(&described, &described.build_attributes()),
            Some("external".to_string())
        );
    }

    #[test]
    /// Verifies textarea renders boolean attrs char count error and escaped value.
    fn textarea_renders_boolean_attrs_char_count_error_and_escaped_value() {
        let html = Textarea(
            &TextareaProps::default()
                .with_name("message")
                .with_id("message")
                .with_placeholder("<Type>")
                .with_value("<hello>")
                .with_rows(2)
                .with_cols(10)
                .with_max_length(5)
                .with_disabled(true)
                .with_read_only(true)
                .with_required(true)
                .with_show_char_count(true)
                .with_error(true, "<Error>")
                .with_attribute("data-bind", "message")
                .with_attribute("data-testid", "textarea"),
        )
        .into_string();

        assert!(html.starts_with("<div class=\"relative w-full\">"));
        assert!(html.contains("name=\"message\""));
        assert!(html.contains("id=\"message\""));
        assert!(html.contains("placeholder=\"&lt;Type&gt;\""));
        assert!(html.contains("disabled"));
        assert!(html.contains("readonly"));
        assert!(html.contains("required"));
        assert!(html.contains("rows=\"2\""));
        assert!(html.contains("cols=\"10\""));
        assert!(html.contains("maxlength=\"5\""));
        assert!(html.contains("aria-describedby=\"message-char-count\""));
        assert!(html.contains("aria-invalid=\"true\""));
        assert!(html.contains("data-bind=\"message\""));
        assert!(html.contains("&lt;hello&gt;</textarea>"));
        assert!(html.contains("id=\"message-char-count\""));
        assert!(html.contains("<span class=\"text-destructive\">7</span>/5"));
        assert!(html.contains("<p id=\"message-error\" class=\"mt-1 text-sm text-destructive\" role=\"alert\">&lt;Error&gt;</p>"));
    }

    #[test]
    /// Verifies textarea variants render labels autogrow char count and rich toolbar.
    fn textarea_variants_render_labels_autogrow_char_count_and_rich_toolbar() {
        let props = TextareaProps::default()
            .with_id("body")
            .with_value("abc")
            .with_max_length(10)
            .with_show_char_count(true)
            .with_required(true);

        let labeled = TextareaWithLabel(&props, "<Body>", "Help").into_string();
        assert!(labeled.starts_with("<div class=\"space-y-2\">"));
        assert!(labeled.contains("<label for=\"body\""));
        assert!(labeled.contains("&lt;Body&gt;"));
        assert!(labeled.contains("(3/10)"));
        assert!(labeled.contains("<p class=\"text-sm text-muted-foreground\">Help</p>"));

        let autogrow = AutoGrowTextarea(&props.clone().with_auto_grow(true)).into_string();
        assert!(autogrow.contains("data-auto-grow=\"true\""));
        assert!(autogrow.contains("style=\"field-sizing: content; min-height: 80px;\""));
        let autogrow_error = AutoGrowTextarea(
            &TextareaProps::default()
                .with_id("auto")
                .with_error(true, "Too long"),
        )
        .into_string();
        assert!(autogrow_error.contains(r#"id="auto-error""#));
        assert!(autogrow_error.contains("Too long"));

        let char_count = TextareaWithCharCount(&props, "Body").into_string();
        assert!(char_count.contains("class=\"flex justify-between items-center\""));
        assert!(char_count.contains("3 / 10"));

        let rich = RichTextarea(&props, "Body", Some(html! { button type="button" { "B" } }))
            .into_string();
        assert!(rich.contains("border border-border rounded-lg overflow-hidden"));
        assert!(rich.contains("border-b border-border p-2 bg-muted/50"));
        assert!(rich.contains("<button type=\"button\">B</button>"));

        let rich_without_toolbar = RichTextarea(&props, "", None).into_string();
        assert!(!rich_without_toolbar.contains("border-b border-border p-2 bg-muted/50"));
    }
}
