//! Featuregrid markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "featuregrid",
        name: "FeatureGrid",
    },
    ComponentInfo {
        family: "unstyled",
        module: "featuregrid",
        name: "SimpleFeatureGrid",
    },
    ComponentInfo {
        family: "unstyled",
        module: "featuregrid",
        name: "TwoColumnGrid",
    },
    ComponentInfo {
        family: "unstyled",
        module: "featuregrid",
        name: "FourColumnGrid",
    },
    ComponentInfo {
        family: "unstyled",
        module: "featuregrid",
        name: "FeatureItem",
    },
    ComponentInfo {
        family: "unstyled",
        module: "featuregrid",
        name: "FeatureCard",
    },
    ComponentInfo {
        family: "unstyled",
        module: "featuregrid",
        name: "featureCardContent",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering feature grid markup.
pub struct FeatureGridProps {
    /// Columns used when rendering this component.
    pub columns: i32,
    /// Columns md used when rendering this component.
    pub columns_md: i32,
    /// Columns sm used when rendering this component.
    pub columns_sm: i32,
    /// Spacing token between adjacent children.
    pub gap: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for each rendered item.
    pub item_class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for FeatureGridProps {
    /// Creates the initial property values with `columns_sm = 1`.
    fn default() -> Self {
        Self {
            columns: 3,
            columns_md: 2,
            columns_sm: 1,
            gap: "8".to_string(),
            class: String::new(),
            item_class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl FeatureGridProps {
    #[must_use]
    /// Sets `columns_sm`, `columns_md`, `columns` and returns the updated properties.
    pub const fn with_columns(mut self, sm: i32, md: i32, lg: i32) -> Self {
        self.columns_sm = sm;
        self.columns_md = md;
        self.columns = lg;
        self
    }

    #[must_use]
    /// Sets `gap` and returns the updated properties. Spacing token between adjacent children.
    pub fn with_gap(mut self, value: impl Into<String>) -> Self {
        self.gap = value.into();
        self
    }

    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, value: impl Into<String>) -> Self {
        self.class = value.into();
        self
    }

    #[must_use]
    /// Sets `item_class` and returns the updated properties. Additional CSS classes for each rendered item.
    pub fn with_item_class(mut self, value: impl Into<String>) -> Self {
        self.item_class = value.into();
        self
    }

    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }

    #[must_use]
    /// Computes classes from `columns_sm`, `columns_md`, `columns`, `gap`, `class`.
    pub fn build_classes(&self) -> String {
        let grid_classes = format!(
            "grid grid-cols-{} md:grid-cols-{} lg:grid-cols-{} gap-{}",
            intToString(self.columns_sm),
            intToString(self.columns_md),
            intToString(self.columns),
            self.gap
        );
        shared::build_classes(&[grid_classes.as_str(), self.class.as_str()])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[must_use]
/// Computes int to string for the component's markup or client-side bindings.
pub const fn intToString(value: i32) -> &'static str {
    match value {
        1 => "1",
        2 => "2",
        4 => "4",
        5 => "5",
        6 => "6",
        _ => "3",
    }
}

#[must_use]
/// Renders feature grid markup.
pub fn FeatureGrid(props: &FeatureGridProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children = children.borrow();
    let attrs = &props.attributes;
    let extra = props.class.trim();
    html! {
        div
            class=(maud::display(format_args!(
                "grid grid-cols-{} md:grid-cols-{} lg:grid-cols-{} gap-{}{}{}",
                intToString(props.columns_sm),
                intToString(props.columns_md),
                intToString(props.columns),
                props.gap,
                if extra.is_empty() { "" } else { " " },
                extra,
            )))
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (children)
        }
    }
}

#[must_use]
/// Renders simple feature grid markup.
pub fn SimpleFeatureGrid(children: Markup) -> Markup {
    FeatureGrid(&FeatureGridProps::default(), children)
}

#[must_use]
/// Renders two column grid markup.
pub fn TwoColumnGrid(children: Markup) -> Markup {
    FeatureGrid(&FeatureGridProps::default().with_columns(1, 2, 2), children)
}

#[must_use]
/// Renders four column grid markup.
pub fn FourColumnGrid(children: Markup) -> Markup {
    FeatureGrid(&FeatureGridProps::default().with_columns(1, 2, 4), children)
}

#[must_use]
/// Renders feature item markup.
pub fn FeatureItem(
    icon: &str,
    title: &str,
    description: &str,
    class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    html! {
        div class=(format!("flex flex-col gap-3 p-6 rounded-xl {class}")) {
            @if !icon.is_empty() {
                div class="w-12 h-12 rounded-lg bg-primary/10 flex items-center justify-center" {
                    span class="text-2xl" { (icon) }
                }
            }
            @if !title.is_empty() {
                h3 class="font-semibold text-lg" { (title) }
            }
            @if !description.is_empty() {
                p class="text-sm text-muted-foreground leading-relaxed" { (description) }
            }
            (children)
        }
    }
}

#[must_use]
/// Renders feature card markup.
pub fn FeatureCard(icon: &str, title: &str, description: &str, href: &str, class: &str) -> Markup {
    if href.is_empty() {
        html! {
            div class=(format!("p-6 rounded-xl border border-border {class}")) {
                (featureCardContent(icon, title, description))
            }
        }
    } else {
        html! {
            a href=(href) class=(format!("block p-6 rounded-xl border border-border hover:border-primary/50 hover:bg-muted/30 transition-all duration-150 {class}")) {
                (featureCardContent(icon, title, description))
            }
        }
    }
}

#[must_use]
/// Computes feature card content for the component's markup or client-side bindings.
pub fn featureCardContent(icon: &str, title: &str, description: &str) -> Markup {
    html! {
        @if !icon.is_empty() {
            div class="w-10 h-10 rounded-lg bg-primary/10 flex items-center justify-center mb-4" {
                span class="text-xl" { (icon) }
            }
        }
        @if !title.is_empty() {
            h3 class="font-semibold mb-2" { (title) }
        }
        @if !description.is_empty() {
            p class="text-sm text-muted-foreground" { (description) }
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies helpers cover defaults columns gap attrs and int conversion.
    fn helpers_cover_defaults_columns_gap_attrs_and_int_conversion() {
        let props = FeatureGridProps::default();
        assert_eq!(props.columns, 3);
        assert_eq!(props.columns_md, 2);
        assert_eq!(props.columns_sm, 1);
        assert_eq!(props.gap, "8");
        assert_eq!(
            props.build_classes(),
            "grid grid-cols-1 md:grid-cols-2 lg:grid-cols-3 gap-8"
        );
        assert_eq!(
            FeatureGridProps::default()
                .with_columns(2, 3, 6)
                .with_gap("4")
                .with_class("items-start")
                .with_item_class("card")
                .build_classes(),
            "grid grid-cols-2 md:grid-cols-3 lg:grid-cols-6 gap-4 items-start"
        );
        assert_eq!(intToString(1), "1");
        assert_eq!(intToString(5), "5");
        assert_eq!(intToString(6), "6");
        assert_eq!(intToString(9), "3");
        let attrs = FeatureGridProps::default()
            .with_attribute("id", "features")
            .with_attribute("data-testid", "feature-grid")
            .build_attributes();
        assert_eq!(attrs.get("id").map(String::as_str), Some("features"));
        assert_eq!(
            attrs.get("data-testid").map(String::as_str),
            Some("feature-grid")
        );
    }

    #[test]
    /// Verifies feature grid convenience variants render children.
    fn feature_grid_convenience_variants_render_children() {
        let grid = FeatureGrid(
            &FeatureGridProps::default()
                .with_class("mt-8")
                .with_attribute("id", "grid"),
            html! { article { "Child" } },
        )
        .into_string();
        assert_eq!(
            grid,
            "<div class=\"grid grid-cols-1 md:grid-cols-2 lg:grid-cols-3 gap-8 mt-8\" id=\"grid\"><article>Child</article></div>"
        );
        assert!(
            SimpleFeatureGrid(html! { "A" })
                .into_string()
                .contains("lg:grid-cols-3")
        );
        assert!(
            TwoColumnGrid(html! { "B" })
                .into_string()
                .contains("lg:grid-cols-2")
        );
        assert!(
            FourColumnGrid(html! { "C" })
                .into_string()
                .contains("lg:grid-cols-4")
        );
    }

    #[test]
    /// Verifies feature item renders optional parts children and escapes text.
    fn feature_item_renders_optional_parts_children_and_escapes_text() {
        let full = FeatureItem(
            "<*>",
            "<Title>",
            "<Description>",
            "bg-card",
            html! { a href="/more" { "More" } },
        )
        .into_string();
        assert!(full.starts_with("<div class=\"flex flex-col gap-3 p-6 rounded-xl bg-card\">"));
        assert!(full.contains("<span class=\"text-2xl\">&lt;*&gt;</span>"));
        assert!(full.contains("<h3 class=\"font-semibold text-lg\">&lt;Title&gt;</h3>"));
        assert!(full.contains(
            "<p class=\"text-sm text-muted-foreground leading-relaxed\">&lt;Description&gt;</p>"
        ));
        assert!(full.contains("<a href=\"/more\">More</a>"));

        let empty = FeatureItem("", "", "", "", html! { span { "Only child" } }).into_string();
        assert_eq!(
            empty,
            "<div class=\"flex flex-col gap-3 p-6 rounded-xl \"><span>Only child</span></div>"
        );
    }

    #[test]
    /// Verifies feature card renders link and static card variations.
    fn feature_card_renders_link_and_static_card_variations() {
        let link = FeatureCard("<I>", "<Title>", "<Desc>", "/feature", "shadow-sm").into_string();
        assert!(link.starts_with("<a href=\"/feature\" class=\"block p-6 rounded-xl border border-border hover:border-primary/50 hover:bg-muted/30 transition-all duration-150 shadow-sm\">"));
        assert!(link.contains("<span class=\"text-xl\">&lt;I&gt;</span>"));
        assert!(link.contains("<h3 class=\"font-semibold mb-2\">&lt;Title&gt;</h3>"));
        assert!(link.contains("<p class=\"text-sm text-muted-foreground\">&lt;Desc&gt;</p>"));

        let card = FeatureCard("", "Title", "", "", "").into_string();
        assert_eq!(
            card,
            "<div class=\"p-6 rounded-xl border border-border \"><h3 class=\"font-semibold mb-2\">Title</h3></div>"
        );
        assert_eq!(featureCardContent("", "", "").into_string(), "");
    }
}
