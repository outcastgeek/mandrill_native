//! Gradienttext markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "gradienttext",
        name: "GradientText",
    },
    ComponentInfo {
        family: "unstyled",
        module: "gradienttext",
        name: "GradientHeading",
    },
    ComponentInfo {
        family: "unstyled",
        module: "gradienttext",
        name: "GradientSpan",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering gradient text markup.
pub struct GradientTextProps {
    /// Text used when rendering this component.
    pub text: String,
    /// Level used when rendering this component.
    pub level: &'static str,
    /// From used when rendering this component.
    pub from: String,
    /// To used when rendering this component.
    pub to: String,
    /// Via used when rendering this component.
    pub via: String,
    /// Direction used when rendering this component.
    pub direction: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for GradientTextProps {
    /// Creates the initial property values used by this component.
    fn default() -> Self {
        Self {
            text: String::new(),
            level: "span",
            from: "blue-600".to_string(),
            to: "purple-600".to_string(),
            via: String::new(),
            direction: "to-r".to_string(),
            class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl GradientTextProps {
    #[must_use]
    /// Sets `text` and returns the updated properties.
    pub fn with_text(mut self, text: impl Into<String>) -> Self {
        self.text = text.into();
        self
    }

    #[must_use]
    /// Computes as heading for the component's markup or client-side bindings.
    pub const fn as_heading(mut self, level: &'static str) -> Self {
        self.level = level;
        self
    }

    #[must_use]
    /// Sets `from`, `to` and returns the updated properties.
    pub fn with_colors(mut self, from: impl Into<String>, to: impl Into<String>) -> Self {
        self.from = from.into();
        self.to = to.into();
        self
    }

    #[must_use]
    /// Sets `via` and returns the updated properties.
    pub fn with_via(mut self, via: impl Into<String>) -> Self {
        self.via = via.into();
        self
    }

    #[must_use]
    /// Sets `direction` and returns the updated properties.
    pub fn with_direction(mut self, direction: impl Into<String>) -> Self {
        self.direction = direction.into();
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
    /// Computes classes from `direction`, `from`, `to`, `via`, `class`.
    pub fn build_classes(&self) -> String {
        let mut gradient_class = format!(
            "bg-gradient-{} from-{} to-{}",
            self.direction, self.from, self.to
        );
        if !self.via.is_empty() {
            gradient_class.push_str(" via-");
            gradient_class.push_str(&self.via);
        }

        shared::build_classes(&[
            "bg-clip-text text-transparent",
            gradient_class.as_str(),
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

/// Computes body for the component's markup or client-side bindings.
fn body(props: &GradientTextProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children = children.borrow();
    html! {
        @if !props.text.is_empty() {
            (&props.text)
        } @else {
            (children)
        }
    }
}

/// Formats gradient text classes directly into Maud's buffer without allocating.
#[derive(Clone, Copy)]
struct GradientTextClasses<'a> {
    /// Gradient direction token.
    direction: &'a str,
    /// Starting gradient color token.
    from: &'a str,
    /// Ending gradient color token.
    to: &'a str,
    /// Optional middle gradient stop token.
    via: &'a str,
    /// Additional trimmed caller classes.
    class: &'a str,
}

impl std::fmt::Display for GradientTextClasses<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "bg-clip-text text-transparent bg-gradient-{} from-{} to-{}",
            self.direction, self.from, self.to
        )?;
        if !self.via.is_empty() {
            write!(f, " via-{}", self.via)?;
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
/// Renders gradient text markup.
pub fn GradientText(props: &GradientTextProps, children: Markup) -> Markup {
    let attrs = &props.attributes;
    let class = maud::display(GradientTextClasses {
        direction: &props.direction,
        from: props.from.as_str(),
        to: props.to.as_str(),
        via: props.via.as_str(),
        class: props.class.as_str(),
    });
    match props.level {
        "h1" => {
            html! { h1 class=(class) id=[shared::attr_value(attrs, "id")] title=[shared::attr_value(attrs, "title")] data-testid=[shared::attr_value(attrs, "data-testid")] { (body(props, children)) } }
        }
        "h2" => {
            html! { h2 class=(class) id=[shared::attr_value(attrs, "id")] title=[shared::attr_value(attrs, "title")] data-testid=[shared::attr_value(attrs, "data-testid")] { (body(props, children)) } }
        }
        "h3" => {
            html! { h3 class=(class) id=[shared::attr_value(attrs, "id")] title=[shared::attr_value(attrs, "title")] data-testid=[shared::attr_value(attrs, "data-testid")] { (body(props, children)) } }
        }
        "h4" => {
            html! { h4 class=(class) id=[shared::attr_value(attrs, "id")] title=[shared::attr_value(attrs, "title")] data-testid=[shared::attr_value(attrs, "data-testid")] { (body(props, children)) } }
        }
        "h5" => {
            html! { h5 class=(class) id=[shared::attr_value(attrs, "id")] title=[shared::attr_value(attrs, "title")] data-testid=[shared::attr_value(attrs, "data-testid")] { (body(props, children)) } }
        }
        "h6" => {
            html! { h6 class=(class) id=[shared::attr_value(attrs, "id")] title=[shared::attr_value(attrs, "title")] data-testid=[shared::attr_value(attrs, "data-testid")] { (body(props, children)) } }
        }
        "p" => {
            html! { p class=(class) id=[shared::attr_value(attrs, "id")] title=[shared::attr_value(attrs, "title")] data-testid=[shared::attr_value(attrs, "data-testid")] { (body(props, children)) } }
        }
        _ => {
            html! { span class=(class) id=[shared::attr_value(attrs, "id")] title=[shared::attr_value(attrs, "title")] data-testid=[shared::attr_value(attrs, "data-testid")] { (body(props, children)) } }
        }
    }
}

#[must_use]
/// Renders gradient heading markup.
pub fn GradientHeading(
    level: &'static str,
    text: impl Into<String>,
    from: impl Into<String>,
    to: impl Into<String>,
) -> Markup {
    GradientText(
        &GradientTextProps::default()
            .as_heading(level)
            .with_text(text)
            .with_colors(from, to)
            .with_direction("to-r"),
        html! {},
    )
}

#[must_use]
/// Renders gradient span markup.
pub fn GradientSpan(
    text: impl Into<String>,
    from: impl Into<String>,
    to: impl Into<String>,
) -> Markup {
    GradientText(
        &GradientTextProps::default()
            .as_heading("span")
            .with_text(text)
            .with_colors(from, to)
            .with_direction("to-r"),
        html! {},
    )
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies default props match go defaults.
    fn default_props_match_go_defaults() {
        let props = GradientTextProps::default();
        assert_eq!(props.level, "span");
        assert_eq!(props.from, "blue-600");
        assert_eq!(props.to, "purple-600");
        assert_eq!(props.direction, "to-r");
    }

    #[test]
    /// Verifies helper methods build gradient classes and attrs.
    fn helper_methods_build_gradient_classes_and_attrs() {
        let props = GradientTextProps::default()
            .with_colors("red-500", "green-500")
            .with_via("yellow-500")
            .with_direction("to-br")
            .with_class("font-bold")
            .with_attribute("title", "Gradient");

        assert_eq!(
            props.build_classes(),
            "bg-clip-text text-transparent bg-gradient-to-br from-red-500 to-green-500 via-yellow-500 font-bold"
        );
        assert_eq!(
            props.build_attributes().get("title").map(String::as_str),
            Some("Gradient")
        );
    }

    #[test]
    /// Verifies gradient text renders all supported tags and escapes text or children.
    fn gradient_text_renders_all_supported_tags_and_escapes_text_or_children() {
        for level in ["h1", "h2", "h3", "h4", "h5", "h6", "p", "span", "bad"] {
            let html = GradientText(
                &GradientTextProps::default()
                    .as_heading(level)
                    .with_text("<Text>"),
                html! { "child" },
            )
            .into_string();
            let tag = if level == "bad" { "span" } else { level };
            assert!(html.starts_with(&format!("<{tag} ")));
            assert!(html.contains("&lt;Text&gt;"));
            assert!(!html.contains("child"));
            assert!(html.ends_with(&format!("</{tag}>")));
        }

        let child_html = GradientText(
            &GradientTextProps::default().with_attribute("data-testid", "gradient"),
            html! { "<Child>" },
        )
        .into_string();
        assert!(child_html.contains("data-testid=\"gradient\""));
        assert!(child_html.contains("&lt;Child&gt;"));
    }

    #[test]
    /// Verifies convenience components render expected levels and colors.
    fn convenience_components_render_expected_levels_and_colors() {
        let heading = GradientHeading("h2", "Title", "cyan-500", "emerald-500").into_string();
        assert!(heading.starts_with("<h2 "));
        assert!(heading.contains("from-cyan-500 to-emerald-500"));
        assert!(heading.contains(">Title</h2>"));

        let span = GradientSpan("Inline", "a", "b").into_string();
        assert!(span.starts_with("<span "));
        assert!(span.contains("from-a to-b"));
    }
}
