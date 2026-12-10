//! Companylogo markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "companylogo",
        name: "CompanyLogo",
    },
    ComponentInfo {
        family: "unstyled",
        module: "companylogo",
        name: "SimpleCompanyLogo",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering company logo markup.
pub struct CompanyLogoProps {
    /// Source URL used to load the logo.
    pub logo_url: String,
    /// Logo alt used when rendering this component.
    pub logo_alt: String,
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for CompanyLogoProps {
    /// Creates the initial property values with `size = shared::SIZE_MD`.
    fn default() -> Self {
        Self {
            logo_url: String::new(),
            logo_alt: String::new(),
            name: String::new(),
            size: shared::SIZE_MD,
            class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl CompanyLogoProps {
    #[must_use]
    /// Sets `logo_url`, `logo_alt` and returns the updated properties.
    pub fn with_logo(mut self, url: impl Into<String>, alt: impl Into<String>) -> Self {
        self.logo_url = url.into();
        self.logo_alt = alt.into();
        self
    }

    #[must_use]
    /// Sets `name` and returns the updated properties. Name used to identify this value in forms or component state.
    pub fn with_name(mut self, name: impl Into<String>) -> Self {
        self.name = name.into();
        self
    }

    #[must_use]
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, size: &'static str) -> Self {
        self.size = size;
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
    /// Computes classes from `size`, `class`.
    pub fn build_classes(&self) -> String {
        let size_class = match self.size {
            shared::SIZE_SM => "h-6",
            shared::SIZE_MD => "h-8",
            shared::SIZE_LG => "h-10",
            shared::SIZE_XL => "h-12",
            _ => "",
        };
        shared::build_classes(&["w-auto transition-opacity", size_class, self.class.as_str()])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[must_use]
/// Renders company logo markup.
pub fn CompanyLogo(props: &CompanyLogoProps) -> Markup {
    let attrs = &props.attributes;
    let size_class = match props.size {
        shared::SIZE_SM => "h-6",
        shared::SIZE_MD => "h-8",
        shared::SIZE_LG => "h-10",
        shared::SIZE_XL => "h-12",
        _ => "",
    };
    html! {
        @if !props.logo_url.is_empty() {
            img
                src=(&props.logo_url)
                alt=(&props.logo_alt)
                class=(shared::render_classes(&["w-auto transition-opacity", size_class, props.class.as_str()]))
                id=[shared::attr_value(attrs, "id")]
                title=[shared::attr_value(attrs, "title")]
                data-testid=[shared::attr_value(attrs, "data-testid")]
            {}
        } @else if !props.name.is_empty() {
            div class=(maud::display(format_args!("flex items-center justify-center font-semibold {}", props.class))) {
                (&props.name)
            }
        }
    }
}

#[must_use]
/// Renders simple company logo markup.
pub fn SimpleCompanyLogo(logo_url: impl Into<String>, alt: impl Into<String>) -> Markup {
    CompanyLogo(&CompanyLogoProps::default().with_logo(logo_url, alt))
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies default props match go defaults.
    fn default_props_match_go_defaults() {
        assert_eq!(CompanyLogoProps::default().size, shared::SIZE_MD);
    }

    #[test]
    /// Verifies helpers cover size classes attrs and builders.
    fn helpers_cover_size_classes_attrs_and_builders() {
        for (size, expected) in [
            (shared::SIZE_SM, "h-6"),
            (shared::SIZE_MD, "h-8"),
            (shared::SIZE_LG, "h-10"),
            (shared::SIZE_XL, "h-12"),
            (shared::SIZE_XS, ""),
        ] {
            assert!(
                CompanyLogoProps::default()
                    .with_size(size)
                    .build_classes()
                    .contains(expected)
            );
        }
        let props = CompanyLogoProps::default()
            .with_logo("/logo.png", "Logo")
            .with_name("Name")
            .with_class("extra")
            .with_attribute("title", "Company");
        assert!(props.build_classes().contains("extra"));
        assert_eq!(
            props.build_attributes().get("title").map(String::as_str),
            Some("Company")
        );
    }

    #[test]
    /// Verifies company logo renders image name fallback and empty state.
    fn company_logo_renders_image_name_fallback_and_empty_state() {
        let image = CompanyLogo(
            &CompanyLogoProps::default()
                .with_logo("/logo?<x>", "<Alt>")
                .with_attribute("data-testid", "logo"),
        )
        .into_string();
        assert!(image.starts_with("<img "));
        assert!(image.contains("src=\"/logo?&lt;x&gt;\""));
        assert!(image.contains("alt=\"&lt;Alt&gt;\""));
        assert!(image.contains("data-testid=\"logo\""));

        let name = CompanyLogo(
            &CompanyLogoProps::default()
                .with_name("<Name>")
                .with_class("extra"),
        )
        .into_string();
        assert_eq!(
            name,
            "<div class=\"flex items-center justify-center font-semibold extra\">&lt;Name&gt;</div>"
        );

        assert_eq!(CompanyLogo(&CompanyLogoProps::default()).into_string(), "");
        assert!(
            SimpleCompanyLogo("/a.png", "A")
                .into_string()
                .contains("src=\"/a.png\"")
        );
    }
}
