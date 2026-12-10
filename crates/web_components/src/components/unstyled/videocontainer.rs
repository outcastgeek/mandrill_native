//! Videocontainer markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "videocontainer",
        name: "VideoContainer",
    },
    ComponentInfo {
        family: "unstyled",
        module: "videocontainer",
        name: "SimpleVideoContainer",
    },
    ComponentInfo {
        family: "unstyled",
        module: "videocontainer",
        name: "SquareVideoContainer",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering video container markup.
pub struct VideoContainerProps {
    /// Aspect ratio used when rendering this component.
    pub aspect_ratio: String,
    /// Container style used when rendering this component.
    pub container_style: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for the container element.
    pub container_class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for VideoContainerProps {
    /// Creates the initial property values used by this component.
    fn default() -> Self {
        Self {
            aspect_ratio: "16/9".to_string(),
            container_style: "rounded".to_string(),
            class: String::new(),
            container_class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl VideoContainerProps {
    #[must_use]
    /// Sets `aspect_ratio` and returns the updated properties.
    pub fn with_aspect_ratio(mut self, value: impl Into<String>) -> Self {
        self.aspect_ratio = value.into();
        self
    }
    #[must_use]
    /// Sets `container_style` and returns the updated properties.
    pub fn with_container_style(mut self, value: impl Into<String>) -> Self {
        self.container_style = value.into();
        self
    }
    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, value: impl Into<String>) -> Self {
        self.class = value.into();
        self
    }
    #[must_use]
    /// Sets `container_class` and returns the updated properties.
    pub fn with_container_class(mut self, value: impl Into<String>) -> Self {
        self.container_class = value.into();
        self
    }
    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }
    #[must_use]
    /// Computes container classes from `container_style`, `aspect_ratio`, `container_class`, `class`.
    pub fn build_container_classes(&self) -> String {
        let style = match self.container_style.as_str() {
            "flat" => "",
            "elevated" => "shadow-lg",
            _ => "rounded-2xl",
        };
        let aspect = match self.aspect_ratio.as_str() {
            "4/3" => "aspect-4/3",
            "1/1" => "aspect-square",
            _ => "aspect-video",
        };
        shared::build_classes(&[
            "video-container relative overflow-hidden",
            style,
            aspect,
            self.container_class.as_str(),
            self.class.as_str(),
        ])
    }
    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[must_use]
/// Renders video container markup.
pub fn VideoContainer(
    props: &VideoContainerProps,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    let style = match props.container_style.as_str() {
        "flat" => "",
        "elevated" => "shadow-lg",
        _ => "rounded-2xl",
    };
    let aspect = match props.aspect_ratio.as_str() {
        "4/3" => "aspect-4/3",
        "1/1" => "aspect-square",
        _ => "aspect-video",
    };
    html! {
        div
            class=(shared::render_classes(&[
                "video-container relative overflow-hidden",
                style,
                aspect,
                props.container_class.as_str(),
                props.class.as_str(),
            ]))
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (children)
        }
    }
}

#[must_use]
/// Renders simple video container markup.
pub fn SimpleVideoContainer(children: Markup) -> Markup {
    VideoContainer(&VideoContainerProps::default(), children)
}

#[must_use]
/// Renders square video container markup.
pub fn SquareVideoContainer(children: Markup) -> Markup {
    VideoContainer(
        &VideoContainerProps::default().with_aspect_ratio("1/1"),
        children,
    )
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies helpers cover defaults styles aspect ratios classes and attrs.
    fn helpers_cover_defaults_styles_aspect_ratios_classes_and_attrs() {
        let props = VideoContainerProps::default();
        assert_eq!(props.aspect_ratio, "16/9");
        assert_eq!(props.container_style, "rounded");
        assert_eq!(
            props.build_container_classes(),
            "video-container relative overflow-hidden rounded-2xl aspect-video"
        );
        assert_eq!(
            VideoContainerProps::default()
                .with_container_style("flat")
                .build_container_classes(),
            "video-container relative overflow-hidden aspect-video"
        );
        assert_eq!(
            VideoContainerProps::default()
                .with_container_style("elevated")
                .build_container_classes(),
            "video-container relative overflow-hidden shadow-lg aspect-video"
        );
        assert!(
            VideoContainerProps::default()
                .with_aspect_ratio("4/3")
                .build_container_classes()
                .contains("aspect-4/3")
        );
        assert!(
            VideoContainerProps::default()
                .with_aspect_ratio("1/1")
                .build_container_classes()
                .contains("aspect-square")
        );
        assert!(
            VideoContainerProps::default()
                .with_aspect_ratio("bad")
                .build_container_classes()
                .contains("aspect-video")
        );
        let attrs = VideoContainerProps::default()
            .with_container_class("inner")
            .with_class("outer")
            .with_attribute("data-testid", "video")
            .build_attributes();
        assert_eq!(attrs.get("data-testid").map(String::as_str), Some("video"));
        assert_eq!(
            VideoContainerProps::default()
                .with_container_class("inner")
                .with_class("outer")
                .build_container_classes(),
            "video-container relative overflow-hidden rounded-2xl aspect-video inner outer",
        );
    }

    #[test]
    /// Verifies renders container and convenience variants.
    fn renders_container_and_convenience_variants() {
        let rendered = VideoContainer(
            &VideoContainerProps::default().with_attribute("id", "video"),
            html! { "<video>" },
        )
        .into_string();
        assert_eq!(
            rendered,
            "<div class=\"video-container relative overflow-hidden rounded-2xl aspect-video\" id=\"video\">&lt;video&gt;</div>"
        );
        assert!(
            SimpleVideoContainer(html! { "Body" })
                .into_string()
                .contains("aspect-video")
        );
        assert!(
            SquareVideoContainer(html! { "Body" })
                .into_string()
                .contains("aspect-square")
        );
    }
}
