//! Slider markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "slider",
        name: "Slider",
    },
    ComponentInfo {
        family: "unstyled",
        module: "slider",
        name: "SliderWithLabel",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering slider markup.
pub struct SliderProps {
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// Current value used to render the component.
    pub value: i32,
    /// Lower bound used by the control or value calculation.
    pub min: i32,
    /// Upper bound used by the control or value calculation.
    pub max: i32,
    /// Increment used when choosing or changing the value.
    pub step: i32,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
    /// Whether to display value.
    pub show_value: bool,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for SliderProps {
    /// Creates the initial property values with `min = 0`, `step = 1`, `disabled = false`, `show_value = false`.
    fn default() -> Self {
        Self {
            id: String::new(),
            name: String::new(),
            value: 50,
            min: 0,
            max: 100,
            step: 1,
            disabled: false,
            show_value: false,
            class: String::new(),
            aria_label: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl SliderProps {
    #[must_use]
    /// Sets `id` and returns the updated properties. DOM identifier used to associate this element with labels and controls.
    pub fn with_id(mut self, value: impl Into<String>) -> Self {
        self.id = value.into();
        self
    }
    #[must_use]
    /// Sets `name` and returns the updated properties. Name used to identify this value in forms or component state.
    pub fn with_name(mut self, value: impl Into<String>) -> Self {
        self.name = value.into();
        self
    }
    #[must_use]
    /// Sets `value` and returns the updated properties. Current value used to render the component.
    pub const fn with_value(mut self, value: i32) -> Self {
        self.value = value;
        self
    }
    #[must_use]
    /// Sets `min` and returns the updated properties. Lower bound used by the control or value calculation.
    pub const fn with_min(mut self, value: i32) -> Self {
        self.min = value;
        self
    }
    #[must_use]
    /// Sets `max` and returns the updated properties. Upper bound used by the control or value calculation.
    pub const fn with_max(mut self, value: i32) -> Self {
        self.max = value;
        self
    }
    #[must_use]
    /// Sets `step` and returns the updated properties. Increment used when choosing or changing the value.
    pub const fn with_step(mut self, value: i32) -> Self {
        self.step = value;
        self
    }
    #[must_use]
    /// Sets `disabled` and returns the updated properties. Whether the control is rendered in its disabled state.
    pub const fn with_disabled(mut self, value: bool) -> Self {
        self.disabled = value;
        self
    }
    #[must_use]
    /// Sets `show_value` and returns the updated properties.
    pub const fn with_show_value(mut self, value: bool) -> Self {
        self.show_value = value;
        self
    }
    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, value: impl Into<String>) -> Self {
        self.class = value.into();
        self
    }
    #[must_use]
    /// Sets `aria_label` and returns the updated properties. Accessible name supplied to assistive technology.
    pub fn with_aria_label(mut self, value: impl Into<String>) -> Self {
        self.aria_label = value.into();
        self
    }
    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }

    #[must_use]
    /// Computes container classes from `class`.
    pub fn build_container_classes(&self) -> String {
        shared::build_classes(&[
            "relative flex w-full touch-none select-none items-center",
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Computes input classes for the selected configuration.
    pub const fn build_input_classes(&self) -> &'static str {
        "w-full h-2 bg-secondary rounded-lg appearance-none cursor-pointer accent-primary disabled:opacity-50 disabled:cursor-not-allowed"
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        attrs.insert("min".to_string(), self.min.to_string());
        attrs.insert("max".to_string(), self.max.to_string());
        attrs.insert("step".to_string(), self.step.to_string());
        attrs.insert("value".to_string(), self.value.to_string());
        if !self.id.is_empty() {
            attrs.insert("id".to_string(), self.id.clone());
        }
        if !self.name.is_empty() {
            attrs.insert("name".to_string(), self.name.clone());
        }
        if self.disabled {
            attrs.insert("disabled".to_string(), "true".to_string());
        }
        if !self.aria_label.is_empty() {
            attrs.insert("aria-label".to_string(), self.aria_label.clone());
        }
        attrs
    }

    #[must_use]
    /// Computes value string for the component's markup or client-side bindings.
    pub fn value_string(&self) -> String {
        self.value.to_string()
    }
}

#[must_use]
/// Renders slider markup with optional extra classes appended.
pub(crate) fn render_slider_with_extra_class(props: &SliderProps, extra_class: &str) -> Markup {
    let attrs = &props.attributes;
    html! {
        div class=(shared::render_classes(&[
            "relative flex w-full touch-none select-none items-center",
            props.class.as_str(),
            extra_class,
        ])) {
            input
                type="range"
                class=(props.build_input_classes())
                min=(props.min)
                max=(props.max)
                step=(props.step)
                value=(props.value)
                id=[shared::attr_or(attrs, "id", &props.id)]
                name=[shared::attr_or(attrs, "name", &props.name)]
                disabled[props.disabled]
                aria-label=[shared::attr_or(attrs, "aria-label", &props.aria_label)]
                data-testid=[shared::attr_value(attrs, "data-testid")]
                data-on:input=[shared::attr_value(attrs, "data-on:input")]
            {}
            @if props.show_value {
                span class="ml-4 text-sm font-medium tabular-nums" { (props.value) }
            }
        }
    }
}

#[must_use]
/// Renders slider markup. Emits client-side event bindings for its controls.
pub fn Slider(props: &SliderProps) -> Markup {
    render_slider_with_extra_class(props, "")
}

#[must_use]
/// Renders slider with label markup.
pub fn SliderWithLabel(props: &SliderProps, label: impl Into<String>) -> Markup {
    let label = label.into();
    html! {
        div class="space-y-2" {
            @if !label.is_empty() {
                label
                    for=[shared::optional_attr(&props.id)]
                    class="text-sm font-medium leading-none"
                { (&label) }
            }
            (Slider(props))
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies defaults and helpers match go behavior.
    fn defaults_and_helpers_match_go_behavior() {
        let props = SliderProps::default();
        assert_eq!(props.value, 50);
        assert_eq!(props.min, 0);
        assert_eq!(props.max, 100);
        assert_eq!(props.step, 1);
        assert_eq!(
            props.build_container_classes(),
            "relative flex w-full touch-none select-none items-center"
        );
        assert_eq!(props.value_string(), "50");

        let props = SliderProps::default()
            .with_id("volume")
            .with_name("volume")
            .with_value(75)
            .with_min(10)
            .with_max(90)
            .with_step(5)
            .with_disabled(true)
            .with_show_value(true)
            .with_class("extra")
            .with_aria_label("Volume")
            .with_attribute("data-on:input", "$volume = evt.target.value");
        assert_eq!(
            props.build_container_classes(),
            "relative flex w-full touch-none select-none items-center extra"
        );
        let attrs = props.build_attributes();
        assert_eq!(attrs.get("min").map(String::as_str), Some("10"));
        assert_eq!(attrs.get("max").map(String::as_str), Some("90"));
        assert_eq!(attrs.get("step").map(String::as_str), Some("5"));
        assert_eq!(attrs.get("value").map(String::as_str), Some("75"));
        assert_eq!(attrs.get("id").map(String::as_str), Some("volume"));
        assert_eq!(attrs.get("name").map(String::as_str), Some("volume"));
        assert_eq!(attrs.get("disabled").map(String::as_str), Some("true"));
        assert_eq!(attrs.get("aria-label").map(String::as_str), Some("Volume"));
    }

    #[test]
    /// Verifies slider renders input value datastar and label variations.
    fn slider_renders_input_value_datastar_and_label_variations() {
        let props = SliderProps::default()
            .with_id("volume")
            .with_name("volume")
            .with_value(75)
            .with_show_value(true)
            .with_disabled(true)
            .with_attribute("data-testid", "slider")
            .with_attribute("data-on:input", "$volume = evt.target.value");
        let html = Slider(&props).into_string();
        assert!(html.starts_with(
            "<div class=\"relative flex w-full touch-none select-none items-center\">"
        ));
        assert!(html.contains("<input type=\"range\""));
        assert!(html.contains("id=\"volume\""));
        assert!(html.contains("name=\"volume\""));
        assert!(html.contains("value=\"75\""));
        assert!(html.contains("disabled"));
        assert!(html.contains("data-testid=\"slider\""));
        assert!(html.contains("data-on:input=\"$volume = evt.target.value\""));
        assert!(html.contains("<span class=\"ml-4 text-sm font-medium tabular-nums\">75</span>"));

        let labeled = SliderWithLabel(&props, "<Volume>").into_string();
        assert!(labeled.starts_with("<div class=\"space-y-2\">"));
        assert!(labeled.contains("<label for=\"volume\""));
        assert!(labeled.contains("&lt;Volume&gt;"));
    }
}
