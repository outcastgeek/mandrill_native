//! Navigationarrow markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "navigationarrow",
        name: "NavigationArrow",
    },
    ComponentInfo {
        family: "unstyled",
        module: "navigationarrow",
        name: "LeftArrow",
    },
    ComponentInfo {
        family: "unstyled",
        module: "navigationarrow",
        name: "RightArrow",
    },
    ComponentInfo {
        family: "unstyled",
        module: "navigationarrow",
        name: "UpArrow",
    },
    ComponentInfo {
        family: "unstyled",
        module: "navigationarrow",
        name: "DownArrow",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering navigation arrow markup.
pub struct NavigationArrowProps {
    /// Direction used when rendering this component.
    pub direction: &'static str,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Client-side expression run by the click handler.
    pub on_click: String,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for NavigationArrowProps {
    /// Creates the initial property values with `direction = shared::POSITION_RIGHT`, `size = shared::SIZE_MD`, `disabled = false`.
    fn default() -> Self {
        Self {
            direction: shared::POSITION_RIGHT,
            size: shared::SIZE_MD,
            on_click: String::new(),
            disabled: false,
            class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl NavigationArrowProps {
    #[must_use]
    /// Sets `direction` and returns the updated properties.
    pub const fn with_direction(mut self, direction: &'static str) -> Self {
        self.direction = direction;
        self
    }

    #[must_use]
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, size: &'static str) -> Self {
        self.size = size;
        self
    }

    #[must_use]
    /// Sets `on_click` and returns the updated properties. Client-side expression run by the click handler.
    pub fn with_on_click(mut self, on_click: impl Into<String>) -> Self {
        self.on_click = on_click.into();
        self
    }

    #[must_use]
    /// Sets `disabled` and returns the updated properties. Whether the control is rendered in its disabled state.
    pub const fn with_disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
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
    /// Computes classes from `class_parts`.
    pub fn build_classes(&self) -> String {
        shared::class_list(&self.class_parts()).to_string()
    }

    /// Computes class parts for the component's markup or client-side bindings.
    fn class_parts(&self) -> [&str; 3] {
        let size_class = match self.size {
            shared::SIZE_SM => "p-2",
            shared::SIZE_MD => "p-3",
            shared::SIZE_LG => "p-4",
            _ => "",
        };

        [
            "rounded-full flex items-center justify-center transition-transform cursor-pointer disabled:opacity-50 disabled:cursor-not-allowed",
            size_class,
            self.class.as_str(),
        ]
    }

    #[must_use]
    /// Returns aria label for the current component configuration.
    pub fn get_aria_label(&self) -> &'static str {
        match self.direction {
            shared::POSITION_LEFT => shared::default_strings().nav_arrow_previous,
            shared::POSITION_RIGHT => shared::default_strings().nav_arrow_next,
            shared::POSITION_TOP | "up" => shared::default_strings().nav_arrow_up,
            shared::POSITION_BOTTOM | "down" => shared::default_strings().nav_arrow_down,
            _ => "",
        }
    }

    #[must_use]
    /// Returns svg path for the current component configuration.
    pub fn get_svg_path(&self) -> &'static str {
        match self.direction {
            shared::POSITION_LEFT => "M15 19l-7-7 7-7",
            shared::POSITION_RIGHT => "M9 5l7 7-7 7",
            shared::POSITION_TOP | "up" => "M5 15l7-7 7 7",
            shared::POSITION_BOTTOM | "down" => "M19 9l-7 7-7-7",
            _ => "",
        }
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.on_click.is_empty() {
            attrs.insert("data-on:click".to_string(), self.on_click.clone());
        }
        attrs
    }
}

#[must_use]
/// Renders navigation arrow markup. Emits client-side event bindings for its controls.
pub fn NavigationArrow(props: &NavigationArrowProps) -> Markup {
    let on_click = if props.on_click.is_empty() {
        shared::attr_value(&props.attributes, "data-on:click")
    } else {
        Some(props.on_click.as_str())
    };
    navigation_arrow(props, on_click)
}

/// Computes navigation arrow for the component's markup or client-side bindings.
pub(super) fn navigation_arrow(
    props: &NavigationArrowProps,
    on_click: Option<impl std::fmt::Display>,
) -> Markup {
    let attrs = &props.attributes;
    html! {
        button
            type="button"
            class=(maud::display(shared::class_list(&props.class_parts())))
            aria-label=(props.get_aria_label())
            disabled[props.disabled]
            data-on:click=[on_click.map(maud::display)]
            id=[shared::attr_value(attrs, "id")]
            title=[shared::attr_value(attrs, "title")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            svg class="w-6 h-6" fill="none" stroke="currentColor" viewBox="0 0 24 24" aria-hidden="true" {
                path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d=(props.get_svg_path()) {}
            }
        }
    }
}

#[must_use]
/// Renders left arrow markup.
pub fn LeftArrow(on_click: impl Into<String>) -> Markup {
    NavigationArrow(
        &NavigationArrowProps::default()
            .with_direction(shared::POSITION_LEFT)
            .with_on_click(on_click),
    )
}

#[must_use]
/// Renders right arrow markup.
pub fn RightArrow(on_click: impl Into<String>) -> Markup {
    NavigationArrow(
        &NavigationArrowProps::default()
            .with_direction(shared::POSITION_RIGHT)
            .with_on_click(on_click),
    )
}

#[must_use]
/// Renders up arrow markup.
pub fn UpArrow(on_click: impl Into<String>) -> Markup {
    NavigationArrow(
        &NavigationArrowProps::default()
            .with_direction("up")
            .with_on_click(on_click),
    )
}

#[must_use]
/// Renders down arrow markup.
pub fn DownArrow(on_click: impl Into<String>) -> Markup {
    NavigationArrow(
        &NavigationArrowProps::default()
            .with_direction("down")
            .with_on_click(on_click),
    )
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies defaults match go defaults.
    fn defaults_match_go_defaults() {
        let props = NavigationArrowProps::default();
        assert_eq!(props.direction, "right");
        assert_eq!(props.size, shared::SIZE_MD);
        assert!(!props.disabled);
    }

    #[test]
    /// Verifies helpers cover sizes labels paths attrs and datastar click.
    fn helpers_cover_sizes_labels_paths_attrs_and_datastar_click() {
        for (size, expected) in [
            (shared::SIZE_SM, "p-2"),
            (shared::SIZE_MD, "p-3"),
            (shared::SIZE_LG, "p-4"),
            (shared::SIZE_XL, ""),
        ] {
            assert!(
                NavigationArrowProps::default()
                    .with_size(size)
                    .build_classes()
                    .contains(expected)
            );
        }

        for (direction, label, path) in [
            ("left", "Previous", "M15 19l-7-7 7-7"),
            ("right", "Next", "M9 5l7 7-7 7"),
            ("up", "Up", "M5 15l7-7 7 7"),
            ("down", "Down", "M19 9l-7 7-7-7"),
            ("bad", "", ""),
        ] {
            let props = NavigationArrowProps::default().with_direction(direction);
            assert_eq!(props.get_aria_label(), label);
            assert_eq!(props.get_svg_path(), path);
        }

        let attrs = NavigationArrowProps::default()
            .with_on_click("$go = true")
            .with_attribute("title", "Next")
            .build_attributes();
        assert_eq!(
            attrs.get("data-on:click").map(String::as_str),
            Some("$go = true")
        );
        assert_eq!(attrs.get("title").map(String::as_str), Some("Next"));
    }

    #[test]
    /// Verifies navigation arrow renders button svg disabled and colon attribute.
    fn navigation_arrow_renders_button_svg_disabled_and_colon_attribute() {
        let html = NavigationArrow(
            &NavigationArrowProps::default()
                .with_direction("left")
                .with_disabled(true)
                .with_class("arrow-extra")
                .with_on_click("$slide = 1")
                .with_attribute("data-testid", "prev"),
        )
        .into_string();

        assert!(html.starts_with("<button type=\"button\""));
        assert!(html.contains("aria-label=\"Previous\""));
        assert!(html.contains("disabled"));
        assert!(html.contains("arrow-extra"));
        assert!(html.contains("data-on:click=\"$slide = 1\""));
        assert!(html.contains("data-testid=\"prev\""));
        assert!(html.contains("d=\"M15 19l-7-7 7-7\""));

        assert!(
            LeftArrow("$x = 1")
                .into_string()
                .contains("aria-label=\"Previous\"")
        );
        assert!(
            RightArrow("$x = 1")
                .into_string()
                .contains("aria-label=\"Next\"")
        );
        assert!(
            UpArrow("$x = 1")
                .into_string()
                .contains("aria-label=\"Up\"")
        );
        assert!(
            DownArrow("$x = 1")
                .into_string()
                .contains("aria-label=\"Down\"")
        );
    }
}
