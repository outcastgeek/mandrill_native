//! Aspectratio markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[ComponentInfo {
    family: "unstyled",
    module: "aspectratio",
    name: "AspectRatio",
}];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering aspect ratio markup.
pub struct AspectRatioProps {
    /// Ratio used when rendering this component.
    pub ratio: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for AspectRatioProps {
    /// Creates the initial property values with `ratio = shared::ASPECT_RATIO_16X9.to_string()`.
    fn default() -> Self {
        Self {
            ratio: shared::ASPECT_RATIO_16X9.to_string(),
            class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl AspectRatioProps {
    #[must_use]
    /// Sets `ratio` and returns the updated properties.
    pub fn with_ratio(mut self, ratio: impl Into<String>) -> Self {
        self.ratio = ratio.into();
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
    /// Computes ratio class from `ratio`.
    pub fn ratio_class(&self) -> String {
        match self.ratio.as_str() {
            shared::ASPECT_RATIO_16X9 => "aspect-video".to_string(),
            shared::ASPECT_RATIO_4X3 => "aspect-[4/3]".to_string(),
            shared::ASPECT_RATIO_1X1 => "aspect-square".to_string(),
            shared::ASPECT_RATIO_9X16 => "aspect-[9/16]".to_string(),
            _ => format!("aspect-[{}]", self.ratio),
        }
    }

    #[must_use]
    /// Computes classes from `ratio_class`, `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "relative w-full",
            self.ratio_class().as_str(),
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

/// Formats aspect-ratio container classes directly without allocating.
struct AspectRatioClasses<'a> {
    /// Configured ratio string.
    ratio: &'a str,
    /// Additional caller class string.
    class: &'a str,
}

impl std::fmt::Display for AspectRatioClasses<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("relative w-full ")?;
        match self.ratio {
            shared::ASPECT_RATIO_16X9 => f.write_str("aspect-video")?,
            shared::ASPECT_RATIO_4X3 => f.write_str("aspect-[4/3]")?,
            shared::ASPECT_RATIO_1X1 => f.write_str("aspect-square")?,
            shared::ASPECT_RATIO_9X16 => f.write_str("aspect-[9/16]")?,
            custom => write!(f, "aspect-[{custom}]")?,
        }
        let extra = self.class.trim();
        if !extra.is_empty() {
            f.write_str(" ")?;
            f.write_str(extra)?;
        }
        Ok(())
    }
}

#[must_use]
/// Renders aspect ratio markup.
pub fn AspectRatio(props: &AspectRatioProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children = children.borrow();
    let attrs = &props.attributes;
    html! {
        div
            class=(maud::display(AspectRatioClasses {
                ratio: props.ratio.as_str(),
                class: props.class.as_str(),
            }))
            id=[shared::attr_value(attrs, "id")]
            title=[shared::attr_value(attrs, "title")]
            data-show=[shared::attr_value(attrs, "data-show")]
        {
            (children)
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    /// Supported ratios exercised by the rendering contract checks.
    const RATIOS: &[(&str, &str)] = &[
        (shared::ASPECT_RATIO_16X9, "aspect-video"),
        (shared::ASPECT_RATIO_4X3, "aspect-[4/3]"),
        (shared::ASPECT_RATIO_1X1, "aspect-square"),
        (shared::ASPECT_RATIO_9X16, "aspect-[9/16]"),
        ("3/2", "aspect-[3/2]"),
    ];

    #[test]
    /// Verifies default props match go defaults.
    fn default_props_match_go_defaults() {
        let props = AspectRatioProps::default();
        assert_eq!(props.ratio, shared::ASPECT_RATIO_16X9);
        assert!(props.class.is_empty());
        assert!(props.attributes.is_empty());
    }

    #[test]
    /// Verifies helper methods cover all ratio classes and attributes.
    fn helper_methods_cover_all_ratio_classes_and_attributes() {
        for &(ratio, expected) in RATIOS {
            let props = AspectRatioProps::default()
                .with_ratio(ratio)
                .with_class("custom")
                .with_attribute("data-show", "$ready");
            assert_eq!(props.ratio_class(), expected);
            assert!(props.build_classes().contains("relative w-full"));
            assert!(props.build_classes().contains(expected));
            assert!(props.build_classes().contains("custom"));
            assert_eq!(
                props.build_attributes().get("data-show"),
                Some(&"$ready".to_string())
            );
        }
    }

    #[test]
    /// Verifies renders actual html with escaped attributes and children.
    fn renders_actual_html_with_escaped_attributes_and_children() {
        let html = AspectRatio(
            &AspectRatioProps::default()
                .with_ratio("4/3")
                .with_attribute("title", "\"Media\" & more"),
            html! { "<Media>" },
        )
        .into_string();

        assert!(html.starts_with(r#"<div class="relative w-full aspect-[4/3]""#));
        assert!(html.contains(r#"title="&quot;Media&quot; &amp; more""#));
        assert!(html.ends_with(">&lt;Media&gt;</div>"));
    }
}
