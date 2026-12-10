//! Container markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "container",
        name: "Container",
    },
    ComponentInfo {
        family: "unstyled",
        module: "container",
        name: "Section",
    },
    ComponentInfo {
        family: "unstyled",
        module: "container",
        name: "Article",
    },
    ComponentInfo {
        family: "unstyled",
        module: "container",
        name: "Main",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering container markup.
pub struct ContainerProps {
    /// CSS max width used to size the rendered element.
    pub max_width: &'static str,
    /// Padding used when rendering this component.
    pub padding: &'static str,
    /// Whether to enable centered for this component.
    pub centered: bool,
    /// Whether the container extends without its usual horizontal inset.
    pub full_bleed: bool,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for ContainerProps {
    /// Creates the initial property values with `centered = true`, `full_bleed = false`.
    fn default() -> Self {
        Self {
            max_width: "xl",
            padding: "md",
            centered: true,
            full_bleed: false,
            class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl ContainerProps {
    #[must_use]
    /// Sets `max_width` and returns the updated properties.
    pub const fn with_max_width(mut self, max_width: &'static str) -> Self {
        self.max_width = max_width;
        self
    }

    #[must_use]
    /// Sets `padding` and returns the updated properties.
    pub const fn with_padding(mut self, padding: &'static str) -> Self {
        self.padding = padding;
        self
    }

    #[must_use]
    /// Sets `centered` and returns the updated properties.
    pub const fn with_centered(mut self, centered: bool) -> Self {
        self.centered = centered;
        self
    }

    #[must_use]
    /// Sets `full_bleed` and returns the updated properties. Whether the container extends without its usual horizontal inset.
    pub const fn with_full_bleed(mut self, full_bleed: bool) -> Self {
        self.full_bleed = full_bleed;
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
    /// Computes classes from `full_bleed`, `max_width`, `padding`, `centered`, `class`.
    pub fn build_classes(&self) -> String {
        let max_width_class = if self.full_bleed {
            ""
        } else {
            match self.max_width {
                "sm" => "max-w-screen-sm",
                "md" => "max-w-screen-md",
                "lg" => "max-w-screen-lg",
                "2xl" => "max-w-screen-2xl",
                "full" => "max-w-full",
                _ => "max-w-screen-xl",
            }
        };
        let padding_class = match self.padding {
            "none" => "",
            "sm" => "px-4 py-2",
            "lg" => "px-8 py-4 sm:px-12 sm:py-6",
            _ => "px-6 py-3 sm:px-8 sm:py-4",
        };
        shared::build_classes(&[
            "w-full",
            max_width_class,
            padding_class,
            if self.centered { "mx-auto" } else { "" },
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

/// Computes the class fragments for a container element with an optional trailing class.
fn container_class_parts<'a>(props: &'a ContainerProps, extra_class: &'a str) -> [&'a str; 6] {
    let max_width_class = if props.full_bleed {
        ""
    } else {
        match props.max_width {
            "sm" => "max-w-screen-sm",
            "md" => "max-w-screen-md",
            "lg" => "max-w-screen-lg",
            "2xl" => "max-w-screen-2xl",
            "full" => "max-w-full",
            _ => "max-w-screen-xl",
        }
    };
    let padding_class = match props.padding {
        "none" => "",
        "sm" => "px-4 py-2",
        "lg" => "px-8 py-4 sm:px-12 sm:py-6",
        _ => "px-6 py-3 sm:px-8 sm:py-4",
    };
    [
        "w-full",
        max_width_class,
        padding_class,
        if props.centered { "mx-auto" } else { "" },
        props.class.as_str(),
        extra_class,
    ]
}

/// Render tag for the component's rendered output.
fn render_tag(
    tag: &str,
    props: &ContainerProps,
    extra_class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    let class_parts = container_class_parts(props, extra_class);
    let classes = shared::render_classes(&class_parts);
    let attrs = &props.attributes;

    match tag {
        "section" => html! {
            section
                class=(classes)
                id=[shared::attr_value(attrs, "id")]
                title=[shared::attr_value(attrs, "title")]
                role=[shared::attr_value(attrs, "role")]
                aria-label=[shared::attr_value(attrs, "aria-label")]
                data-on:click=[shared::attr_value(attrs, "data-on:click")]
                data-on:load=[shared::attr_value(attrs, "data-on:load")]
                data-show=[shared::attr_value(attrs, "data-show")]
                data-bind=[shared::attr_value(attrs, "data-bind")]
                data-signals=[shared::attr_value(attrs, "data-signals")]
                data-init=[shared::attr_value(attrs, "data-init")]
            {
                (children)
            }
        },
        "article" => html! {
            article
                class=(classes)
                id=[shared::attr_value(attrs, "id")]
                title=[shared::attr_value(attrs, "title")]
                role=[shared::attr_value(attrs, "role")]
                aria-label=[shared::attr_value(attrs, "aria-label")]
                data-on:click=[shared::attr_value(attrs, "data-on:click")]
                data-on:load=[shared::attr_value(attrs, "data-on:load")]
                data-show=[shared::attr_value(attrs, "data-show")]
                data-bind=[shared::attr_value(attrs, "data-bind")]
                data-signals=[shared::attr_value(attrs, "data-signals")]
                data-init=[shared::attr_value(attrs, "data-init")]
            {
                (children)
            }
        },
        "main" => html! {
            main
                class=(classes)
                id=[shared::attr_value(attrs, "id")]
                title=[shared::attr_value(attrs, "title")]
                role=[shared::attr_value(attrs, "role")]
                aria-label=[shared::attr_value(attrs, "aria-label")]
                data-on:click=[shared::attr_value(attrs, "data-on:click")]
                data-on:load=[shared::attr_value(attrs, "data-on:load")]
                data-show=[shared::attr_value(attrs, "data-show")]
                data-bind=[shared::attr_value(attrs, "data-bind")]
                data-signals=[shared::attr_value(attrs, "data-signals")]
                data-init=[shared::attr_value(attrs, "data-init")]
            {
                (children)
            }
        },
        _ => html! {
            div
                class=(classes)
                id=[shared::attr_value(attrs, "id")]
                title=[shared::attr_value(attrs, "title")]
                role=[shared::attr_value(attrs, "role")]
                aria-label=[shared::attr_value(attrs, "aria-label")]
                data-on:click=[shared::attr_value(attrs, "data-on:click")]
                data-on:load=[shared::attr_value(attrs, "data-on:load")]
                data-show=[shared::attr_value(attrs, "data-show")]
                data-bind=[shared::attr_value(attrs, "data-bind")]
                data-signals=[shared::attr_value(attrs, "data-signals")]
                data-init=[shared::attr_value(attrs, "data-init")]
            {
                (children)
            }
        },
    }
}

/// Renders container markup with an extra trailing class appended without cloning `props`.
pub(crate) fn render_container_with_extra_class(
    props: &ContainerProps,
    extra_class: &str,
    children: Markup,
) -> Markup {
    render_tag("div", props, extra_class, children)
}

/// Renders section markup with an extra trailing class appended without cloning `props`.
pub(crate) fn render_section_with_extra_class(
    props: &ContainerProps,
    extra_class: &str,
    children: Markup,
) -> Markup {
    render_tag("section", props, extra_class, children)
}

/// Renders article markup with an extra trailing class appended without cloning `props`.
pub(crate) fn render_article_with_extra_class(
    props: &ContainerProps,
    extra_class: &str,
    children: Markup,
) -> Markup {
    render_tag("article", props, extra_class, children)
}

/// Renders main markup with an extra trailing class appended without cloning `props`.
pub(crate) fn render_main_with_extra_class(
    props: &ContainerProps,
    extra_class: &str,
    children: Markup,
) -> Markup {
    render_tag("main", props, extra_class, children)
}

#[must_use]
/// Renders container markup.
pub fn Container(props: &ContainerProps, children: Markup) -> Markup {
    render_tag("div", props, "", children)
}

#[must_use]
/// Renders section markup.
pub fn Section(props: &ContainerProps, children: Markup) -> Markup {
    render_tag("section", props, "", children)
}

#[must_use]
/// Renders article markup.
pub fn Article(props: &ContainerProps, children: Markup) -> Markup {
    render_tag("article", props, "", children)
}

#[must_use]
/// Renders main markup.
pub fn Main(props: &ContainerProps, children: Markup) -> Markup {
    render_tag("main", props, "", children)
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    /// Supported widths exercised by the rendering contract checks.
    const WIDTHS: &[&str] = &["sm", "md", "lg", "xl", "2xl", "full", "unknown"];
    /// Supported paddings exercised by the rendering contract checks.
    const PADDINGS: &[&str] = &["none", "sm", "md", "lg", "unknown"];

    #[test]
    /// Verifies default props match templ defaults.
    fn default_props_match_templ_defaults() {
        let props = ContainerProps::default();
        assert_eq!(props.max_width, "xl");
        assert_eq!(props.padding, "md");
        assert!(props.centered);
        assert!(!props.full_bleed);
    }

    #[test]
    /// Verifies build classes covers width padding center and full bleed combinations.
    fn build_classes_covers_width_padding_center_and_full_bleed_combinations() {
        for &width in WIDTHS {
            for &padding in PADDINGS {
                for centered in [false, true] {
                    for full_bleed in [false, true] {
                        let props = ContainerProps::default()
                            .with_max_width(width)
                            .with_padding(padding)
                            .with_centered(centered)
                            .with_full_bleed(full_bleed)
                            .with_class("custom");
                        let classes = props.build_classes();

                        assert!(classes.contains("w-full"));
                        assert!(classes.contains("custom"));
                        assert_eq!(classes.contains("mx-auto"), centered);
                        assert_eq!(classes.contains("max-w-"), !full_bleed);
                        match padding {
                            "none" => assert!(!classes.contains("px-")),
                            "sm" => assert!(classes.contains("px-4 py-2")),
                            "lg" => assert!(classes.contains("px-8 py-4 sm:px-12 sm:py-6")),
                            _ => assert!(classes.contains("px-6 py-3 sm:px-8 sm:py-4")),
                        }
                    }
                }
            }
        }
    }

    #[test]
    /// Verifies build attributes returns custom attributes.
    fn build_attributes_returns_custom_attributes() {
        let attrs = ContainerProps::default()
            .with_attribute("data-on:click", "$x = true")
            .build_attributes();
        assert_eq!(attrs.get("data-on:click"), Some(&"$x = true".to_string()));
    }

    #[test]
    /// Verifies renders all semantic tags with actual attributes.
    fn renders_all_semantic_tags_with_actual_attributes() {
        let props = ContainerProps::default()
            .with_attribute("title", r#""Container" & more"#)
            .with_class("custom");

        let cases = [
            ("div", Container(&props, html! { "Body" }).into_string()),
            ("section", Section(&props, html! { "Body" }).into_string()),
            ("article", Article(&props, html! { "Body" }).into_string()),
            ("main", Main(&props, html! { "Body" }).into_string()),
        ];

        for (tag, rendered) in cases {
            assert!(rendered.starts_with(&format!("<{tag} ")));
            assert!(rendered.contains("custom"));
            assert!(rendered.contains(r#"title="&quot;Container&quot; &amp; more""#));
            assert!(rendered.ends_with(&format!("Body</{tag}>")));
        }
    }
}
