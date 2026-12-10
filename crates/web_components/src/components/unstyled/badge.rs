//! Badge markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "badge",
        name: "Badge",
    },
    ComponentInfo {
        family: "unstyled",
        module: "badge",
        name: "BadgeWithIcon",
    },
    ComponentInfo {
        family: "unstyled",
        module: "badge",
        name: "BadgeGroup",
    },
    ComponentInfo {
        family: "unstyled",
        module: "badge",
        name: "DotBadge",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering badge markup.
pub struct BadgeProps {
    /// Visual variant token used to choose colors and emphasis.
    pub variant: &'static str,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Whether the badge uses fully rounded ends.
    pub pill: bool,
    /// Whether a removal button is shown alongside the badge content.
    pub removable: bool,
    /// Client-side expression run by the removal control.
    pub on_remove: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
}

impl Default for BadgeProps {
    /// Creates the initial property values with `variant = shared::VARIANT_DEFAULT`, `size = shared::SIZE_MD`, `pill = false`, `removable = false`.
    fn default() -> Self {
        Self {
            variant: shared::VARIANT_DEFAULT,
            size: shared::SIZE_MD,
            pill: false,
            removable: false,
            on_remove: String::new(),
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_label: String::new(),
        }
    }
}

impl BadgeProps {
    #[must_use]
    /// Sets `variant` and returns the updated properties. Visual variant token used to choose colors and emphasis.
    pub const fn with_variant(mut self, variant: &'static str) -> Self {
        self.variant = variant;
        self
    }

    #[must_use]
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, size: &'static str) -> Self {
        self.size = size;
        self
    }

    #[must_use]
    /// Sets `pill` and returns the updated properties. Whether the badge uses fully rounded ends.
    pub const fn with_pill(mut self, pill: bool) -> Self {
        self.pill = pill;
        self
    }

    #[must_use]
    /// Sets `removable` and returns the updated properties. Whether a removal button is shown alongside the badge content.
    pub const fn with_removable(mut self, removable: bool) -> Self {
        self.removable = removable;
        self
    }

    #[must_use]
    /// Sets `on_remove` and returns the updated properties. Client-side expression run by the removal control.
    pub fn with_on_remove(mut self, on_remove: impl Into<String>) -> Self {
        self.on_remove = on_remove.into();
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
    /// Sets `aria_label` and returns the updated properties. Accessible name supplied to assistive technology.
    pub fn with_aria_label(mut self, aria_label: impl Into<String>) -> Self {
        self.aria_label = aria_label.into();
        self
    }

    #[must_use]
    /// Computes classes from `variant`, `size`, `pill`, `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "inline-flex items-center justify-center gap-1 font-medium transition-all duration-150 border hover:brightness-95",
            shared::badge_variant_classes(self.variant),
            shared::badge_size_classes(self.size),
            if self.pill {
                "rounded-full"
            } else {
                "rounded-md"
            },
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
        attrs
    }

    #[must_use]
    /// Builds remove attributes from component configuration and supplied attribute values.
    pub fn get_remove_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = BTreeMap::new();
        if !self.on_remove.is_empty() {
            attrs.insert("onclick".to_string(), self.on_remove.clone());
        }
        attrs
    }
}

