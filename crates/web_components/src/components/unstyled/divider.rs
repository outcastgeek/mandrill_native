//! Divider markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[ComponentInfo {
    family: "unstyled",
    module: "divider",
    name: "Divider",
}];

/// Token selecting divider horizontal (`horizontal`).
pub const DIVIDER_HORIZONTAL: &str = "horizontal";
/// Token selecting divider vertical (`vertical`).
pub const DIVIDER_VERTICAL: &str = "vertical";

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering divider markup.
pub struct DividerProps {
    /// Axis along which the component lays out its content.
    pub orientation: &'static str,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for DividerProps {
    /// Creates the initial property values used by this component.
    fn default() -> Self {
        Self {
            orientation: DIVIDER_HORIZONTAL,
            class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl DividerProps {
    #[must_use]
    /// Sets `orientation` and returns the updated properties. Axis along which the component lays out its content.
    pub const fn with_orientation(mut self, orientation: &'static str) -> Self {
        self.orientation = orientation;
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
    /// Computes classes from `orientation`, `class`.
    pub fn build_classes(&self) -> String {
        let orientation_classes = if self.orientation == DIVIDER_VERTICAL {
            "h-full w-[1px]"
        } else {
            "h-[1px] w-full"
        };
        shared::build_classes(&[
            "shrink-0 bg-border",
            orientation_classes,
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        attrs.insert("role".to_string(), "separator".to_string());
        attrs.insert("aria-orientation".to_string(), self.orientation.to_string());
        attrs
    }
}

/// Renders divider markup with an extra trailing class appended without cloning `props`.
pub(crate) fn render_divider_with_extra_class(props: &DividerProps, extra_class: &str) -> Markup {
    let orientation_classes = if props.orientation == DIVIDER_VERTICAL {
        "h-full w-[1px]"
    } else {
        "h-[1px] w-full"
    };
    let class_parts = [
        "shrink-0 bg-border",
        orientation_classes,
        props.class.as_str(),
        extra_class,
    ];
    let attrs = &props.attributes;
    html! {
        div
            class=(shared::render_classes(&class_parts))
            role="separator"
            aria-orientation=(props.orientation)
            id=[shared::attr_value(attrs, "id")]
            title=[shared::attr_value(attrs, "title")]
            data-on:click=[shared::attr_value(attrs, "data-on:click")]
            data-on:load=[shared::attr_value(attrs, "data-on:load")]
            data-show=[shared::attr_value(attrs, "data-show")]
            data-bind=[shared::attr_value(attrs, "data-bind")]
        {}
    }
}

#[must_use]
/// Renders divider markup. Emits client-side event bindings for its controls.
pub fn Divider(props: &DividerProps) -> Markup {
    render_divider_with_extra_class(props, "")
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies default props match templ defaults.
    fn default_props_match_templ_defaults() {
        let props = DividerProps::default();
        assert_eq!(props.orientation, DIVIDER_HORIZONTAL);
        assert!(props.class.is_empty());
        assert!(props.attributes.is_empty());
    }

    #[test]
    /// Verifies build classes covers horizontal vertical and custom class.
    fn build_classes_covers_horizontal_vertical_and_custom_class() {
        let horizontal = DividerProps::default().with_class("custom").build_classes();
        let vertical = DividerProps::default()
            .with_orientation(DIVIDER_VERTICAL)
            .with_class("custom")
            .build_classes();

        assert_eq!(horizontal, "shrink-0 bg-border h-[1px] w-full custom");
        assert_eq!(vertical, "shrink-0 bg-border h-full w-[1px] custom");
    }

    #[test]
    /// Verifies build attributes covers semantic and custom attributes.
    fn build_attributes_covers_semantic_and_custom_attributes() {
        let attrs = DividerProps::default()
            .with_orientation(DIVIDER_VERTICAL)
            .with_attribute("data-on:click", "$clicked = true")
            .build_attributes();

        assert_eq!(attrs.get("role"), Some(&"separator".to_string()));
        assert_eq!(attrs.get("aria-orientation"), Some(&"vertical".to_string()));
        assert_eq!(
            attrs.get("data-on:click"),
            Some(&"$clicked = true".to_string())
        );
    }

    #[test]
    /// Verifies renders html for all orientation variations.
    fn renders_html_for_all_orientation_variations() {
        for &(orientation, expected_size) in &[
            (DIVIDER_HORIZONTAL, "h-[1px] w-full"),
            (DIVIDER_VERTICAL, "h-full w-[1px]"),
        ] {
            let html = Divider(
                &DividerProps::default()
                    .with_orientation(orientation)
                    .with_attribute("title", r#""Line" & more"#),
            )
            .into_string();

            assert!(html.starts_with("<div "));
            assert!(html.contains(expected_size));
            assert!(html.contains(r#"role="separator""#));
            assert!(html.contains(&format!(r#"aria-orientation="{orientation}""#)));
            assert!(html.contains(r#"title="&quot;Line&quot; &amp; more""#));
            assert!(html.ends_with("></div>"));
        }
    }
}
