//! Scrollarea markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Token selecting scroll orientation vertical (`vertical`).
pub const SCROLL_ORIENTATION_VERTICAL: &str = "vertical";
/// Token selecting scroll orientation horizontal (`horizontal`).
pub const SCROLL_ORIENTATION_HORIZONTAL: &str = "horizontal";
/// Token selecting scroll orientation both (`both`).
pub const SCROLL_ORIENTATION_BOTH: &str = "both";

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[ComponentInfo {
    family: "unstyled",
    module: "scrollarea",
    name: "ScrollArea",
}];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering scroll area markup.
pub struct ScrollAreaProps {
    /// Axis along which the component lays out its content.
    pub orientation: &'static str,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for ScrollAreaProps {
    /// Creates the initial property values used by this component.
    fn default() -> Self {
        Self {
            orientation: SCROLL_ORIENTATION_VERTICAL,
            class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl ScrollAreaProps {
    #[must_use]
    /// Sets `orientation` and returns the updated properties. Axis along which the component lays out its content.
    pub const fn with_orientation(mut self, value: &'static str) -> Self {
        self.orientation = value;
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
    /// Computes classes from `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&["relative overflow-hidden", self.class.as_str()])
    }

    #[must_use]
    /// Computes scroll classes from `orientation`.
    pub fn build_scroll_classes(&self) -> String {
        let scroll_class = match self.orientation {
            SCROLL_ORIENTATION_HORIZONTAL => "overflow-x-auto overflow-y-hidden",
            SCROLL_ORIENTATION_BOTH => "overflow-auto",
            _ => "overflow-y-auto overflow-x-hidden",
        };
        shared::build_classes(&["h-full w-full rounded-[inherit]", scroll_class])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[must_use]
/// Renders scroll area markup with optional extra classes appended.
pub(crate) fn render_scroll_area_with_extra_class(
    props: &ScrollAreaProps,
    children: impl std::borrow::Borrow<Markup>,
    extra_class: &str,
) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    let scroll_class = match props.orientation {
        SCROLL_ORIENTATION_HORIZONTAL => "overflow-x-auto overflow-y-hidden",
        SCROLL_ORIENTATION_BOTH => "overflow-auto",
        _ => "overflow-y-auto overflow-x-hidden",
    };
    html! {
        div
            class=(shared::render_classes(&[
                "relative overflow-hidden",
                props.class.as_str(),
                extra_class,
            ]))
            id=[shared::attr_value(attrs, "id")]
            role=[shared::attr_value(attrs, "role")]
            aria-label=[shared::attr_value(attrs, "aria-label")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            div class=(shared::render_classes(&["h-full w-full rounded-[inherit]", scroll_class])) {
                (children)
            }
        }
    }
}

#[must_use]
/// Renders scroll area markup.
pub fn ScrollArea(props: &ScrollAreaProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    render_scroll_area_with_extra_class(props, children, "")
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies helpers cover classes orientations and attributes.
    fn helpers_cover_classes_orientations_and_attributes() {
        let props = ScrollAreaProps::default();
        assert_eq!(props.orientation, SCROLL_ORIENTATION_VERTICAL);
        assert_eq!(props.build_classes(), "relative overflow-hidden");
        assert_eq!(
            props.build_scroll_classes(),
            "h-full w-full rounded-[inherit] overflow-y-auto overflow-x-hidden"
        );
        assert_eq!(
            ScrollAreaProps::default()
                .with_orientation(SCROLL_ORIENTATION_HORIZONTAL)
                .with_class("max-h-40")
                .build_classes(),
            "relative overflow-hidden max-h-40"
        );
        assert_eq!(
            ScrollAreaProps::default()
                .with_orientation(SCROLL_ORIENTATION_HORIZONTAL)
                .build_scroll_classes(),
            "h-full w-full rounded-[inherit] overflow-x-auto overflow-y-hidden"
        );
        assert_eq!(
            ScrollAreaProps::default()
                .with_orientation(SCROLL_ORIENTATION_BOTH)
                .build_scroll_classes(),
            "h-full w-full rounded-[inherit] overflow-auto"
        );
        let attrs = ScrollAreaProps::default()
            .with_attribute("id", "scroll")
            .with_attribute("data-testid", "scroll-area")
            .build_attributes();
        assert_eq!(attrs.get("id").map(String::as_str), Some("scroll"));
        assert_eq!(
            attrs.get("data-testid").map(String::as_str),
            Some("scroll-area")
        );
    }

    #[test]
    /// Verifies scroll area renders outer inner attributes and escaped children.
    fn scroll_area_renders_outer_inner_attributes_and_escaped_children() {
        let html = ScrollArea(
            &ScrollAreaProps::default()
                .with_orientation(SCROLL_ORIENTATION_BOTH)
                .with_class("h-64")
                .with_attribute("id", "activity")
                .with_attribute("role", "region")
                .with_attribute("aria-label", "Activity")
                .with_attribute("data-testid", "activity-scroll"),
            html! { p { "<Activity>" } },
        )
        .into_string();
        assert!(html.starts_with("<div class=\"relative overflow-hidden h-64\""));
        assert!(html.contains("id=\"activity\""));
        assert!(html.contains("role=\"region\""));
        assert!(html.contains("aria-label=\"Activity\""));
        assert!(html.contains("data-testid=\"activity-scroll\""));
        assert!(html.contains("<div class=\"h-full w-full rounded-[inherit] overflow-auto\">"));
        assert!(html.contains("<p>&lt;Activity&gt;</p>"));
        assert!(html.ends_with("</div></div>"));
    }
}
