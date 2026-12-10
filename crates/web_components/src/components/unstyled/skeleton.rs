//! Skeleton markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;
use std::fmt::Write as _;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "skeleton",
        name: "Skeleton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "skeleton",
        name: "SkeletonText",
    },
    ComponentInfo {
        family: "unstyled",
        module: "skeleton",
        name: "SkeletonCircle",
    },
    ComponentInfo {
        family: "unstyled",
        module: "skeleton",
        name: "SkeletonRectangle",
    },
    ComponentInfo {
        family: "unstyled",
        module: "skeleton",
        name: "SkeletonCard",
    },
    ComponentInfo {
        family: "unstyled",
        module: "skeleton",
        name: "SkeletonTable",
    },
    ComponentInfo {
        family: "unstyled",
        module: "skeleton",
        name: "SkeletonList",
    },
    ComponentInfo {
        family: "unstyled",
        module: "skeleton",
        name: "SkeletonLine",
    },
    ComponentInfo {
        family: "unstyled",
        module: "skeleton",
        name: "SkeletonStats",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering skeleton markup.
pub struct SkeletonProps {
    /// Visual variant token used to choose colors and emphasis.
    pub variant: &'static str,
    /// CSS width used to size the rendered element.
    pub width: String,
    /// CSS height used to size the rendered element.
    pub height: String,
    /// Whether animation classes are applied to the rendered indicator.
    pub animated: bool,
    /// Lines used when rendering this component.
    pub lines: i32,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for SkeletonProps {
    /// Creates the initial property values with `animated = true`, `lines = 1`.
    fn default() -> Self {
        Self {
            variant: "rectangle",
            width: "100%".to_string(),
            height: "1rem".to_string(),
            animated: true,
            lines: 1,
            class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl SkeletonProps {
    #[must_use]
    /// Sets `variant` and returns the updated properties. Visual variant token used to choose colors and emphasis.
    pub const fn with_variant(mut self, variant: &'static str) -> Self {
        self.variant = variant;
        self
    }

    #[must_use]
    /// Sets `width` and returns the updated properties.
    pub fn with_width(mut self, width: impl Into<String>) -> Self {
        self.width = width.into();
        self
    }

    #[must_use]
    /// Sets `height` and returns the updated properties.
    pub fn with_height(mut self, height: impl Into<String>) -> Self {
        self.height = height.into();
        self
    }

    #[must_use]
    /// Sets `animated` and returns the updated properties. Whether animation classes are applied to the rendered indicator.
    pub const fn with_animated(mut self, animated: bool) -> Self {
        self.animated = animated;
        self
    }

    #[must_use]
    /// Sets `lines` and returns the updated properties.
    pub const fn with_lines(mut self, lines: i32) -> Self {
        self.lines = lines;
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
    /// Computes classes from `variant`, `animated`, `class`.
    pub fn build_classes(&self) -> String {
        let variant_class = match self.variant {
            "text" => "rounded",
            "circle" => "rounded-full",
            "rectangle" => "rounded-md",
            _ => "",
        };
        shared::build_classes(&[
            "bg-muted",
            variant_class,
            if self.animated { "animate-pulse" } else { "" },
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        attrs.insert("role".to_string(), "status".to_string());
        attrs.insert("aria-label".to_string(), "Loading".to_string());
        attrs.insert("aria-live".to_string(), "polite".to_string());
        attrs
    }

    #[must_use]
    /// Returns style for the current component configuration.
    pub fn get_style(&self) -> String {
        let mut style = String::new();
        if self.variant == "circle" {
            if !self.width.is_empty() {
                style = format!("width: {}; height: {};", self.width, self.width);
            } else if !self.height.is_empty() {
                style = format!("width: {}; height: {};", self.height, self.height);
            }
        } else {
            if !self.width.is_empty() {
                let _ = write!(style, "width: {}; ", self.width);
            }
            if !self.height.is_empty() {
                let _ = write!(style, "height: {};", self.height);
            }
        }
        style
    }
}

#[must_use]
/// Computes columns class for the component's markup or client-side bindings.
pub const fn columnsClass(cols: i32) -> &'static str {
    match cols {
        1 => "1",
        2 => "2",
        4 => "4",
        _ => "3",
    }
}

/// Formats inline skeleton dimensions directly without allocating.
#[derive(Clone, Copy)]
struct SkeletonStyle<'a> {
    /// Skeleton shape variant (`"circle"`, `"text"`, `"rectangle"`).
    variant: &'a str,
    /// Configured CSS width.
    width: &'a str,
    /// Configured CSS height.
    height: &'a str,
}

impl std::fmt::Display for SkeletonStyle<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if self.variant == "circle" {
            if !self.width.is_empty() {
                write!(f, "width: {0}; height: {0};", self.width)?;
            } else if !self.height.is_empty() {
                write!(f, "width: {0}; height: {0};", self.height)?;
            }
        } else {
            if !self.width.is_empty() {
                write!(f, "width: {}; ", self.width)?;
            }
            if !self.height.is_empty() {
                write!(f, "height: {};", self.height)?;
            }
        }
        Ok(())
    }
}

#[must_use]
/// Renders skeleton markup with optional extra classes appended.
pub(crate) fn render_skeleton_with_extra_class(props: &SkeletonProps, extra_class: &str) -> Markup {
    let variant_class = match props.variant {
        "text" => "rounded",
        "circle" => "rounded-full",
        "rectangle" => "rounded-md",
        _ => "",
    };
    let class_parts = [
        "bg-muted",
        variant_class,
        if props.animated { "animate-pulse" } else { "" },
        props.class.as_str(),
        extra_class,
    ];
    let classes = shared::render_classes(&class_parts);
    let style = SkeletonStyle {
        variant: props.variant,
        width: props.width.as_str(),
        height: props.height.as_str(),
    };
    let attrs = &props.attributes;
    if props.variant == "text" && props.lines > 1 {
        html! {
            div
                class="space-y-2"
                role="status"
                aria-label="Loading"
                aria-live="polite"
                id=[shared::attr_value(attrs, "id")]
                title=[shared::attr_value(attrs, "title")]
            {
                @for _ in 0..props.lines {
                    div class=(classes) style=(maud::display(style)) {}
                }
            }
        }
    } else {
        html! {
            div
                class=(classes)
                style=(maud::display(style))
                role="status"
                aria-label="Loading"
                aria-live="polite"
                id=[shared::attr_value(attrs, "id")]
                title=[shared::attr_value(attrs, "title")]
            {}
        }
    }
}

#[must_use]
/// Renders skeleton markup.
pub fn Skeleton(props: &SkeletonProps) -> Markup {
    render_skeleton_with_extra_class(props, "")
}

#[must_use]
/// Renders skeleton text markup.
pub fn SkeletonText(lines: i32, animated: bool, class: impl Into<String>) -> Markup {
    Skeleton(
        &SkeletonProps::default()
            .with_variant("text")
            .with_width("100%")
            .with_height("1rem")
            .with_animated(animated)
            .with_lines(lines)
            .with_class(class),
    )
}

#[must_use]
/// Renders skeleton circle markup.
pub fn SkeletonCircle(size: impl Into<String>, animated: bool, class: impl Into<String>) -> Markup {
    let size = size.into();
    Skeleton(
        &SkeletonProps::default()
            .with_variant("circle")
            .with_width(size.clone())
            .with_height(size)
            .with_animated(animated)
            .with_class(class),
    )
}

#[must_use]
/// Renders skeleton rectangle markup.
pub fn SkeletonRectangle(
    width: impl Into<String>,
    height: impl Into<String>,
    animated: bool,
    class: impl Into<String>,
) -> Markup {
    Skeleton(
        &SkeletonProps::default()
            .with_variant("rectangle")
            .with_width(width)
            .with_height(height)
            .with_animated(animated)
            .with_class(class),
    )
}

#[must_use]
/// Renders skeleton card markup.
pub fn SkeletonCard(animated: bool, class: impl Into<String>) -> Markup {
    let class = class.into();
    html! {
        div class=(shared::render_classes(&["space-y-4", class.as_str()])) role="status" aria-label=(shared::default_strings().skeleton_loading_card) {
            div class="flex items-center space-x-4" {
                (SkeletonCircle("3rem", animated, ""))
                div class="flex-1 space-y-2" {
                    (SkeletonRectangle("60%", "1rem", animated, ""))
                    (SkeletonRectangle("40%", "0.875rem", animated, ""))
                }
            }
            div class="space-y-2" {
                (SkeletonText(3, animated, ""))
            }
        }
    }
}

#[must_use]
/// Renders skeleton table markup.
pub fn SkeletonTable(rows: i32, animated: bool, class: impl Into<String>) -> Markup {
    let class = class.into();
    html! {
        div class=(shared::render_classes(&["space-y-2", class.as_str()])) role="status" aria-label=(shared::default_strings().skeleton_loading_table) {
            @for _ in 0..rows {
                div class="flex space-x-4" {
                    (SkeletonRectangle("20%", "2.5rem", animated, ""))
                    (SkeletonRectangle("30%", "2.5rem", animated, ""))
                    (SkeletonRectangle("25%", "2.5rem", animated, ""))
                    (SkeletonRectangle("25%", "2.5rem", animated, ""))
                }
            }
        }
    }
}

#[must_use]
/// Renders skeleton list markup.
pub fn SkeletonList(items: i32, animated: bool, class: impl Into<String>) -> Markup {
    let class = class.into();
    html! {
        div class=(shared::render_classes(&["space-y-3", class.as_str()])) role="status" aria-label=(shared::default_strings().skeleton_loading_list) {
            @for _ in 0..items {
                div class="flex items-center space-x-3" {
                    (SkeletonCircle("2.5rem", animated, ""))
                    div class="flex-1 space-y-2" {
                        (SkeletonRectangle("70%", "1rem", animated, ""))
                        (SkeletonRectangle("50%", "0.875rem", animated, ""))
                    }
                }
            }
        }
    }
}

#[must_use]
/// Renders skeleton line markup.
pub fn SkeletonLine(width: impl Into<String>, animated: bool, class: impl Into<String>) -> Markup {
    Skeleton(
        &SkeletonProps::default()
            .with_variant("text")
            .with_width(width)
            .with_height("1rem")
            .with_animated(animated)
            .with_lines(1)
            .with_class(class),
    )
}

#[must_use]
/// Renders skeleton stats markup.
pub fn SkeletonStats(columns: i32, animated: bool, class: impl Into<String>) -> Markup {
    let class = class.into();
    let grid_cols = match columns {
        1 => "grid-cols-1",
        2 => "grid-cols-2",
        4 => "grid-cols-4",
        _ => "grid-cols-3",
    };
    html! {
        div class=(shared::render_classes(&["grid gap-4", grid_cols, class.as_str()])) role="status" aria-label=(shared::default_strings().skeleton_loading_stats) {
            @for _ in 0..columns {
                div class="space-y-2 p-4 rounded-lg border" {
                    (SkeletonRectangle("40%", "0.875rem", animated, ""))
                    (SkeletonRectangle("60%", "1.5rem", animated, ""))
                }
            }
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    /// Supported variants exercised by the rendering contract checks.
    const VARIANTS: &[(&str, &str)] = &[
        ("text", "rounded"),
        ("circle", "rounded-full"),
        ("rectangle", "rounded-md"),
        ("custom", ""),
    ];

    #[test]
    /// Verifies default props match go defaults.
    fn default_props_match_go_defaults() {
        let props = SkeletonProps::default();
        assert_eq!(props.variant, "rectangle");
        assert_eq!(props.width, "100%");
        assert_eq!(props.height, "1rem");
        assert!(props.animated);
        assert_eq!(props.lines, 1);
    }

    #[test]
    /// Verifies helper methods cover variants animation attributes styles and columns.
    fn helper_methods_cover_variants_animation_attributes_styles_and_columns() {
        for &(variant, variant_class) in VARIANTS {
            for animated in [false, true] {
                let props = SkeletonProps::default()
                    .with_variant(variant)
                    .with_width("50%")
                    .with_height("2rem")
                    .with_animated(animated)
                    .with_class("custom")
                    .with_attribute("title", "Loading");
                let classes = props.build_classes();
                assert!(classes.contains("bg-muted"));
                if variant_class.is_empty() {
                    assert!(!classes.contains("rounded-full"));
                    assert!(!classes.contains("rounded-md"));
                } else {
                    assert!(classes.contains(variant_class));
                }
                assert_eq!(classes.contains("animate-pulse"), animated);
                assert!(classes.contains("custom"));
                let attrs = props.build_attributes();
                assert_eq!(attrs.get("role"), Some(&"status".to_string()));
                assert_eq!(attrs.get("aria-label"), Some(&"Loading".to_string()));
                assert_eq!(attrs.get("aria-live"), Some(&"polite".to_string()));
                assert_eq!(attrs.get("title"), Some(&"Loading".to_string()));
            }
        }
        assert_eq!(
            SkeletonProps::default()
                .with_width("10rem")
                .with_height("2rem")
                .get_style(),
            "width: 10rem; height: 2rem;"
        );
        assert_eq!(
            SkeletonProps::default()
                .with_variant("circle")
                .with_width("3rem")
                .get_style(),
            "width: 3rem; height: 3rem;"
        );
        assert_eq!(
            SkeletonProps::default()
                .with_variant("circle")
                .with_width("")
                .with_height("4rem")
                .get_style(),
            "width: 4rem; height: 4rem;"
        );
        for cols in 0..=5 {
            let expected = match cols {
                1 => "1",
                2 => "2",
                3 => "3",
                4 => "4",
                _ => "3",
            };
            assert_eq!(columnsClass(cols), expected);
        }
    }

    #[test]
    /// Verifies skeleton renders single and multiline text variations.
    fn skeleton_renders_single_and_multiline_text_variations() {
        let single =
            Skeleton(&SkeletonProps::default().with_attribute("title", "One")).into_string();
        assert!(single.starts_with(r#"<div class="bg-muted rounded-md animate-pulse" style="width: 100%; height: 1rem;" role="status" aria-label="Loading" aria-live="polite""#));
        assert!(single.contains(r#"title="One""#));

        let multiline = Skeleton(
            &SkeletonProps::default()
                .with_variant("text")
                .with_lines(3)
                .with_width("80%"),
        )
        .into_string();
        assert!(multiline.starts_with(
            r#"<div class="space-y-2" role="status" aria-label="Loading" aria-live="polite">"#
        ));
        assert_eq!(multiline.matches(r#"<div class="bg-muted rounded animate-pulse" style="width: 80%; height: 1rem;"></div>"#).count(), 3);
    }

    #[test]
    /// Verifies skeleton convenience shapes render expected styles and animation.
    fn skeleton_convenience_shapes_render_expected_styles_and_animation() {
        assert!(
            SkeletonText(2, false, "txt")
                .into_string()
                .contains("space-y-2")
        );
        assert!(SkeletonText(2, false, "txt").into_string().contains("txt"));
        assert!(
            !SkeletonText(2, false, "txt")
                .into_string()
                .contains("animate-pulse")
        );
        assert!(
            SkeletonCircle("2rem", true, "circle")
                .into_string()
                .contains("rounded-full animate-pulse circle")
        );
        assert!(
            SkeletonCircle("2rem", true, "circle")
                .into_string()
                .contains(r#"style="width: 2rem; height: 2rem;""#)
        );
        assert!(
            SkeletonRectangle("10rem", "5rem", false, "rect")
                .into_string()
                .contains(r#"style="width: 10rem; height: 5rem;""#)
        );
        assert!(
            SkeletonLine("42%", true, "line")
                .into_string()
                .contains(r#"style="width: 42%; height: 1rem;""#)
        );
    }

    #[test]
    /// Verifies composite skeletons render expected counts and labels.
    fn composite_skeletons_render_expected_counts_and_labels() {
        let card = SkeletonCard(true, "card").into_string();
        assert!(card.contains(r#"aria-label="Loading card""#));
        assert!(card.contains("card"));
        assert!(card.contains(r#"style="width: 3rem; height: 3rem;""#));

        let table = SkeletonTable(2, false, "table").into_string();
        assert!(table.contains(r#"aria-label="Loading table""#));
        assert_eq!(table.matches(r#"<div class="flex space-x-4">"#).count(), 2);
        assert_eq!(
            table
                .matches(r#"style="width: 20%; height: 2.5rem;""#)
                .count(),
            2
        );

        let list = SkeletonList(3, true, "list").into_string();
        assert!(list.contains(r#"aria-label="Loading list""#));
        assert_eq!(
            list.matches(r#"<div class="flex items-center space-x-3">"#)
                .count(),
            3
        );

        let stats = SkeletonStats(4, true, "stats").into_string();
        assert!(stats.contains(r#"aria-label="Loading statistics""#));
        assert!(stats.contains("grid-cols-4"));
        assert_eq!(
            stats
                .matches(r#"<div class="space-y-2 p-4 rounded-lg border">"#)
                .count(),
            4
        );
    }
}
