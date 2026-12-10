//! Breadcrumb markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "breadcrumb",
        name: "Breadcrumb",
    },
    ComponentInfo {
        family: "unstyled",
        module: "breadcrumb",
        name: "BreadcrumbItem",
    },
    ComponentInfo {
        family: "unstyled",
        module: "breadcrumb",
        name: "BreadcrumbSeparator",
    },
    ComponentInfo {
        family: "unstyled",
        module: "breadcrumb",
        name: "BreadcrumbEllipsis",
    },
    ComponentInfo {
        family: "unstyled",
        module: "breadcrumb",
        name: "SimpleBreadcrumb",
    },
    ComponentInfo {
        family: "unstyled",
        module: "breadcrumb",
        name: "BreadcrumbLink",
    },
    ComponentInfo {
        family: "unstyled",
        module: "breadcrumb",
        name: "BreadcrumbCurrent",
    },
    ComponentInfo {
        family: "unstyled",
        module: "breadcrumb",
        name: "BreadcrumbWithSeparator",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering breadcrumb markup.
pub struct BreadcrumbProps {
    /// Separator used when rendering this component.
    pub separator: String,
    /// Upper limit for items.
    pub max_items: i32,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
}

impl Default for BreadcrumbProps {
    /// Creates the initial property values with `max_items = 0`.
    fn default() -> Self {
        Self {
            separator: "/".to_string(),
            max_items: 0,
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_label: String::new(),
        }
    }
}

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Configuration for rendering breadcrumb item markup.
pub struct BreadcrumbItemProps {
    /// Navigation destination emitted on the rendered link.
    pub href: String,
    /// Whether the calendar cell belongs to the displayed month.
    pub current: bool,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl BreadcrumbProps {
    #[must_use]
    /// Sets `separator` and returns the updated properties.
    pub fn with_separator(mut self, value: impl Into<String>) -> Self {
        self.separator = value.into();
        self
    }

    #[must_use]
    /// Sets `max_items` and returns the updated properties.
    pub const fn with_max_items(mut self, value: i32) -> Self {
        self.max_items = value;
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
    /// Sets `aria_label` and returns the updated properties. Accessible name supplied to assistive technology.
    pub fn with_aria_label(mut self, value: impl Into<String>) -> Self {
        self.aria_label = value.into();
        self
    }

    #[must_use]
    /// Computes classes from `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "flex items-center space-x-2 text-sm text-muted-foreground",
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

impl BreadcrumbItemProps {
    #[must_use]
    /// Sets `href` and returns the updated properties. Navigation destination emitted on the rendered link.
    pub fn with_href(mut self, value: impl Into<String>) -> Self {
        self.href = value.into();
        self
    }

    #[must_use]
    /// Sets `current` and returns the updated properties. Whether the calendar cell belongs to the displayed month.
    pub const fn with_current(mut self, value: bool) -> Self {
        self.current = value;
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
    /// Computes classes from `current`, `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "hover:text-foreground transition-colors duration-150",
            if self.current {
                "text-foreground font-medium pointer-events-none"
            } else {
                ""
            },
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if self.current {
            attrs.insert("aria-current".to_string(), "page".to_string());
        }
        attrs
    }
}

#[must_use]
/// Returns breadcrumb aria label for the current component configuration.
pub fn resolveBreadcrumbAriaLabel(props: &BreadcrumbProps) -> String {
    if props.aria_label.is_empty() {
        "Breadcrumb".to_string()
    } else {
        props.aria_label.clone()
    }
}

/// Renders `Breadcrumb` with an optional extra class appended without cloning props or attributes.
pub(crate) fn render_breadcrumb_with_extra_class(
    props: &BreadcrumbProps,
    extra_class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    let attrs = &props.attributes;
    let class_parts = [
        "flex items-center space-x-2 text-sm text-muted-foreground",
        props.class.as_str(),
        extra_class,
    ];
    let aria_label = if props.aria_label.is_empty() {
        "Breadcrumb"
    } else {
        props.aria_label.as_str()
    };
    html! {
        nav
            class=(shared::render_classes(&class_parts))
            aria-label=(aria_label)
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            ol class="flex items-center space-x-2 list-none" {
                (children)
            }
        }
    }
}

#[must_use]
/// Renders breadcrumb markup.
pub fn Breadcrumb(props: &BreadcrumbProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    render_breadcrumb_with_extra_class(props, "", children)
}

/// Renders `BreadcrumbItem` with an optional prefix class before `props.class` without cloning props or attributes.
pub(crate) fn render_breadcrumb_item_with_prefix(
    props: &BreadcrumbItemProps,
    prefix_class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    let attrs = &props.attributes;
    let class_parts = [
        "hover:text-foreground transition-colors duration-150",
        if props.current {
            "text-foreground font-medium pointer-events-none"
        } else {
            ""
        },
        prefix_class,
        props.class.as_str(),
    ];
    html! {
        li class="flex items-center space-x-2" {
            @if props.current {
                span
                    class=(shared::render_classes(&class_parts))
                    aria-current="page"
                    id=[shared::attr_value(attrs, "id")]
                    data-testid=[shared::attr_value(attrs, "data-testid")]
                {
                    (children)
                }
            } @else {
                a
                    href=(&props.href)
                    class=(shared::render_classes(&class_parts))
                    id=[shared::attr_value(attrs, "id")]
                    data-testid=[shared::attr_value(attrs, "data-testid")]
                {
                    (children)
                }
            }
        }
    }
}

#[must_use]
/// Renders breadcrumb item markup.
pub fn BreadcrumbItem(
    props: &BreadcrumbItemProps,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    render_breadcrumb_item_with_prefix(props, "", children)
}

#[must_use]
/// Renders breadcrumb separator markup.
pub fn BreadcrumbSeparator(separator: &str) -> Markup {
    html! {
        li class="flex items-center" role="presentation" aria-hidden="true" {
            span class="text-muted-foreground" { (separator) }
        }
    }
}

#[must_use]
/// Renders breadcrumb ellipsis markup.
pub fn BreadcrumbEllipsis() -> Markup {
    html! {
        li class="flex items-center" role="presentation" aria-hidden="true" {
            span class="text-muted-foreground" { "..." }
        }
    }
}

#[must_use]
/// Renders simple breadcrumb markup.
pub fn SimpleBreadcrumb(
    separator: &str,
    aria_label: &str,
    class: &str,
    children: Markup,
) -> Markup {
    Breadcrumb(
        &BreadcrumbProps::default()
            .with_separator(separator)
            .with_aria_label(aria_label)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders breadcrumb link markup.
pub fn BreadcrumbLink(href: &str, class: &str, children: Markup) -> Markup {
    BreadcrumbItem(
        &BreadcrumbItemProps::default()
            .with_href(href)
            .with_current(false)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders breadcrumb current markup.
pub fn BreadcrumbCurrent(class: &str, children: Markup) -> Markup {
    BreadcrumbItem(
        &BreadcrumbItemProps::default()
            .with_current(true)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders breadcrumb with separator markup.
pub fn BreadcrumbWithSeparator(
    props: &BreadcrumbItemProps,
    separator: &str,
    is_last: bool,
    children: Markup,
) -> Markup {
    html! {
        (BreadcrumbItem(props, children))
        @if !is_last {
            (BreadcrumbSeparator(separator))
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies helpers cover defaults classes attrs aria and item state.
    fn helpers_cover_defaults_classes_attrs_aria_and_item_state() {
        let props = BreadcrumbProps::default();
        assert_eq!(props.separator, "/");
        assert_eq!(props.max_items, 0);
        assert_eq!(
            props.build_classes(),
            "flex items-center space-x-2 text-sm text-muted-foreground"
        );
        assert_eq!(resolveBreadcrumbAriaLabel(&props), "Breadcrumb");
        assert_eq!(
            resolveBreadcrumbAriaLabel(&props.clone().with_aria_label("Path")),
            "Path"
        );
        assert_eq!(
            props.with_class("mb-4").build_classes(),
            "flex items-center space-x-2 text-sm text-muted-foreground mb-4"
        );
        let attrs = BreadcrumbProps::default()
            .with_max_items(3)
            .with_attribute("id", "crumbs")
            .build_attributes();
        assert_eq!(attrs.get("id").map(String::as_str), Some("crumbs"));

        let item = BreadcrumbItemProps::default()
            .with_current(true)
            .with_class("current");
        assert_eq!(
            item.build_classes(),
            "hover:text-foreground transition-colors duration-150 text-foreground font-medium pointer-events-none current"
        );
        assert_eq!(
            item.build_attributes()
                .get("aria-current")
                .map(String::as_str),
            Some("page")
        );
    }

    #[test]
    /// Verifies breadcrumb renders nav items separators and escaping.
    fn breadcrumb_renders_nav_items_separators_and_escaping() {
        let html = Breadcrumb(
            &BreadcrumbProps::default()
                .with_aria_label("Site path")
                .with_class("custom")
                .with_attribute("data-testid", "breadcrumb"),
            html! {
                (BreadcrumbItem(&BreadcrumbItemProps::default().with_href("/"), html! { "Home" }))
                (BreadcrumbSeparator(">"))
                (BreadcrumbItem(
                    &BreadcrumbItemProps::default()
                        .with_current(true)
                        .with_attribute("id", "current"),
                    html! { "<Settings>" },
                ))
            },
        )
        .into_string();
        assert!(html.starts_with(
            "<nav class=\"flex items-center space-x-2 text-sm text-muted-foreground custom\""
        ));
        assert!(html.contains("aria-label=\"Site path\""));
        assert!(html.contains("data-testid=\"breadcrumb\""));
        assert!(html.contains("<ol class=\"flex items-center space-x-2 list-none\">"));
        assert!(html.contains(
            "<a href=\"/\" class=\"hover:text-foreground transition-colors duration-150\">Home</a>"
        ));
        assert!(html.contains("<span class=\"text-muted-foreground\">&gt;</span>"));
        assert!(html.contains("<span class=\"hover:text-foreground transition-colors duration-150 text-foreground font-medium pointer-events-none\" aria-current=\"page\" id=\"current\">&lt;Settings&gt;</span>"));
    }

    #[test]
    /// Verifies convenience components render expected html.
    fn convenience_components_render_expected_html() {
        let simple = SimpleBreadcrumb("/", "Trail", "small", html! { "Body" }).into_string();
        assert_eq!(
            simple,
            "<nav class=\"flex items-center space-x-2 text-sm text-muted-foreground small\" aria-label=\"Trail\"><ol class=\"flex items-center space-x-2 list-none\">Body</ol></nav>"
        );
        let link = BreadcrumbLink("/docs", "link", html! { "Docs" }).into_string();
        assert!(link.contains("<a href=\"/docs\" class=\"hover:text-foreground transition-colors duration-150 link\">Docs</a>"));
        let current = BreadcrumbCurrent("current", html! { "Now" }).into_string();
        assert!(current.contains("aria-current=\"page\""));
        assert!(current.contains(">Now</span>"));
        assert_eq!(
            BreadcrumbEllipsis().into_string(),
            "<li class=\"flex items-center\" role=\"presentation\" aria-hidden=\"true\"><span class=\"text-muted-foreground\">...</span></li>"
        );
        let with_separator = BreadcrumbWithSeparator(
            &BreadcrumbItemProps::default().with_href("/a"),
            "/",
            false,
            html! { "A" },
        )
        .into_string();
        assert!(with_separator.contains("<a href=\"/a\""));
        assert!(with_separator.contains("<span class=\"text-muted-foreground\">/</span>"));
        let last = BreadcrumbWithSeparator(
            &BreadcrumbItemProps::default().with_href("/b"),
            "/",
            true,
            html! { "B" },
        )
        .into_string();
        assert!(!last.contains("role=\"presentation\""));
    }
}