/// Renders `Badge` with an optional prefix class before `props.class` without cloning props or attributes.
pub(crate) fn render_badge_with_prefix(
    props: &BadgeProps,
    prefix_class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    let class_parts = [
        "inline-flex items-center justify-center gap-1 font-medium transition-all duration-150 border hover:brightness-95",
        shared::badge_variant_classes(props.variant),
        shared::badge_size_classes(props.size),
        if props.pill {
            "rounded-full"
        } else {
            "rounded-md"
        },
        prefix_class,
        props.class.as_str(),
    ];
    let attrs = &props.attributes;
    html! {
        span
            class=(shared::render_classes(&class_parts))
            aria-label=[shared::attr_or(attrs, "aria-label", &props.aria_label)]
            title=[shared::attr_value(attrs, "title")]
            id=[shared::attr_value(attrs, "id")]
            data-on:click=[shared::attr_value(attrs, "data-on:click")]
            data-on:change=[shared::attr_value(attrs, "data-on:change")]
            data-show=[shared::attr_value(attrs, "data-show")]
            data-text=[shared::attr_value(attrs, "data-text")]
            data-bind=[shared::attr_value(attrs, "data-bind")]
            data-class:active=[shared::attr_value(attrs, "data-class:active")]
        {
            (children)
            @if props.removable {
                button
                    type="button"
                    class="ml-1 inline-flex items-center justify-center hover:opacity-70 hover:scale-[1.2] transition-all duration-150 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-offset-1 rounded-full"
                    aria-label="Remove"
                    onclick=[shared::optional_attr(&props.on_remove)]
                {
                    svg class="h-3 w-3" fill="none" stroke="currentColor" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg" {
                        path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M6 18L18 6M6 6l12 12" {}
                    }
                }
            }
        }
    }
}

#[must_use]
/// Renders badge markup. Emits client-side event bindings for its controls.
pub fn Badge(props: &BadgeProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    render_badge_with_prefix(props, "", children)
}

/// Renders `BadgeWithIcon` with an optional prefix class before `props.class` without cloning props or attributes.
pub(crate) fn render_badge_with_icon_and_prefix(
    props: &BadgeProps,
    prefix_class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    let class_parts = [
        "inline-flex items-center justify-center gap-1 font-medium transition-all duration-150 border hover:brightness-95",
        shared::badge_variant_classes(props.variant),
        shared::badge_size_classes(props.size),
        if props.pill {
            "rounded-full"
        } else {
            "rounded-md"
        },
        prefix_class,
        props.class.as_str(),
    ];
    let attrs = &props.attributes;
    html! {
        span
            class=(shared::render_classes(&class_parts))
            aria-label=[shared::attr_or(attrs, "aria-label", &props.aria_label)]
            title=[shared::attr_value(attrs, "title")]
            id=[shared::attr_value(attrs, "id")]
            data-on:click=[shared::attr_value(attrs, "data-on:click")]
            data-show=[shared::attr_value(attrs, "data-show")]
            data-text=[shared::attr_value(attrs, "data-text")]
            data-bind=[shared::attr_value(attrs, "data-bind")]
        {
            span class="badge-icon" { (children) }
        }
    }
}

#[must_use]
/// Renders badge with icon markup. Emits client-side event bindings for its controls.
pub fn BadgeWithIcon(props: &BadgeProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    render_badge_with_icon_and_prefix(props, "", children)
}

#[must_use]
/// Renders badge group markup.
pub fn BadgeGroup(class: impl Into<String>, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children = children.borrow();
    let class = class.into();
    html! {
        div class=(shared::build_classes(&["flex flex-wrap gap-2", class.as_str()])) {
            (children)
        }
    }
}

