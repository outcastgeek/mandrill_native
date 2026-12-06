//! Paginationdots markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "paginationdots",
        name: "PaginationDots",
    },
    ComponentInfo {
        family: "unstyled",
        module: "paginationdots",
        name: "SimplePaginationDots",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering pagination dots markup.
pub struct PaginationDotsProps {
    /// Total used when rendering this component.
    pub total: i32,
    /// Whether the calendar cell belongs to the displayed month.
    pub current: i32,
    /// Client-side state-variable name used by generated interaction expressions.
    pub state_var: String,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for PaginationDotsProps {
    /// Creates the initial property values with `total = 0`, `current = 0`, `size = shared::SIZE_MD`.
    fn default() -> Self {
        Self {
            total: 0,
            current: 0,
            state_var: "current".to_string(),
            size: shared::SIZE_MD,
            class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl PaginationDotsProps {
    #[must_use]
    /// Sets `total` and returns the updated properties.
    pub const fn with_total(mut self, value: i32) -> Self {
        self.total = value;
        self
    }

    #[must_use]
    /// Sets `current` and returns the updated properties. Whether the calendar cell belongs to the displayed month.
    pub const fn with_current(mut self, value: i32) -> Self {
        self.current = value;
        self
    }

    #[must_use]
    /// Sets `state_var` and returns the updated properties. Client-side state-variable name used by generated interaction expressions.
    pub fn with_state_var(mut self, value: impl Into<String>) -> Self {
        self.state_var = value.into();
        self
    }

    #[must_use]
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, value: &'static str) -> Self {
        self.size = value;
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
        shared::build_classes(&["flex justify-center items-center", self.class.as_str()])
    }

    #[must_use]
    /// Computes dot classes for the selected configuration.
    pub const fn build_dot_classes(&self) -> &'static str {
        "slide-dot"
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[must_use]
/// Computes ensure signal prefix for the component's markup or client-side bindings.
pub fn ensureSignalPrefix(state_var: &str) -> String {
    format!("{}{state_var}", signal_prefix(state_var))
}

/// Computes signal prefix for the component's markup or client-side bindings.
pub(super) fn signal_prefix(state_var: &str) -> &'static str {
    if state_var.starts_with('$') { "" } else { "$" }
}

#[must_use]
/// Renders pagination dots markup.
pub fn PaginationDots(props: &PaginationDotsProps) -> Markup {
    let state = &props.state_var;
    pagination_dots(
        props.total,
        &props.class,
        shared::attr_value(&props.attributes, "id"),
        shared::attr_value(&props.attributes, "data-testid"),
        format_args!("{}{state}", signal_prefix(state)),
    )
}

/// Computes pagination dots for the component's markup or client-side bindings.
pub(super) fn pagination_dots(
    total: i32,
    class: &str,
    id: Option<&str>,
    test_id: Option<&str>,
    signal: impl std::fmt::Display,
) -> Markup {
    html! {
        div
            class=(maud::display(shared::class_list(&["flex justify-center items-center", class])))
            role="tablist"
            aria-label=(shared::default_strings().pagination_aria_label)
            id=[id]
            data-testid=[test_id]
        {
            @for index in 0..total {
                button
                    type="button"
                    data-on:click=(maud::display(format_args!("{signal} = {index}")))
                    data-class:slide-dot-active=(maud::display(format_args!("{signal} === {index}")))
                    data-attr:aria-selected=(maud::display(format_args!("{signal} === {index}")))
                    class="slide-dot"
                    role="tab"
                    aria-label=(maud::display(format_args!("Go to slide {}", index + 1)))
                {}
            }
        }
    }
}

#[must_use]
/// Renders simple pagination dots markup.
pub fn SimplePaginationDots(total: i32, state_var: &str) -> Markup {
    pagination_dots(
        total,
        "",
        None,
        None,
        format_args!("{}{state_var}", signal_prefix(state_var)),
    )
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies helpers cover defaults classes attrs and signal prefix.
    fn helpers_cover_defaults_classes_attrs_and_signal_prefix() {
        let props = PaginationDotsProps::default();
        assert_eq!(props.total, 0);
        assert_eq!(props.current, 0);
        assert_eq!(props.state_var, "current");
        assert_eq!(props.size, shared::SIZE_MD);
        assert_eq!(props.build_classes(), "flex justify-center items-center");
        assert_eq!(props.build_dot_classes(), "slide-dot");
        assert_eq!(ensureSignalPrefix("current"), "$current");
        assert_eq!(ensureSignalPrefix("$current"), "$current");
        let attrs = PaginationDotsProps::default()
            .with_attribute("id", "dots")
            .with_attribute("data-testid", "slide-dots")
            .build_attributes();
        assert_eq!(attrs.get("id").map(String::as_str), Some("dots"));
        assert_eq!(
            attrs.get("data-testid").map(String::as_str),
            Some("slide-dots")
        );
    }

    #[test]
    /// Verifies pagination dots render datastar attributes for each dot.
    fn pagination_dots_render_datastar_attributes_for_each_dot() {
        let rendered = PaginationDots(
            &PaginationDotsProps::default()
                .with_total(3)
                .with_current(1)
                .with_state_var("carouselCurrent")
                .with_size(shared::SIZE_LG)
                .with_class("gap-1")
                .with_attribute("id", "carousel-tabs")
                .with_attribute("data-testid", "dots"),
        )
        .into_string();
        assert!(rendered.starts_with("<div class=\"flex justify-center items-center gap-1\""));
        assert!(rendered.contains("role=\"tablist\""));
        assert!(rendered.contains("aria-label=\"Pagination\""));
        assert!(rendered.contains("id=\"carousel-tabs\""));
        assert!(rendered.contains("data-testid=\"dots\""));
        assert_eq!(rendered.matches("<button ").count(), 3);
        for index in 0..3 {
            assert!(rendered.contains(&format!("data-on:click=\"$carouselCurrent = {index}\"")));
            assert!(rendered.contains(&format!(
                "data-class:slide-dot-active=\"$carouselCurrent === {index}\""
            )));
            assert!(rendered.contains(&format!(
                "data-attr:aria-selected=\"$carouselCurrent === {index}\""
            )));
            assert!(rendered.contains(&format!("aria-label=\"Go to slide {}\"", index + 1)));
        }
        assert_eq!(rendered.matches("class=\"slide-dot\"").count(), 3);
    }

    #[test]
    /// Verifies simple pagination dots and empty totals render correctly.
    fn simple_pagination_dots_and_empty_totals_render_correctly() {
        let simple = SimplePaginationDots(2, "$active").into_string();
        assert_eq!(simple.matches("<button ").count(), 2);
        assert!(simple.contains("data-on:click=\"$active = 0\""));
        assert!(simple.contains("data-on:click=\"$active = 1\""));

        let empty = PaginationDots(&PaginationDotsProps::default().with_total(0)).into_string();
        assert!(empty.starts_with("<div class=\"flex justify-center items-center\""));
        assert!(!empty.contains("<button "));
        let negative = PaginationDots(&PaginationDotsProps::default().with_total(-1)).into_string();
        assert!(!negative.contains("<button "));
    }
}
