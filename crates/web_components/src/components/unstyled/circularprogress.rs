//! Circularprogress markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[ComponentInfo {
    family: "unstyled",
    module: "circularprogress",
    name: "Ring",
}];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering  markup.
pub struct Props {
    /// Radius used to draw the circular indicator.
    pub radius: i32,
    /// Width of the SVG stroke used to draw the indicator.
    pub stroke_width: i32,
    /// Current value used to render the component.
    pub value: i32,
    /// Upper bound used by the control or value calculation.
    pub max: i32,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for the track element.
    pub track_class: String,
    /// Additional CSS classes for the progress element.
    pub progress_class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for Props {
    /// Creates the initial property values with `value = 0`.
    fn default() -> Self {
        Self {
            radius: 45,
            stroke_width: 8,
            value: 0,
            max: 100,
            class: String::new(),
            track_class: String::new(),
            progress_class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl Props {
    #[must_use]
    /// Sets `radius` and returns the updated properties. Radius used to draw the circular indicator.
    pub const fn with_radius(mut self, radius: i32) -> Self {
        self.radius = radius;
        self
    }

    #[must_use]
    /// Sets `stroke_width` and returns the updated properties. Width of the SVG stroke used to draw the indicator.
    pub const fn with_stroke_width(mut self, stroke_width: i32) -> Self {
        self.stroke_width = stroke_width;
        self
    }

    #[must_use]
    /// Sets `value` and returns the updated properties. Current value used to render the component.
    pub const fn with_value(mut self, value: i32) -> Self {
        self.value = value;
        self
    }

    #[must_use]
    /// Sets `max` and returns the updated properties. Upper bound used by the control or value calculation.
    pub const fn with_max(mut self, max: i32) -> Self {
        self.max = max;
        self
    }

    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, class: impl Into<String>) -> Self {
        self.class = class.into();
        self
    }

    #[must_use]
    /// Sets `track_class` and returns the updated properties.
    pub fn with_track_class(mut self, class: impl Into<String>) -> Self {
        self.track_class = class.into();
        self
    }

    #[must_use]
    /// Sets `progress_class` and returns the updated properties.
    pub fn with_progress_class(mut self, class: impl Into<String>) -> Self {
        self.progress_class = class.into();
        self
    }

    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }

    #[must_use]
    /// Normalized radius for the component's rendered output.
    pub const fn normalized_radius(&self) -> i32 {
        if self.radius <= 0 { 45 } else { self.radius }
    }

    #[must_use]
    /// Normalized stroke width for the component's rendered output.
    pub const fn normalized_stroke_width(&self) -> i32 {
        if self.stroke_width <= 0 {
            8
        } else {
            self.stroke_width
        }
    }

    #[must_use]
    /// Computes diameter for the component's markup or client-side bindings.
    pub const fn diameter(&self) -> i32 {
        self.normalized_radius() * 2 + 10
    }

    #[must_use]
    /// Normalized value for the component's rendered output.
    pub const fn normalized_value(&self) -> i32 {
        let max = if self.max <= 0 { 100 } else { self.max };
        if self.value < 0 {
            0
        } else if self.value > max {
            max
        } else {
            self.value
        }
    }

    #[must_use]
    /// Computes circumference for the component's markup or client-side bindings.
    pub fn circumference(&self) -> f64 {
        2.0 * std::f64::consts::PI * f64::from(self.normalized_radius())
    }

    #[must_use]
    /// Computes dash array for the component's markup or client-side bindings.
    pub fn dash_array(&self) -> String {
        format!("{:.0}", self.circumference())
    }

    #[must_use]
    /// Computes dash offset for the component's markup or client-side bindings.
    pub fn dash_offset(&self) -> String {
        let max = if self.max <= 0 { 100 } else { self.max };
        format!(
            "{:.0}",
            self.circumference()
                - (self.circumference() * f64::from(self.normalized_value()) / f64::from(max))
        )
    }

    #[must_use]
    /// Computes classes from `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&["w-full h-full", self.class.as_str()])
    }
}

#[must_use]
/// Renders ring markup.
pub fn Ring(props: &Props) -> Markup {
    let center = (props.diameter() / 2).to_string();
    let radius = props.normalized_radius().to_string();
    let stroke_width = props.normalized_stroke_width().to_string();

    html! {
        svg
            class=(props.build_classes())
            viewBox=(format!("0 0 {} {}", props.diameter(), props.diameter()))
            role="img"
            id=[shared::attr_value(&props.attributes, "id")]
            title=[shared::attr_value(&props.attributes, "title")]
            aria-label=[shared::attr_value(&props.attributes, "aria-label")]
            data-testid=[shared::attr_value(&props.attributes, "data-testid")]
        {
            circle
                cx=(&center)
                cy=(&center)
                r=(&radius)
                fill="none"
                stroke="currentColor"
                stroke-width=(&stroke_width)
                class=(shared::build_classes(&["text-muted", props.track_class.as_str()]))
            {}
            circle
                cx=(&center)
                cy=(&center)
                r=(&radius)
                fill="none"
                stroke="currentColor"
                stroke-width=(&stroke_width)
                stroke-linecap="round"
                stroke-dasharray=(props.dash_array())
                stroke-dashoffset=(props.dash_offset())
                class=(&props.progress_class)
            {}
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies defaults and normalizers match go behavior.
    fn defaults_and_normalizers_match_go_behavior() {
        let props = Props::default();
        assert_eq!(props.radius, 45);
        assert_eq!(props.stroke_width, 8);
        assert_eq!(props.max, 100);
        assert_eq!(props.normalized_radius(), 45);
        assert_eq!(props.normalized_stroke_width(), 8);
        assert_eq!(props.diameter(), 100);
        assert_eq!(props.normalized_value(), 0);

        let invalid = Props::default()
            .with_radius(0)
            .with_stroke_width(0)
            .with_value(-5)
            .with_max(0);
        assert_eq!(invalid.normalized_radius(), 45);
        assert_eq!(invalid.normalized_stroke_width(), 8);
        assert_eq!(invalid.normalized_value(), 0);
        assert_eq!(invalid.dash_offset(), invalid.dash_array());

        assert_eq!(
            Props::default()
                .with_value(250)
                .with_max(100)
                .normalized_value(),
            100
        );
    }

    #[test]
    /// Verifies helper methods cover geometry dash math classes and attrs.
    fn helper_methods_cover_geometry_dash_math_classes_and_attrs() {
        let props = Props::default()
            .with_radius(10)
            .with_stroke_width(4)
            .with_value(25)
            .with_max(50)
            .with_class("extra")
            .with_track_class("track")
            .with_progress_class("progress")
            .with_attribute("title", "Progress");

        assert_eq!(props.diameter(), 30);
        assert_eq!(props.dash_array(), "63");
        assert_eq!(props.dash_offset(), "31");
        assert_eq!(props.build_classes(), "w-full h-full extra");
        assert_eq!(
            props.attributes.get("title").map(String::as_str),
            Some("Progress")
        );
    }

    #[test]
    /// Verifies ring renders svg track progress and escaped attrs.
    fn ring_renders_svg_track_progress_and_escaped_attrs() {
        let html = Ring(
            &Props::default()
                .with_radius(10)
                .with_stroke_width(4)
                .with_value(25)
                .with_max(50)
                .with_track_class("track")
                .with_progress_class("progress")
                .with_attribute("aria-label", "<Progress>")
                .with_attribute("data-testid", "ring"),
        )
        .into_string();

        assert!(html.starts_with("<svg "));
        assert!(html.contains("viewBox=\"0 0 30 30\""));
        assert!(html.contains("role=\"img\""));
        assert!(html.contains("aria-label=\"&lt;Progress&gt;\""));
        assert!(html.contains("data-testid=\"ring\""));
        assert!(html.contains("<circle cx=\"15\" cy=\"15\" r=\"10\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"4\" class=\"text-muted track\"></circle>"));
        assert!(html.contains("stroke-linecap=\"round\""));
        assert!(html.contains("stroke-dasharray=\"63\""));
        assert!(html.contains("stroke-dashoffset=\"31\""));
        assert!(html.contains("class=\"progress\""));
    }
}
