//! Statcard markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;
use std::fmt::Write as _;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "statcard",
        name: "StatCard",
    },
    ComponentInfo {
        family: "unstyled",
        module: "statcard",
        name: "SimpleStatCard",
    },
];

#[derive(Clone, Debug)]
/// Configuration for rendering stat card markup.
pub struct StatCardProps {
    /// Current value used to render the component.
    pub value: String,
    /// Visible label displayed alongside the component's value or control.
    pub label: String,
    /// Gradient from used when rendering this component.
    pub gradient_from: String,
    /// Gradient to used when rendering this component.
    pub gradient_to: String,
    /// Via used when rendering this component.
    pub via: String,
    /// Optional icon; `None` leaves this content or override unset.
    pub icon: Option<Markup>,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for the value element.
    pub value_class: String,
    /// Additional CSS classes for the label element.
    pub label_class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for StatCardProps {
    /// Creates the initial property values used by this component.
    fn default() -> Self {
        Self {
            value: String::new(),
            label: String::new(),
            gradient_from: "blue-600".to_string(),
            gradient_to: "purple-600".to_string(),
            via: String::new(),
            icon: None,
            class: String::new(),
            value_class: String::new(),
            label_class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl StatCardProps {
    #[must_use]
    /// Sets `value` and returns the updated properties. Current value used to render the component.
    pub fn with_value(mut self, value: impl Into<String>) -> Self {
        self.value = value.into();
        self
    }

    #[must_use]
    /// Sets `label` and returns the updated properties. Visible label displayed alongside the component's value or control.
    pub fn with_label(mut self, value: impl Into<String>) -> Self {
        self.label = value.into();
        self
    }

    #[must_use]
    /// Sets `gradient_from`, `gradient_to` and returns the updated properties.
    pub fn with_gradient(mut self, from: impl Into<String>, to: impl Into<String>) -> Self {
        self.gradient_from = from.into();
        self.gradient_to = to.into();
        self
    }

    #[must_use]
    /// Sets `via` and returns the updated properties.
    pub fn with_via(mut self, value: impl Into<String>) -> Self {
        self.via = value.into();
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
    /// Sets `value_class` and returns the updated properties.
    pub fn with_value_class(mut self, value: impl Into<String>) -> Self {
        self.value_class = value.into();
        self
    }

    #[must_use]
    /// Sets `label_class` and returns the updated properties.
    pub fn with_label_class(mut self, value: impl Into<String>) -> Self {
        self.label_class = value.into();
        self
    }

    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }

    #[must_use]
    /// Computes value classes from `gradient_from`, `gradient_to`, `via`, `value_class`.
    pub fn build_value_classes(&self) -> String {
        let mut gradient_class = format!(
            "bg-gradient-to-r from-{} to-{}",
            self.gradient_from, self.gradient_to
        );
        if !self.via.is_empty() {
            let _ = write!(gradient_class, " via-{}", self.via);
        }
        shared::build_classes(&[
            "text-4xl md:text-5xl font-bold bg-clip-text text-transparent",
            gradient_class.as_str(),
            self.value_class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

/// Formats stat-card value gradient classes directly without allocating.
struct StatCardValueClasses<'a> {
    /// Starting gradient color token.
    gradient_from: &'a str,
    /// Ending gradient color token.
    gradient_to: &'a str,
    /// Optional middle gradient stop token.
    via: &'a str,
    /// Optional extra value classes.
    value_class: &'a str,
}

impl std::fmt::Display for StatCardValueClasses<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "text-4xl md:text-5xl font-bold bg-clip-text text-transparent bg-gradient-to-r from-{} to-{}",
            self.gradient_from, self.gradient_to
        )?;
        if !self.via.is_empty() {
            write!(f, " via-{}", self.via)?;
        }
        let extra = self.value_class.trim();
        if !extra.is_empty() {
            f.write_str(" ")?;
            f.write_str(extra)?;
        }
        Ok(())
    }
}

#[must_use]
/// Renders stat card markup with an explicit outer class override.
pub(crate) fn render_stat_card_with_class(props: &StatCardProps, class: &str) -> Markup {
    let attrs = &props.attributes;
    html! {
        div
            class=(maud::display(format_args!("stat-card text-center {class}")))
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            @if let Some(icon) = &props.icon {
                div class="stat-icon mb-2 flex justify-center" {
                    (icon)
                }
            }
            div class=(maud::display(StatCardValueClasses {
                gradient_from: props.gradient_from.as_str(),
                gradient_to: props.gradient_to.as_str(),
                via: props.via.as_str(),
                value_class: props.value_class.as_str(),
            })) {
                (&props.value)
            }
            div class=(maud::display(format_args!("text-sm font-medium mt-2 {}", props.label_class))) {
                (&props.label)
            }
        }
    }
}

#[must_use]
/// Renders stat card markup.
pub fn StatCard(props: &StatCardProps) -> Markup {
    render_stat_card_with_class(props, props.class.as_str())
}

#[must_use]
/// Renders simple stat card markup.
pub fn SimpleStatCard(value: &str, label: &str) -> Markup {
    StatCard(&StatCardProps::default().with_value(value).with_label(label))
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies helpers cover defaults gradients via classes and attrs.
    fn helpers_cover_defaults_gradients_via_classes_and_attrs() {
        let props = StatCardProps::default();
        assert_eq!(props.gradient_from, "blue-600");
        assert_eq!(props.gradient_to, "purple-600");
        assert_eq!(
            props.build_value_classes(),
            "text-4xl md:text-5xl font-bold bg-clip-text text-transparent bg-gradient-to-r from-blue-600 to-purple-600"
        );
        assert_eq!(
            StatCardProps::default()
                .with_gradient("success", "info")
                .with_via("warning")
                .with_value_class("tracking-tight")
                .build_value_classes(),
            "text-4xl md:text-5xl font-bold bg-clip-text text-transparent bg-gradient-to-r from-success to-info via-warning tracking-tight"
        );
        let attrs = StatCardProps::default()
            .with_attribute("id", "users")
            .with_attribute("data-testid", "stat")
            .build_attributes();
        assert_eq!(attrs.get("id").map(String::as_str), Some("users"));
        assert_eq!(attrs.get("data-testid").map(String::as_str), Some("stat"));
    }

    #[test]
    /// Verifies stat card renders icon value label attrs and escapes text.
    fn stat_card_renders_icon_value_label_attrs_and_escapes_text() {
        let html = StatCard(
            &StatCardProps::default()
                .with_value("<10M+>")
                .with_label("<Conversations>")
                .with_icon(html! { svg data-testid="icon" {} })
                .with_class("p-4")
                .with_value_class("leading-none")
                .with_label_class("text-muted-foreground")
                .with_attribute("id", "conversations")
                .with_attribute("data-testid", "stat-card"),
        )
        .into_string();
        assert!(html.starts_with("<div class=\"stat-card text-center p-4\""));
        assert!(html.contains("id=\"conversations\""));
        assert!(html.contains("data-testid=\"stat-card\""));
        assert!(html.contains("<div class=\"stat-icon mb-2 flex justify-center\"><svg data-testid=\"icon\"></svg></div>"));
        assert!(html.contains("class=\"text-4xl md:text-5xl font-bold bg-clip-text text-transparent bg-gradient-to-r from-blue-600 to-purple-600 leading-none\""));
        assert!(html.contains(">&lt;10M+&gt;</div>"));
        assert!(html.contains("<div class=\"text-sm font-medium mt-2 text-muted-foreground\">&lt;Conversations&gt;</div>"));
    }

    #[test]
    /// Verifies simple stat card renders minimal configuration without icon.
    fn simple_stat_card_renders_minimal_configuration_without_icon() {
        let html = SimpleStatCard("95%", "Accuracy").into_string();
        assert!(html.starts_with("<div class=\"stat-card text-center \""));
        assert!(!html.contains("stat-icon"));
        assert!(html.contains(">95%</div>"));
        assert!(html.contains(">Accuracy</div>"));
        assert!(html.contains("from-blue-600 to-purple-600"));
    }
}
