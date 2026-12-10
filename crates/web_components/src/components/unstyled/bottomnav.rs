//! Bottomnav markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "bottomnav",
        name: "BottomNavItem",
    },
    ComponentInfo {
        family: "unstyled",
        module: "bottomnav",
        name: "BottomNav",
    },
    ComponentInfo {
        family: "unstyled",
        module: "bottomnav",
        name: "SimpleBottomNav",
    },
    ComponentInfo {
        family: "unstyled",
        module: "bottomnav",
        name: "SimpleBottomNavItem",
    },
];

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Configuration for rendering bottom nav item markup.
pub struct BottomNavItemProps {
    /// Navigation destination emitted on the rendered link.
    pub href: String,
    /// Visible label displayed alongside the component's value or control.
    pub label: String,
    /// Icon used when rendering this component.
    pub icon: String,
    /// Whether this item is active.
    pub is_active: bool,
    /// Badge used when rendering this component.
    pub badge: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl BottomNavItemProps {
    #[must_use]
    /// Sets `href` and returns the updated properties. Navigation destination emitted on the rendered link.
    pub fn with_href(mut self, value: impl Into<String>) -> Self {
        self.href = value.into();
        self
    }

    #[must_use]
    /// Sets `label` and returns the updated properties. Visible label displayed alongside the component's value or control.
    pub fn with_label(mut self, value: impl Into<String>) -> Self {
        self.label = value.into();
        self
    }

    #[must_use]
    /// Sets `icon` and returns the updated properties.
    pub fn with_icon(mut self, value: impl Into<String>) -> Self {
        self.icon = value.into();
        self
    }

    #[must_use]
    /// Sets `is_active` and returns the updated properties.
    pub const fn with_active(mut self, value: bool) -> Self {
        self.is_active = value;
        self
    }

    #[must_use]
    /// Sets `badge` and returns the updated properties.
    pub fn with_badge(mut self, value: impl Into<String>) -> Self {
        self.badge = value.into();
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
    /// Computes classes from `is_active`, `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "flex flex-col items-center justify-center gap-1 py-2 px-3 text-xs transition-colors duration-150",
            if self.is_active {
                "text-primary"
            } else {
                "text-muted-foreground hover:text-foreground"
            },
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Configuration for rendering bottom nav markup.
pub struct BottomNavProps {
    /// Ordered items rendered by this component.
    pub items: Vec<BottomNavItemProps>,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl BottomNavProps {
    #[must_use]
    /// Sets `items` and returns the updated properties.
    pub fn with_items(mut self, value: Vec<BottomNavItemProps>) -> Self {
        self.items = value;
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
        shared::build_classes(&[
            "fixed bottom-0 left-0 right-0 bg-background border-t border-border safe-area-inset-bottom",
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

/// Renders bottom nav item markup with an extra trailing class appended without cloning `props`.
pub(crate) fn render_bottom_nav_item_with_extra_class(
    props: &BottomNavItemProps,
    extra_class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    let class_parts = [
        "flex flex-col items-center justify-center gap-1 py-2 px-3 text-xs transition-colors duration-150",
        if props.is_active {
            "text-primary"
        } else {
            "text-muted-foreground hover:text-foreground"
        },
        props.class.as_str(),
        extra_class,
    ];
    html! {
        a
            href=(&props.href)
            class=(shared::render_classes(&class_parts))
            aria-current=[if props.is_active { Some("page") } else { None }]
            id=[shared::attr_value(&props.attributes, "id")]
            data-testid=[shared::attr_value(&props.attributes, "data-testid")]
        {
            div class="relative" {
                @if !props.icon.is_empty() {
                    span class="text-lg" { (&props.icon) }
                } @else {
                    (children)
                }
                @if !props.badge.is_empty() {
                    span class="absolute -top-1 -right-1 min-w-[16px] h-4 px-1 text-[10px] font-bold bg-destructive text-destructive-foreground rounded-full flex items-center justify-center" {
                        (&props.badge)
                    }
                }
            }
            @if !props.label.is_empty() {
                span { (&props.label) }
            }
        }
    }
}

#[must_use]
/// Renders bottom nav item markup.
pub fn BottomNavItem(
    props: &BottomNavItemProps,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    render_bottom_nav_item_with_extra_class(props, "", children)
}

/// Renders bottom nav markup with an extra trailing class appended without cloning `props`.
pub(crate) fn render_bottom_nav_with_extra_class(
    props: &BottomNavProps,
    extra_class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    let class_parts = [
        "fixed bottom-0 left-0 right-0 bg-background border-t border-border safe-area-inset-bottom",
        props.class.as_str(),
        extra_class,
    ];
    html! {
        nav
            class=(shared::render_classes(&class_parts))
            role="navigation"
            aria-label=(shared::default_strings().bottom_nav_aria_label)
            id=[shared::attr_value(&props.attributes, "id")]
            data-testid=[shared::attr_value(&props.attributes, "data-testid")]
        {
            div class="flex items-center justify-around max-w-lg mx-auto" {
                @for item in &props.items {
                    (BottomNavItem(item, html! {}))
                }
                (children)
            }
        }
    }
}

#[must_use]
/// Renders bottom nav markup.
pub fn BottomNav(props: &BottomNavProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    render_bottom_nav_with_extra_class(props, "", children)
}

#[must_use]
/// Renders simple bottom nav markup.
pub fn SimpleBottomNav(items: Vec<BottomNavItemProps>, class: &str) -> Markup {
    BottomNav(
        &BottomNavProps::default()
            .with_items(items)
            .with_class(class),
        html! {},
    )
}

#[must_use]
/// Renders simple bottom nav item markup.
pub fn SimpleBottomNavItem(icon: &str, label: &str, href: &str, is_active: bool) -> Markup {
    BottomNavItem(
        &BottomNavItemProps::default()
            .with_icon(icon)
            .with_label(label)
            .with_href(href)
            .with_active(is_active),
        html! {},
    )
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies helpers cover item and nav classes attrs.
    fn helpers_cover_item_and_nav_classes_attrs() {
        assert_eq!(
            BottomNavItemProps::default().build_classes(),
            "flex flex-col items-center justify-center gap-1 py-2 px-3 text-xs transition-colors duration-150 text-muted-foreground hover:text-foreground"
        );
        assert_eq!(
            BottomNavItemProps::default()
                .with_active(true)
                .with_class("custom")
                .build_classes(),
            "flex flex-col items-center justify-center gap-1 py-2 px-3 text-xs transition-colors duration-150 text-primary custom"
        );
        let item_attrs = BottomNavItemProps::default()
            .with_attribute("id", "home")
            .build_attributes();
        assert_eq!(item_attrs.get("id").map(String::as_str), Some("home"));
        assert_eq!(
            BottomNavProps::default().build_classes(),
            "fixed bottom-0 left-0 right-0 bg-background border-t border-border safe-area-inset-bottom"
        );
        let nav_attrs = BottomNavProps::default()
            .with_class("z-50")
            .with_attribute("data-testid", "bottom-nav")
            .build_attributes();
        assert_eq!(
            nav_attrs.get("data-testid").map(String::as_str),
            Some("bottom-nav")
        );
    }

    #[test]
    /// Verifies bottom nav item renders active badge icon child and escaped text.
    fn bottom_nav_item_renders_active_badge_icon_child_and_escaped_text() {
        let active = BottomNavItem(
            &BottomNavItemProps::default()
                .with_href("/home")
                .with_label("<Home>")
                .with_icon("<H>")
                .with_badge("<3>")
                .with_active(true)
                .with_attribute("data-testid", "home-item"),
            html! { "Ignored" },
        )
        .into_string();
        assert!(active.starts_with("<a href=\"/home\""));
        assert!(active.contains("text-primary"));
        assert!(active.contains("aria-current=\"page\""));
        assert!(active.contains("data-testid=\"home-item\""));
        assert!(active.contains("<span class=\"text-lg\">&lt;H&gt;</span>"));
        assert!(active.contains(">&lt;3&gt;</span>"));
        assert!(active.contains("<span>&lt;Home&gt;</span>"));
        assert!(!active.contains("Ignored"));

        let child = BottomNavItem(
            &BottomNavItemProps::default().with_href("/custom"),
            html! { svg data-testid="custom-icon" {} },
        )
        .into_string();
        assert!(
            child.contains("<div class=\"relative\"><svg data-testid=\"custom-icon\"></svg></div>")
        );
        assert!(!child.contains("aria-current"));
    }

    #[test]
    /// Verifies bottom nav and simple variants render expected html.
    fn bottom_nav_and_simple_variants_render_expected_html() {
        let item = BottomNavItemProps::default()
            .with_href("/search")
            .with_icon("S")
            .with_label("Search");
        let nav = BottomNav(
            &BottomNavProps::default()
                .with_items(vec![item])
                .with_class("z-50")
                .with_attribute("id", "mobile-nav"),
            html! { a href="/extra" { "Extra" } },
        )
        .into_string();
        assert!(nav.starts_with("<nav class=\"fixed bottom-0 left-0 right-0 bg-background border-t border-border safe-area-inset-bottom z-50\""));
        assert!(nav.contains("role=\"navigation\""));
        assert!(nav.contains("aria-label=\"Bottom navigation\""));
        assert!(nav.contains("id=\"mobile-nav\""));
        assert!(nav.contains("<div class=\"flex items-center justify-around max-w-lg mx-auto\">"));
        assert!(nav.contains("<span>Search</span>"));
        assert!(nav.contains("<a href=\"/extra\">Extra</a>"));

        let simple_nav = SimpleBottomNav(
            vec![
                BottomNavItemProps::default()
                    .with_href("/")
                    .with_label("Home"),
            ],
            "fixed",
        )
        .into_string();
        assert!(simple_nav.contains("safe-area-inset-bottom fixed"));
        assert!(simple_nav.contains(">Home</span>"));

        let simple_item = SimpleBottomNavItem("H", "Home", "/", true).into_string();
        assert!(simple_item.contains("href=\"/\""));
        assert!(simple_item.contains("aria-current=\"page\""));
        assert!(simple_item.contains("<span class=\"text-lg\">H</span>"));
    }
}