#[must_use]
/// Renders dot badge markup.
pub fn DotBadge(variant: &'static str, class: impl Into<String>) -> Markup {
    let class = class.into();
    html! {
        span
            class=(shared::build_classes(&[
                "inline-block h-2 w-2 rounded-full",
                shared::badge_variant_classes(variant),
                class.as_str(),
            ]))
            role="status" {}
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    /// Supported variants exercised by the rendering contract checks.
    const VARIANTS: &[&str] = &[
        shared::VARIANT_DEFAULT,
        shared::VARIANT_PRIMARY,
        shared::VARIANT_SECONDARY,
        shared::VARIANT_DESTRUCTIVE,
        shared::VARIANT_SUCCESS,
        shared::VARIANT_WARNING,
        shared::VARIANT_INFO,
        shared::VARIANT_OUTLINE,
    ];
    /// Supported sizes exercised by the rendering contract checks.
    const SIZES: &[&str] = &[shared::SIZE_SM, shared::SIZE_MD, shared::SIZE_LG];

    #[test]
    /// Verifies default props match templ defaults.
    fn default_props_match_templ_defaults() {
        let props = BadgeProps::default();
        assert_eq!(props.variant, shared::VARIANT_DEFAULT);
        assert_eq!(props.size, shared::SIZE_MD);
        assert!(!props.pill);
        assert!(!props.removable);
    }

    #[test]
    /// Verifies build classes covers variants sizes and pill state.
    fn build_classes_covers_variants_sizes_and_pill_state() {
        for &variant in VARIANTS {
            for &size in SIZES {
                for pill in [false, true] {
                    let classes = BadgeProps::default()
                        .with_variant(variant)
                        .with_size(size)
                        .with_pill(pill)
                        .with_class("custom")
                        .build_classes();

                    assert!(classes.contains(shared::badge_variant_classes(variant)));
                    assert!(classes.contains(shared::badge_size_classes(size)));
                    assert!(classes.contains("custom"));
                    assert!(classes.contains(if pill { "rounded-full" } else { "rounded-md" }));
                }
            }
        }
    }

    #[test]
    /// Verifies build attributes and remove attributes cover custom aria and onclick.
    fn build_attributes_and_remove_attributes_cover_custom_aria_and_onclick() {
        let props = BadgeProps::default()
            .with_attribute("data-on:click", "$active = true")
            .with_aria_label("Status")
            .with_on_remove("$remove()");

        let attrs = props.build_attributes();
        let remove_attrs = props.get_remove_attributes();

        assert_eq!(
            attrs.get("data-on:click"),
            Some(&"$active = true".to_string())
        );
        assert_eq!(attrs.get("aria-label"), Some(&"Status".to_string()));
        assert_eq!(remove_attrs.get("onclick"), Some(&"$remove()".to_string()));
    }

    #[test]
    /// Verifies renders badge html for removable and non removable variations.
    fn renders_badge_html_for_removable_and_non_removable_variations() {
        for removable in [false, true] {
            let html = Badge(
                &BadgeProps::default()
                    .with_removable(removable)
                    .with_on_remove("$remove()")
                    .with_attribute("data-on:click", "$active = true"),
                html! { "New" },
            )
            .into_string();

            assert!(html.starts_with("<span "));
            assert!(html.contains(r#"data-on:click="$active = true""#));
            assert!(html.contains(">New"));
            assert_eq!(html.contains("<button "), removable);
            if removable {
                assert!(html.contains(r#"aria-label="Remove""#));
                assert!(html.contains(r#"onclick="$remove()""#));
                assert!(html.contains("M6 18L18 6M6 6l12 12"));
            }
        }
    }

    #[test]
    /// Verifies renders badge with icon group and dot badge html.
    fn renders_badge_with_icon_group_and_dot_badge_html() {
        let icon = BadgeWithIcon(&BadgeProps::default(), html! { "Icon" }).into_string();
        let group = BadgeGroup("custom", html! { "Items" }).into_string();

        assert!(icon.contains(r#"<span class="badge-icon">Icon</span>"#));
        assert_eq!(
            group,
            r#"<div class="flex flex-wrap gap-2 custom">Items</div>"#
        );

        for &variant in VARIANTS {
            let dot = DotBadge(variant, "extra").into_string();
            assert!(dot.contains(r#"role="status""#));
            assert!(dot.contains("inline-block h-2 w-2 rounded-full"));
            assert!(dot.contains(shared::badge_variant_classes(variant)));
            assert!(dot.contains("extra"));
        }
    }

    #[test]
    /// Verifies maud escapes rendered attribute values and children.
    fn maud_escapes_rendered_attribute_values_and_children() {
        let html = Badge(
            &BadgeProps::default()
                .with_attribute("data-on:click", "$x = \"<>&\"")
                .with_attribute("title", "\"Badge\" & more"),
            html! { "<Badge>" },
        )
        .into_string();

        assert!(html.contains(r#"data-on:click="$x = &quot;&lt;&gt;&amp;&quot;""#));
        assert!(html.contains(r#"title="&quot;Badge&quot; &amp; more""#));
        assert!(html.contains("&lt;Badge&gt;"));
    }
}
