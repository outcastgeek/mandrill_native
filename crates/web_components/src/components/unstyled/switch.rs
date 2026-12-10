//! Switch markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "switch",
        name: "Switch",
    },
    ComponentInfo {
        family: "unstyled",
        module: "switch",
        name: "SwitchWithLabel",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering switch markup.
pub struct SwitchProps {
    /// Initial checked state for the rendered control.
    pub checked: bool,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Current value used to render the component.
    pub value: String,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Visual variant token used to choose colors and emphasis.
    pub variant: &'static str,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// IDs of elements that provide an accessible description.
    pub aria_described_by: String,
}

impl Default for SwitchProps {
    /// Creates the initial property values with `checked = false`, `disabled = false`, `size = shared::SIZE_MD`, `variant = shared::VARIANT_PRIMARY`.
    fn default() -> Self {
        Self {
            checked: false,
            disabled: false,
            name: String::new(),
            id: String::new(),
            value: String::new(),
            size: shared::SIZE_MD,
            variant: shared::VARIANT_PRIMARY,
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_label: String::new(),
            aria_described_by: String::new(),
        }
    }
}

impl SwitchProps {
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
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, size: &'static str) -> Self {
        self.size = size;
        self
    }
    #[must_use]
    /// Sets `variant` and returns the updated properties. Visual variant token used to choose colors and emphasis.
    pub const fn with_variant(mut self, variant: &'static str) -> Self {
        self.variant = variant;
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
    /// Computes classes from `class`, `size`.
    pub fn build_classes(&self) -> String {
        let bg_classes = if self.class.is_empty() {
            "data-[state=checked]:bg-primary data-[state=unchecked]:bg-input"
        } else {
            ""
        };
        shared::build_classes(&[
            "peer inline-flex shrink-0 cursor-pointer items-center rounded-full border-2 border-transparent switch-track-hover transition-colors duration-150 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 focus-visible:ring-offset-background disabled:cursor-not-allowed disabled:opacity-50",
            shared::switch_size_classes(self.size),
            bg_classes,
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Computes thumb classes from `class`, `size`.
    pub fn build_thumb_classes(&self) -> String {
        let bg_class = if self.class.is_empty() {
            "bg-background"
        } else {
            ""
        };
        shared::build_classes(&[
            "pointer-events-none block rounded-full shadow-lg ring-0 transition-transform duration-150 data-[state=unchecked]:translate-x-0",
            shared::switch_thumb_size_classes(self.size),
            bg_class,
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.id.is_empty() {
            attrs.insert("id".to_string(), self.id.clone());
        }
        attrs.insert(
            "aria-checked".to_string(),
            if self.checked { "true" } else { "false" }.to_string(),
        );
        attrs.insert("data-state".to_string(), self.get_state().to_string());
        if self.disabled {
            attrs.insert("disabled".to_string(), "disabled".to_string());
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
        attrs
    }

    #[must_use]
    /// Returns state for the current component configuration.
    pub const fn get_state(&self) -> &'static str {
        if self.checked { "checked" } else { "unchecked" }
    }
}

/// Renders switch markup with an optional prefix class and `aria-label` override without cloning `props`.
fn render_switch_with_options(
    props: &SwitchProps,
    prefix_class: &str,
    aria_label_override: Option<&str>,
) -> Markup {
    let has_custom_class = !props.class.is_empty() || !prefix_class.is_empty();
    let bg_classes = if has_custom_class {
        ""
    } else {
        "data-[state=checked]:bg-primary data-[state=unchecked]:bg-input"
    };
    let thumb_bg_class = if has_custom_class {
        ""
    } else {
        "bg-background"
    };
    let track_classes = [
        "peer inline-flex shrink-0 cursor-pointer items-center rounded-full border-2 border-transparent switch-track-hover transition-colors duration-150 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 focus-visible:ring-offset-background disabled:cursor-not-allowed disabled:opacity-50",
        shared::switch_size_classes(props.size),
        bg_classes,
        prefix_class,
        props.class.as_str(),
    ];
    let thumb_classes = [
        "pointer-events-none block rounded-full shadow-lg ring-0 transition-transform duration-150 data-[state=unchecked]:translate-x-0",
        shared::switch_thumb_size_classes(props.size),
        thumb_bg_class,
    ];
    let aria_label_explicit = aria_label_override.unwrap_or(props.aria_label.as_str());
    let state = props.get_state();
    html! {
        button
            type="button"
            role="switch"
            class=(shared::render_classes(&track_classes))
            id=[shared::attr_or(&props.attributes, "id", &props.id)]
            aria-checked=(if props.checked { "true" } else { "false" })
            data-state=(state)
            disabled[props.disabled]
            aria-label=[shared::attr_or(&props.attributes, "aria-label", aria_label_explicit)]
            aria-describedby=[shared::attr_or(&props.attributes, "aria-describedby", &props.aria_described_by)]
            name=[shared::optional_attr(&props.name)]
            value=[if props.name.is_empty() { None } else { Some(props.value.as_str()) }]
            data-testid=[shared::attr_value(&props.attributes, "data-testid")]
        {
            span class=(shared::render_classes(&thumb_classes)) data-state=(state) {}
        }
    }
}

/// Renders switch markup with an extra prefix class inserted before `props.class` without cloning `props`.
pub(crate) fn render_switch_with_prefix_class(props: &SwitchProps, prefix_class: &str) -> Markup {
    render_switch_with_options(props, prefix_class, None)
}

#[must_use]
/// Renders switch markup.
pub fn Switch(props: &SwitchProps) -> Markup {
    render_switch_with_options(props, "", None)
}

#[must_use]
/// Renders switch with label markup.
pub fn SwitchWithLabel(props: &SwitchProps, label: impl Into<String>) -> Markup {
    let label = label.into();
    html! {
        div class="flex items-center space-x-2" {
            (render_switch_with_options(props, "", Some(&label)))
            label
                for=[shared::optional_attr(&props.id)]
                class="text-sm font-medium leading-none peer-disabled:cursor-not-allowed peer-disabled:opacity-70"
            {
                (&label)
            }
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies defaults helpers and attributes match go behavior.
    fn defaults_helpers_and_attributes_match_go_behavior() {
        let props = SwitchProps::default();
        assert_eq!(props.size, shared::SIZE_MD);
        assert_eq!(props.variant, shared::VARIANT_PRIMARY);
        assert_eq!(props.get_state(), "unchecked");
        assert!(
            props
                .build_classes()
                .contains("data-[state=checked]:bg-primary data-[state=unchecked]:bg-input")
        );
        assert!(props.build_thumb_classes().contains("bg-background"));

        let props = SwitchProps::default()
            .with_checked(true)
            .with_disabled(true)
            .with_name("notify")
            .with_id("notify")
            .with_value("yes")
            .with_size(shared::SIZE_LG)
            .with_variant(shared::VARIANT_SECONDARY)
            .with_class("custom")
            .with_aria_label("Notify")
            .with_aria_described_by("help")
            .with_attribute("data-testid", "switch");
        assert_eq!(props.get_state(), "checked");
        assert!(
            !props
                .build_classes()
                .contains("data-[state=checked]:bg-primary")
        );
        assert!(!props.build_thumb_classes().contains("bg-background"));
        let attrs = props.build_attributes();
        assert_eq!(attrs.get("id").map(String::as_str), Some("notify"));
        assert_eq!(attrs.get("aria-checked").map(String::as_str), Some("true"));
        assert_eq!(attrs.get("data-state").map(String::as_str), Some("checked"));
        assert_eq!(attrs.get("disabled").map(String::as_str), Some("disabled"));
        assert_eq!(attrs.get("aria-label").map(String::as_str), Some("Notify"));
        assert_eq!(
            attrs.get("aria-describedby").map(String::as_str),
            Some("help")
        );
    }

    #[test]
    /// Verifies switch renders button thumb state and label variant.
    fn switch_renders_button_thumb_state_and_label_variant() {
        let props = SwitchProps::default()
            .with_checked(true)
            .with_disabled(true)
            .with_name("notify")
            .with_id("notify")
            .with_value("yes")
            .with_attribute("data-testid", "switch");
        let html = Switch(&props).into_string();
        assert!(html.starts_with("<button type=\"button\" role=\"switch\""));
        assert!(html.contains("id=\"notify\""));
        assert!(html.contains("aria-checked=\"true\""));
        assert!(html.contains("data-state=\"checked\""));
        assert!(html.contains("disabled"));
        assert!(html.contains("name=\"notify\""));
        assert!(html.contains("value=\"yes\""));
        assert!(html.contains("data-testid=\"switch\""));
        assert!(html.contains("<span class=\"pointer-events-none block rounded-full"));
        assert!(html.contains("data-state=\"checked\"></span>"));

        let labeled = SwitchWithLabel(&props, "<Notify>").into_string();
        assert!(labeled.starts_with("<div class=\"flex items-center space-x-2\">"));
        assert!(labeled.contains("aria-label=\"&lt;Notify&gt;\""));
        assert!(labeled.contains("<label for=\"notify\""));
        assert!(labeled.contains("&lt;Notify&gt;</label>"));
    }
}
