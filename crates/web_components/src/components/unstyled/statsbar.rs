//! Statsbar markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::unstyled::statcard::{self, StatCardProps};
use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "statsbar",
        name: "StatsBar",
    },
    ComponentInfo {
        family: "unstyled",
        module: "statsbar",
        name: "SimpleStatsBar",
    },
];

#[derive(Clone, Debug)]
/// Configuration for rendering stats bar markup.
pub struct StatsBarProps {
    /// Ordered items rendered by this component.
    pub items: Vec<StatCardProps>,
    /// Columns used when rendering this component.
    pub columns: i32,
    /// Columns md used when rendering this component.
    pub columns_md: i32,
    /// Columns sm used when rendering this component.
    pub columns_sm: i32,
    /// Spacing token between adjacent children.
    pub gap: String,
    /// Visual variant token used to choose colors and emphasis.
    pub variant: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for each rendered item.
    pub item_class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for StatsBarProps {
    /// Creates the initial property values used by this component.
    fn default() -> Self {
        Self {
            items: Vec::new(),
            columns: 4,
            columns_md: 2,
            columns_sm: 2,
            gap: "8".to_string(),
            variant: "card".to_string(),
            class: String::new(),
            item_class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl StatsBarProps {
    #[must_use]
    /// Sets `items` and returns the updated properties.
    pub fn with_items(mut self, items: Vec<StatCardProps>) -> Self {
        self.items = items;
        self
    }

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
    /// Sets `variant` and returns the updated properties. Visual variant token used to choose colors and emphasis.
    pub fn with_variant(mut self, value: impl Into<String>) -> Self {
        self.variant = value.into();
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
    /// Computes classes from `columns_sm`, `columns_md`, `columns`, `gap`, `variant`.
    pub fn build_classes(&self) -> String {
        let grid_classes = format!(
            "grid grid-cols-{} md:grid-cols-{} lg:grid-cols-{} gap-{}",
            intToString(self.columns_sm),
            intToString(self.columns_md),
            intToString(self.columns),
            self.gap
        );
        let variant_classes = match self.variant.as_str() {
            "card" => "text-center",
            "separated" => "divide-x divide-border",
            _ => "",
        };
        shared::build_classes(&[grid_classes.as_str(), variant_classes, self.class.as_str()])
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
        3 => "3",
        5 => "5",
        6 => "6",
        _ => "4",
    }
}

#[must_use]
/// Renders stats bar markup.
pub fn StatsBar(props: &StatsBarProps) -> Markup {
    let attrs = &props.attributes;
    let variant_classes = match props.variant.as_str() {
        "card" => "text-center",
        "separated" => "divide-x divide-border",
        _ => "",
    };
    let extra = props.class.trim();
    html! {
        div
            class=(maud::display(format_args!(
                "grid grid-cols-{} md:grid-cols-{} lg:grid-cols-{} gap-{}{}{}{}{}",
                intToString(props.columns_sm),
                intToString(props.columns_md),
                intToString(props.columns),
                props.gap,
                if variant_classes.is_empty() { "" } else { " " },
                variant_classes,
                if extra.is_empty() { "" } else { " " },
                extra,
            )))
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            @for item in &props.items {
                (statcard::render_stat_card_with_class(item, props.item_class.as_str()))
            }
        }
    }
}

#[must_use]
/// Renders simple stats bar markup.
pub fn SimpleStatsBar(items: Vec<StatCardProps>) -> Markup {
    StatsBar(&StatsBarProps::default().with_items(items))
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    /// Computes item for the component's markup or client-side bindings.
    fn item(value: &str, label: &str) -> StatCardProps {
        StatCardProps::default().with_value(value).with_label(label)
    }

    #[test]
    /// Verifies helpers cover defaults columns variants attrs and ints.
    fn helpers_cover_defaults_columns_variants_attrs_and_ints() {
        let props = StatsBarProps::default();
        assert_eq!(props.columns, 4);
        assert_eq!(props.columns_md, 2);
        assert_eq!(props.columns_sm, 2);
        assert_eq!(props.gap, "8");
        assert_eq!(props.variant, "card");
        assert_eq!(
            props.build_classes(),
            "grid grid-cols-2 md:grid-cols-2 lg:grid-cols-4 gap-8 text-center"
        );
        assert_eq!(
            StatsBarProps::default()
                .with_columns(1, 3, 6)
                .with_gap("4")
                .with_variant("separated")
                .with_class("py-6")
                .build_classes(),
            "grid grid-cols-1 md:grid-cols-3 lg:grid-cols-6 gap-4 divide-x divide-border py-6"
        );
        assert_eq!(
            StatsBarProps::default()
                .with_variant("inline")
                .build_classes(),
            "grid grid-cols-2 md:grid-cols-2 lg:grid-cols-4 gap-8"
        );
        assert_eq!(intToString(1), "1");
        assert_eq!(intToString(5), "5");
        assert_eq!(intToString(6), "6");
        assert_eq!(intToString(9), "4");
        let attrs = StatsBarProps::default()
            .with_attribute("id", "stats")
            .with_attribute("data-testid", "statsbar")
            .build_attributes();
        assert_eq!(attrs.get("id").map(String::as_str), Some("stats"));
        assert_eq!(
            attrs.get("data-testid").map(String::as_str),
            Some("statsbar")
        );
    }

    #[test]
    /// Verifies statsbar renders items with item class and escapes values.
    fn statsbar_renders_items_with_item_class_and_escapes_values() {
        let html = StatsBar(
            &StatsBarProps::default()
                .with_items(vec![item("<10M>", "Users"), item("95%", "<Accuracy>")])
                .with_item_class("px-4")
                .with_attribute("id", "homepage-stats")
                .with_attribute("data-testid", "stats"),
        )
        .into_string();
        assert!(html.starts_with(
            "<div class=\"grid grid-cols-2 md:grid-cols-2 lg:grid-cols-4 gap-8 text-center\""
        ));
        assert!(html.contains("id=\"homepage-stats\""));
        assert!(html.contains("data-testid=\"stats\""));
        assert_eq!(
            html.matches("class=\"stat-card text-center px-4\"").count(),
            2
        );
        assert!(html.contains("&lt;10M&gt;"));
        assert!(html.contains("&lt;Accuracy&gt;"));
        assert!(html.contains(">Users</div>"));
    }

    #[test]
    /// Verifies simple statsbar and empty items render expected html.
    fn simple_statsbar_and_empty_items_render_expected_html() {
        let simple = SimpleStatsBar(vec![item("24/7", "Support")]).into_string();
        assert!(simple.starts_with(
            "<div class=\"grid grid-cols-2 md:grid-cols-2 lg:grid-cols-4 gap-8 text-center\">"
        ));
        assert!(simple.contains(">24/7</div>"));
        assert!(simple.contains(">Support</div>"));

        let empty = StatsBar(&StatsBarProps::default()).into_string();
        assert_eq!(
            empty,
            "<div class=\"grid grid-cols-2 md:grid-cols-2 lg:grid-cols-4 gap-8 text-center\"></div>"
        );
    }
}
