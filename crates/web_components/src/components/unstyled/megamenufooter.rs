//! Megamenufooter markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "megamenufooter",
        name: "MegaMenuFooter",
    },
    ComponentInfo {
        family: "unstyled",
        module: "megamenufooter",
        name: "SimpleMegaMenuFooter",
    },
];

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Value describing mega menu footer link in component rendering.
pub struct MegaMenuFooterLink {
    /// Text used when rendering this component.
    pub text: String,
    /// Navigation destination emitted on the rendered link.
    pub href: String,
}

impl MegaMenuFooterLink {
    #[must_use]
    /// Constructs this value from the supplied configuration.
    pub fn new(text: impl Into<String>, href: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            href: href.into(),
        }
    }
}

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Configuration for rendering mega menu footer markup.
pub struct MegaMenuFooterProps {
    /// Ordered links rendered by this component.
    pub links: Vec<MegaMenuFooterLink>,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for the link element.
    pub link_class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl MegaMenuFooterProps {
    #[must_use]
    /// Sets `links` and returns the updated properties.
    pub fn with_links(mut self, value: Vec<MegaMenuFooterLink>) -> Self {
        self.links = value;
        self
    }
    #[must_use]
    /// Computes add link for the component's markup or client-side bindings.
    pub fn add_link(mut self, text: impl Into<String>, href: impl Into<String>) -> Self {
        self.links.push(MegaMenuFooterLink::new(text, href));
        self
    }
    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, value: impl Into<String>) -> Self {
        self.class = value.into();
        self
    }
    #[must_use]
    /// Sets `link_class` and returns the updated properties.
    pub fn with_link_class(mut self, value: impl Into<String>) -> Self {
        self.link_class = value.into();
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
            "w-full px-4 py-3 flex items-center gap-6",
            self.class.as_str(),
        ])
    }
    #[must_use]
    /// Computes link classes from `link_class`.
    pub fn build_link_classes(&self) -> String {
        shared::build_classes(&[
            "text-sm font-medium transition-colors duration-150",
            self.link_class.as_str(),
        ])
    }
    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[must_use]
/// Renders mega menu footer markup.
pub fn MegaMenuFooter(props: &MegaMenuFooterProps) -> Markup {
    let attrs = &props.attributes;
    let link_class_parts = [
        "text-sm font-medium transition-colors duration-150",
        props.link_class.as_str(),
    ];
    let link_classes = shared::render_classes(&link_class_parts);
    html! {
        div
            class=(shared::render_classes(&[
                "w-full px-4 py-3 flex items-center gap-6",
                props.class.as_str(),
            ]))
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            @for link in &props.links {
                a href=(&link.href) class=(link_classes) {
                    (&link.text)
                }
            }
        }
    }
}

#[must_use]
/// Renders simple mega menu footer markup.
pub fn SimpleMegaMenuFooter(links: Vec<MegaMenuFooterLink>) -> Markup {
    MegaMenuFooter(&MegaMenuFooterProps::default().with_links(links))
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies helpers cover links builders classes and attributes.
    fn helpers_cover_links_builders_classes_and_attributes() {
        let link = MegaMenuFooterLink::new("Contact", "/contact");
        assert_eq!(link.text, "Contact");
        assert_eq!(link.href, "/contact");
        let props = MegaMenuFooterProps::default()
            .add_link("A", "/a")
            .with_links(vec![link.clone()])
            .with_class("footer")
            .with_link_class("link")
            .with_attribute("data-testid", "mega-footer");
        assert_eq!(props.links, vec![link]);
        assert_eq!(
            props.build_classes(),
            "w-full px-4 py-3 flex items-center gap-6 footer"
        );
        assert_eq!(
            props.build_link_classes(),
            "text-sm font-medium transition-colors duration-150 link"
        );
        assert_eq!(
            props
                .build_attributes()
                .get("data-testid")
                .map(String::as_str),
            Some("mega-footer")
        );
    }

    #[test]
    /// Verifies mega menu footer renders links and escapes content.
    fn mega_menu_footer_renders_links_and_escapes_content() {
        let rendered = MegaMenuFooter(
            &MegaMenuFooterProps::default()
                .with_class("border-t")
                .with_link_class("hover:text-primary")
                .with_attribute("id", "footer")
                .with_links(vec![
                    MegaMenuFooterLink::new("<Contact>", "/contact?x=<y>"),
                    MegaMenuFooterLink::new("Pricing", "/pricing"),
                ]),
        )
        .into_string();
        assert!(rendered.starts_with(
            "<div class=\"w-full px-4 py-3 flex items-center gap-6 border-t\" id=\"footer\">"
        ));
        assert!(rendered.contains("<a href=\"/contact?x=&lt;y&gt;\" class=\"text-sm font-medium transition-colors duration-150 hover:text-primary\">&lt;Contact&gt;</a>"));
        assert!(rendered.contains("<a href=\"/pricing\" class=\"text-sm font-medium transition-colors duration-150 hover:text-primary\">Pricing</a>"));
    }

    #[test]
    /// Verifies simple footer uses defaults and empty links render empty wrapper.
    fn simple_footer_uses_defaults_and_empty_links_render_empty_wrapper() {
        assert_eq!(
            SimpleMegaMenuFooter(vec![MegaMenuFooterLink::new("Docs", "/docs")]).into_string(),
            "<div class=\"w-full px-4 py-3 flex items-center gap-6\"><a href=\"/docs\" class=\"text-sm font-medium transition-colors duration-150\">Docs</a></div>",
        );
        assert_eq!(
            MegaMenuFooter(&MegaMenuFooterProps::default()).into_string(),
            "<div class=\"w-full px-4 py-3 flex items-center gap-6\"></div>",
        );
    }
}
