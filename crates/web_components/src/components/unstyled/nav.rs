//! Nav markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "nav",
        name: "Nav",
    },
    ComponentInfo {
        family: "unstyled",
        module: "nav",
        name: "NavItem",
    },
    ComponentInfo {
        family: "unstyled",
        module: "nav",
        name: "HorizontalNav",
    },
    ComponentInfo {
        family: "unstyled",
        module: "nav",
        name: "VerticalNav",
    },
    ComponentInfo {
        family: "unstyled",
        module: "nav",
        name: "SimpleNavItem",
    },
    ComponentInfo {
        family: "unstyled",
        module: "nav",
        name: "NavItemWithIcon",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering nav markup.
pub struct NavProps {
    /// Axis along which the component lays out its content.
    pub orientation: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// IDs of elements that provide an accessible description.
    pub aria_described_by: String,
}

impl Default for NavProps {
    /// Creates the initial property values used by this component.
    fn default() -> Self {
        Self {
            orientation: "horizontal".to_string(),
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_label: String::new(),
            aria_described_by: String::new(),
        }
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering nav item markup.
pub struct NavItemProps {
    /// Navigation destination emitted on the rendered link.
    pub href: String,
    /// Whether the item uses its active-state presentation.
    pub active: bool,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
    /// Optional icon; `None` leaves this content or override unset.
    pub icon: Option<Markup>,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// Current-item value exposed to assistive technology within navigation.
    pub aria_current: String,
}

impl NavProps {
    #[must_use]
    /// Sets `orientation` and returns the updated properties. Axis along which the component lays out its content.
    pub fn with_orientation(mut self, value: impl Into<String>) -> Self {
        self.orientation = value.into();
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
    /// Sets `aria_described_by` and returns the updated properties. IDs of elements that provide an accessible description.
    pub fn with_aria_described_by(mut self, value: impl Into<String>) -> Self {
        self.aria_described_by = value.into();
        self
    }

    #[must_use]
    /// Computes classes from `orientation`, `class`.
    pub fn build_classes(&self) -> String {
        let orientation = if self.orientation == "vertical" {
            "flex-col space-y-1"
        } else {
            "flex-row space-x-1 items-center"
        };
        shared::build_classes(&["flex", orientation, self.class.as_str()])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.aria_label.is_empty() {
            attrs.insert("aria-label".to_string(), self.aria_label.clone());
        }
        if !self.aria_described_by.is_empty() {
            attrs.insert(
                "aria-describedby".to_string(),
                self.aria_described_by.clone(),
            );
        }
        attrs
    }
}

impl NavItemProps {
    #[must_use]
    /// Sets `href` and returns the updated properties. Navigation destination emitted on the rendered link.
    pub fn with_href(mut self, value: impl Into<String>) -> Self {
        self.href = value.into();
        self
    }

    #[must_use]
    /// Sets `active` and returns the updated properties. Whether the item uses its active-state presentation.
    pub const fn with_active(mut self, value: bool) -> Self {
        self.active = value;
        self
    }

    #[must_use]
    /// Sets `disabled` and returns the updated properties. Whether the control is rendered in its disabled state.
    pub const fn with_disabled(mut self, value: bool) -> Self {
        self.disabled = value;
        self
    }

    #[must_use]
    /// Sets `icon` and returns the updated properties.
    pub fn with_icon(mut self, icon: Markup) -> Self {
        self.icon = Some(icon);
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
    /// Sets `aria_current` and returns the updated properties. Current-item value exposed to assistive technology within navigation.
    pub fn with_aria_current(mut self, value: impl Into<String>) -> Self {
        self.aria_current = value.into();
        self
    }

    #[must_use]
    /// Computes classes from `active`, `disabled`, `class`.
    pub fn build_classes(&self) -> String {
        let state = if self.active {
            "bg-accent text-accent-foreground"
        } else if self.disabled {
            "pointer-events-none opacity-50 cursor-not-allowed"
        } else {
            "hover:bg-accent hover:text-accent-foreground"
        };
        shared::build_classes(&[
            "inline-flex items-center gap-2 px-3 py-2 text-sm font-medium rounded-md transition-all duration-150 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2",
            state,
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.aria_label.is_empty() {
            attrs.insert("aria-label".to_string(), self.aria_label.clone());
        }
        if self.active {
            attrs.insert(
                "aria-current".to_string(),
                if self.aria_current.is_empty() {
                    "page".to_string()
                } else {
                    self.aria_current.clone()
                },
            );
        }
        if self.disabled {
            attrs.insert("aria-disabled".to_string(), "true".to_string());
        }
        attrs
    }
}

#[must_use]
/// Renders nav markup.
pub fn Nav(props: &NavProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children: &Markup = children.borrow();
    let orientation = if props.orientation == "vertical" {
        "flex-col space-y-1"
    } else {
        "flex-row space-x-1 items-center"
    };
    let class_parts = ["flex", orientation, props.class.as_str()];
    html! {
        nav
            class=(shared::render_classes(&class_parts))
            role="navigation"
            aria-label=[shared::attr_or(&props.attributes, "aria-label", &props.aria_label)]
            aria-describedby=[shared::attr_or(&props.attributes, "aria-describedby", &props.aria_described_by)]
            id=[shared::attr_value(&props.attributes, "id")]
            data-testid=[shared::attr_value(&props.attributes, "data-testid")]
        {
            (children)
        }
    }
}

/// Computes nav item content for the component's markup or client-side bindings.
fn nav_item_content(props: &NavItemProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children: &Markup = children.borrow();
    html! {
        @if let Some(icon) = &props.icon {
            span class="nav-item-icon" {
                (icon)
            }
        }
        span class="nav-item-content" {
            (children)
        }
    }
}

/// Renders nav item markup with an extra class inserted before `props.class` without cloning `props`.
pub(crate) fn render_nav_item_with_prefix_class(
    props: &NavItemProps,
    prefix_class: &str,
    children: Markup,
) -> Markup {
    let state = if props.active {
        "bg-accent text-accent-foreground"
    } else if props.disabled {
        "pointer-events-none opacity-50 cursor-not-allowed"
    } else {
        "hover:bg-accent hover:text-accent-foreground"
    };
    let class_parts = [
        "inline-flex items-center gap-2 px-3 py-2 text-sm font-medium rounded-md transition-all duration-150 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2",
        state,
        prefix_class,
        props.class.as_str(),
    ];
    let aria_label = shared::attr_or(&props.attributes, "aria-label", &props.aria_label);
    let aria_current = if props.active {
        Some(if props.aria_current.is_empty() {
            "page"
        } else {
            props.aria_current.as_str()
        })
    } else {
        shared::attr_value(&props.attributes, "aria-current")
    };
    let id = shared::attr_value(&props.attributes, "id");
    let data_testid = shared::attr_value(&props.attributes, "data-testid");
    if props.disabled {
        html! {
            span
                class=(shared::render_classes(&class_parts))
                aria-label=[aria_label]
                aria-current=[aria_current]
                aria-disabled="true"
                id=[id]
                data-testid=[data_testid]
            {
                (nav_item_content(props, children))
            }
        }
    } else {
        html! {
            a
                href=(&props.href)
                class=(shared::render_classes(&class_parts))
                aria-label=[aria_label]
                aria-current=[aria_current]
                id=[id]
                data-testid=[data_testid]
            {
                (nav_item_content(props, children))
            }
        }
    }
}

#[must_use]
/// Renders nav item markup.
pub fn NavItem(props: &NavItemProps, children: Markup) -> Markup {
    render_nav_item_with_prefix_class(props, "", children)
}

#[must_use]
/// Renders horizontal nav markup.
pub fn HorizontalNav(aria_label: &str, class: &str, children: Markup) -> Markup {
    Nav(
        &NavProps::default()
            .with_orientation("horizontal")
            .with_aria_label(aria_label)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders vertical nav markup.
pub fn VerticalNav(aria_label: &str, class: &str, children: Markup) -> Markup {
    Nav(
        &NavProps::default()
            .with_orientation("vertical")
            .with_aria_label(aria_label)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders simple nav item markup.
pub fn SimpleNavItem(href: &str, active: bool, class: &str, children: Markup) -> Markup {
    NavItem(
        &NavItemProps::default()
            .with_href(href)
            .with_active(active)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders nav item with icon markup.
pub fn NavItemWithIcon(
    href: &str,
    active: bool,
    icon: Markup,
    class: &str,
    children: Markup,
) -> Markup {
    NavItem(
        &NavItemProps::default()
            .with_href(href)
            .with_active(active)
            .with_icon(icon)
            .with_class(class),
        children,
    )
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies nav helpers cover orientations classes and aria attrs.
    fn nav_helpers_cover_orientations_classes_and_aria_attrs() {
        let props = NavProps::default();
        assert_eq!(props.orientation, "horizontal");
        assert_eq!(
            props.build_classes(),
            "flex flex-row space-x-1 items-center"
        );
        assert_eq!(
            NavProps::default()
                .with_orientation("vertical")
                .with_class("gap-2")
                .build_classes(),
            "flex flex-col space-y-1 gap-2"
        );
        let attrs = NavProps::default()
            .with_aria_label("Primary")
            .with_aria_described_by("nav-help")
            .with_attribute("id", "primary-nav")
            .build_attributes();
        assert_eq!(attrs.get("aria-label").map(String::as_str), Some("Primary"));
        assert_eq!(
            attrs.get("aria-describedby").map(String::as_str),
            Some("nav-help")
        );
        assert_eq!(attrs.get("id").map(String::as_str), Some("primary-nav"));
    }

    #[test]
    /// Verifies nav item helpers cover active disabled icon and aria attrs.
    fn nav_item_helpers_cover_active_disabled_icon_and_aria_attrs() {
        assert_eq!(
            NavItemProps::default().build_classes(),
            "inline-flex items-center gap-2 px-3 py-2 text-sm font-medium rounded-md transition-all duration-150 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 hover:bg-accent hover:text-accent-foreground"
        );
        assert!(
            NavItemProps::default()
                .with_active(true)
                .build_classes()
                .contains("bg-accent text-accent-foreground")
        );
        assert!(
            NavItemProps::default()
                .with_disabled(true)
                .build_classes()
                .contains("pointer-events-none opacity-50 cursor-not-allowed")
        );
        let attrs = NavItemProps::default()
            .with_active(true)
            .with_aria_current("step")
            .with_aria_label("Step one")
            .with_attribute("id", "step-one")
            .build_attributes();
        assert_eq!(attrs.get("aria-current").map(String::as_str), Some("step"));
        assert_eq!(
            attrs.get("aria-label").map(String::as_str),
            Some("Step one")
        );
        assert_eq!(attrs.get("id").map(String::as_str), Some("step-one"));
        assert_eq!(
            NavItemProps::default()
                .with_active(true)
                .build_attributes()
                .get("aria-current")
                .map(String::as_str),
            Some("page")
        );
        assert_eq!(
            NavItemProps::default()
                .with_disabled(true)
                .build_attributes()
                .get("aria-disabled")
                .map(String::as_str),
            Some("true")
        );
    }

    #[test]
    /// Verifies nav and items render links disabled spans icons and escaping.
    fn nav_and_items_render_links_disabled_spans_icons_and_escaping() {
        let rendered = Nav(
            &NavProps::default()
                .with_aria_label("Main")
                .with_attribute("data-testid", "main-nav"),
            html! {
                (NavItem(
                    &NavItemProps::default()
                        .with_href("/home")
                        .with_active(true)
                        .with_icon(html! { svg data-testid="home-icon" {} }),
                    html! { "<Home>" },
                ))
                (NavItem(
                    &NavItemProps::default()
                        .with_disabled(true)
                        .with_aria_label("Disabled"),
                    html! { "Disabled" },
                ))
            },
        )
        .into_string();
        assert!(rendered.starts_with(
            "<nav class=\"flex flex-row space-x-1 items-center\" role=\"navigation\""
        ));
        assert!(rendered.contains("aria-label=\"Main\""));
        assert!(rendered.contains("data-testid=\"main-nav\""));
        assert!(rendered.contains("<a href=\"/home\""));
        assert!(rendered.contains("aria-current=\"page\""));
        assert!(rendered.contains(
            "<span class=\"nav-item-icon\"><svg data-testid=\"home-icon\"></svg></span>"
        ));
        assert!(rendered.contains("<span class=\"nav-item-content\">&lt;Home&gt;</span>"));
        assert!(rendered.contains("<span class=\"inline-flex items-center gap-2"));
        assert!(rendered.contains("aria-label=\"Disabled\""));
        assert!(rendered.contains("aria-disabled=\"true\""));
        assert!(rendered.contains("<span class=\"nav-item-content\">Disabled</span>"));
    }

    #[test]
    /// Verifies convenience nav components render expected html.
    fn convenience_nav_components_render_expected_html() {
        let horizontal = HorizontalNav("Primary", "top", html! { "Body" }).into_string();
        assert_eq!(
            horizontal,
            "<nav class=\"flex flex-row space-x-1 items-center top\" role=\"navigation\" aria-label=\"Primary\">Body</nav>"
        );
        let vertical = VerticalNav("Side", "", html! {}).into_string();
        assert!(vertical.contains("class=\"flex flex-col space-y-1\""));
        assert!(vertical.contains("aria-label=\"Side\""));
        let simple = SimpleNavItem("/docs", false, "link", html! { "Docs" }).into_string();
        assert!(simple.contains("<a href=\"/docs\""));
        assert!(simple.contains("link\""));
        assert!(simple.contains(">Docs</span></a>"));
        let with_icon = NavItemWithIcon(
            "/settings",
            true,
            html! { svg data-testid="settings-icon" {} },
            "settings",
            html! { "Settings" },
        )
        .into_string();
        assert!(with_icon.contains("aria-current=\"page\""));
        assert!(with_icon.contains(
            "<span class=\"nav-item-icon\"><svg data-testid=\"settings-icon\"></svg></span>"
        ));
    }
}
