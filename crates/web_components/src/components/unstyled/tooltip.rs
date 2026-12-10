//! Tooltip markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "tooltip",
        name: "Tooltip",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tooltip",
        name: "TooltipTrigger",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tooltip",
        name: "TooltipContent",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tooltip",
        name: "SimpleTooltip",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tooltip",
        name: "TooltipWithTrigger",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tooltip",
        name: "TopTooltip",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tooltip",
        name: "RightTooltip",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tooltip",
        name: "BottomTooltip",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tooltip",
        name: "LeftTooltip",
    },
];

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Configuration for rendering tooltip markup.
pub struct TooltipProps {
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl TooltipProps {
    #[must_use]
    /// Sets `id` and returns the updated properties. DOM identifier used to associate this element with labels and controls.
    pub fn with_id(mut self, value: impl Into<String>) -> Self {
        self.id = value.into();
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
    /// Computes classes from `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&["relative inline-flex", self.class.as_str()])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.id.is_empty() {
            attrs.insert("id".to_string(), self.id.clone());
        }
        attrs
    }
}

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Configuration for rendering tooltip trigger markup.
pub struct TooltipTriggerProps {
    /// DOM identifier for the tooltip element or controlled region.
    pub tooltip_id: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// IDs of elements that provide an accessible description.
    pub aria_described_by: String,
}

impl TooltipTriggerProps {
    #[must_use]
    /// Sets `tooltip_id` and returns the updated properties.
    pub fn with_tooltip_id(mut self, value: impl Into<String>) -> Self {
        self.tooltip_id = value.into();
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
    /// Computes classes from `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&["cursor-help", self.class.as_str()])
    }

    #[must_use]
    /// Builds trigger attributes from component configuration and supplied attribute values.
    pub fn build_trigger_attributes(&self) -> BTreeMap<String, String> {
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
        if !self.tooltip_id.is_empty() {
            attrs.insert("data-tooltip-trigger".to_string(), self.tooltip_id.clone());
            attrs.insert("aria-describedby".to_string(), self.tooltip_id.clone());
        }
        attrs
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering tooltip content markup.
pub struct TooltipContentProps {
    /// DOM identifier for the tooltip element or controlled region.
    pub tooltip_id: String,
    /// Content displayed inside the component.
    pub content: String,
    /// Placement token used to position the component.
    pub position: &'static str,
    /// Delay used when rendering this component.
    pub delay: i32,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Semantic role used by the component.
    pub role: String,
}

impl Default for TooltipContentProps {
    /// Creates the initial property values with `position = shared::POSITION_TOP`.
    fn default() -> Self {
        Self {
            tooltip_id: String::new(),
            content: String::new(),
            position: shared::POSITION_TOP,
            delay: 200,
            class: String::new(),
            attributes: BTreeMap::new(),
            role: "tooltip".to_string(),
        }
    }
}

impl TooltipContentProps {
    #[must_use]
    /// Sets `tooltip_id` and returns the updated properties.
    pub fn with_tooltip_id(mut self, value: impl Into<String>) -> Self {
        self.tooltip_id = value.into();
        self
    }

    #[must_use]
    /// Sets `content` and returns the updated properties. Content displayed inside the component.
    pub fn with_content(mut self, value: impl Into<String>) -> Self {
        self.content = value.into();
        self
    }

    #[must_use]
    /// Sets `position` and returns the updated properties. Placement token used to position the component.
    pub const fn with_position(mut self, value: &'static str) -> Self {
        self.position = value;
        self
    }

    #[must_use]
    /// Sets `delay` and returns the updated properties.
    pub const fn with_delay(mut self, value: i32) -> Self {
        self.delay = value;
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
    /// Sets `role` and returns the updated properties. Semantic role used by the component.
    pub fn with_role(mut self, value: impl Into<String>) -> Self {
        self.role = value.into();
        self
    }

    #[must_use]
    /// Computes classes from `position`, `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "absolute z-50 hidden px-3 py-2 text-sm text-popover-foreground bg-popover rounded-md shadow-sm whitespace-nowrap pointer-events-none",
            shared::tooltip_position_classes(self.position),
            shared::tooltip_animation_classes(self.position),
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds content attributes from component configuration and supplied attribute values.
    pub fn build_content_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.tooltip_id.is_empty() {
            attrs.insert("id".to_string(), self.tooltip_id.clone());
        }
        if !self.role.is_empty() {
            attrs.insert("role".to_string(), self.role.clone());
        }
        attrs.insert("data-tooltip-content".to_string(), self.tooltip_id.clone());
        if !self.position.is_empty() {
            attrs.insert(
                "data-tooltip-position".to_string(),
                self.position.to_string(),
            );
        }
        if self.delay > 0 {
            attrs.insert("data-tooltip-delay".to_string(), self.delay.to_string());
        }
        attrs
    }
}

/// Renders either a numeric tooltip delay or a borrowed fallback attribute value without allocating.
enum TooltipDelayAttr<'a> {
    /// Positive millisecond delay.
    Int(i32),
    /// Borrowed custom attribute value.
    Str(&'a str),
}

impl maud::Render for TooltipDelayAttr<'_> {
    fn render_to(&self, output: &mut String) {
        match *self {
            Self::Int(value) => value.render_to(output),
            Self::Str(value) => value.render_to(output),
        }
    }
}

#[must_use]
/// Renders tooltip markup.
pub fn Tooltip(props: &TooltipProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    html! {
        div
            class=(shared::render_classes(&["relative inline-flex", props.class.as_str()]))
            id=[shared::attr_or(attrs, "id", &props.id)]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (children)
        }
    }
}

#[must_use]
/// Renders tooltip trigger markup.
pub fn TooltipTrigger(
    props: &TooltipTriggerProps,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    let aria_describedby = if props.tooltip_id.is_empty() {
        shared::attr_or(attrs, "aria-describedby", &props.aria_described_by)
    } else {
        Some(props.tooltip_id.as_str())
    };
    html! {
        div
            class=(shared::render_classes(&["cursor-help", props.class.as_str()]))
            aria-label=[shared::attr_or(attrs, "aria-label", &props.aria_label)]
            aria-describedby=[aria_describedby]
            data-tooltip-trigger=[shared::attr_or(attrs, "data-tooltip-trigger", &props.tooltip_id)]
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (children)
        }
    }
}

#[must_use]
/// Renders tooltip content markup with optional extra classes appended.
pub(crate) fn render_tooltip_content_with_extra_class(
    props: &TooltipContentProps,
    children: impl std::borrow::Borrow<Markup>,
    extra_class: &str,
) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    let delay = if props.delay > 0 {
        Some(TooltipDelayAttr::Int(props.delay))
    } else {
        shared::attr_value(attrs, "data-tooltip-delay").map(TooltipDelayAttr::Str)
    };
    html! {
        div
            class=(shared::render_classes(&[
                "absolute z-50 hidden px-3 py-2 text-sm text-popover-foreground bg-popover rounded-md shadow-sm whitespace-nowrap pointer-events-none",
                shared::tooltip_position_classes(props.position),
                shared::tooltip_animation_classes(props.position),
                props.class.as_str(),
                extra_class,
            ]))
            id=[shared::attr_or(attrs, "id", &props.tooltip_id)]
            role=[shared::attr_or(attrs, "role", &props.role)]
            data-tooltip-content=[shared::optional_attr(&props.tooltip_id)]
            data-tooltip-position=[shared::attr_or(attrs, "data-tooltip-position", props.position)]
            data-tooltip-delay=[delay]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            @if props.content.is_empty() {
                (children)
            } @else {
                (&props.content)
            }
        }
    }
}

#[must_use]
/// Renders tooltip content markup.
pub fn TooltipContent(
    props: &TooltipContentProps,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    render_tooltip_content_with_extra_class(props, children, "")
}

#[must_use]
/// Renders simple tooltip markup.
pub fn SimpleTooltip(
    tooltip_id: &str,
    content: &str,
    position: &'static str,
    delay: i32,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children: &Markup = children.borrow();
    Tooltip(
        &TooltipProps::default().with_id(tooltip_id),
        html! {
            (children)
            (TooltipContent(
                &TooltipContentProps::default()
                    .with_tooltip_id(tooltip_id)
                    .with_content(content)
                    .with_position(position)
                    .with_delay(delay)
                    .with_role("tooltip"),
                html! {},
            ))
        },
    )
}

#[must_use]
/// Renders tooltip with trigger markup.
pub fn TooltipWithTrigger(
    tooltip_id: &str,
    content: &str,
    position: &'static str,
    delay: i32,
    children: Markup,
) -> Markup {
    Tooltip(
        &TooltipProps::default().with_id(tooltip_id),
        html! {
            (TooltipTrigger(
                &TooltipTriggerProps::default()
                    .with_tooltip_id(tooltip_id)
                    .with_aria_described_by(tooltip_id),
                children,
            ))
            (TooltipContent(
                &TooltipContentProps::default()
                    .with_tooltip_id(tooltip_id)
                    .with_content(content)
                    .with_position(position)
                    .with_delay(delay)
                    .with_role("tooltip"),
                html! {},
            ))
        },
    )
}

#[must_use]
/// Renders top tooltip markup.
pub fn TopTooltip(tooltip_id: &str, content: &str, children: Markup) -> Markup {
    SimpleTooltip(tooltip_id, content, shared::POSITION_TOP, 200, children)
}

#[must_use]
/// Renders right tooltip markup.
pub fn RightTooltip(tooltip_id: &str, content: &str, children: Markup) -> Markup {
    SimpleTooltip(tooltip_id, content, shared::POSITION_RIGHT, 200, children)
}

#[must_use]
/// Renders bottom tooltip markup.
pub fn BottomTooltip(tooltip_id: &str, content: &str, children: Markup) -> Markup {
    SimpleTooltip(tooltip_id, content, shared::POSITION_BOTTOM, 200, children)
}

#[must_use]
/// Renders left tooltip markup.
pub fn LeftTooltip(tooltip_id: &str, content: &str, children: Markup) -> Markup {
    SimpleTooltip(tooltip_id, content, shared::POSITION_LEFT, 200, children)
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies helpers build classes and attributes for all parts.
    fn helpers_build_classes_and_attributes_for_all_parts() {
        assert_eq!(
            TooltipProps::default().build_classes(),
            "relative inline-flex"
        );
        assert_eq!(
            TooltipProps::default().with_class("group").build_classes(),
            "relative inline-flex group"
        );
        let wrapper_attrs = TooltipProps::default()
            .with_id("tip")
            .with_attribute("data-testid", "wrapper")
            .build_attributes();
        assert_eq!(wrapper_attrs.get("id").map(String::as_str), Some("tip"));
        assert_eq!(
            wrapper_attrs.get("data-testid").map(String::as_str),
            Some("wrapper")
        );

        assert_eq!(
            TooltipTriggerProps::default().build_classes(),
            "cursor-help"
        );
        let trigger_attrs = TooltipTriggerProps::default()
            .with_tooltip_id("tip")
            .with_aria_label("More info")
            .with_aria_described_by("caller")
            .with_attribute("id", "trigger")
            .build_trigger_attributes();
        assert_eq!(
            trigger_attrs.get("aria-label").map(String::as_str),
            Some("More info")
        );
        assert_eq!(
            trigger_attrs.get("aria-describedby").map(String::as_str),
            Some("tip")
        );
        assert_eq!(
            trigger_attrs
                .get("data-tooltip-trigger")
                .map(String::as_str),
            Some("tip")
        );
        assert_eq!(trigger_attrs.get("id").map(String::as_str), Some("trigger"));
    }

    #[test]
    /// Verifies content helpers cover defaults positions delay and role.
    fn content_helpers_cover_defaults_positions_delay_and_role() {
        let props = TooltipContentProps::default();
        assert_eq!(props.position, shared::POSITION_TOP);
        assert_eq!(props.delay, 200);
        assert_eq!(props.role, "tooltip");
        assert!(
            props
                .build_classes()
                .contains(shared::tooltip_position_classes(shared::POSITION_TOP))
        );
        assert!(
            props
                .build_classes()
                .contains(shared::tooltip_animation_classes(shared::POSITION_TOP))
        );
        for position in [
            shared::POSITION_TOP,
            shared::POSITION_RIGHT,
            shared::POSITION_BOTTOM,
            shared::POSITION_LEFT,
        ] {
            let classes = TooltipContentProps::default()
                .with_position(position)
                .build_classes();
            assert!(classes.contains(shared::tooltip_position_classes(position)));
            assert!(classes.contains(shared::tooltip_animation_classes(position)));
        }
        let attrs = TooltipContentProps::default()
            .with_tooltip_id("tip")
            .with_position(shared::POSITION_LEFT)
            .with_delay(0)
            .with_role("")
            .with_attribute("data-testid", "content")
            .build_content_attributes();
        assert_eq!(attrs.get("id").map(String::as_str), Some("tip"));
        assert_eq!(attrs.get("role"), None);
        assert_eq!(
            attrs.get("data-tooltip-content").map(String::as_str),
            Some("tip")
        );
        assert_eq!(
            attrs.get("data-tooltip-position").map(String::as_str),
            Some("left")
        );
        assert_eq!(attrs.get("data-tooltip-delay"), None);
        assert_eq!(
            attrs.get("data-testid").map(String::as_str),
            Some("content")
        );
    }

    #[test]
    /// Verifies tooltip parts render attributes content children and escaping.
    fn tooltip_parts_render_attributes_content_children_and_escaping() {
        let wrapper = Tooltip(
            &TooltipProps::default()
                .with_id("wrap")
                .with_class("group")
                .with_attribute("data-testid", "wrapper"),
            html! { span { "Trigger" } },
        )
        .into_string();
        assert_eq!(
            wrapper,
            "<div class=\"relative inline-flex group\" id=\"wrap\" data-testid=\"wrapper\"><span>Trigger</span></div>"
        );

        let trigger = TooltipTrigger(
            &TooltipTriggerProps::default()
                .with_tooltip_id("tip")
                .with_class("underline")
                .with_attribute("id", "trig"),
            html! { "<Trigger>" },
        )
        .into_string();
        assert!(trigger.starts_with("<div class=\"cursor-help underline\""));
        assert!(trigger.contains("aria-describedby=\"tip\""));
        assert!(trigger.contains("data-tooltip-trigger=\"tip\""));
        assert!(trigger.contains("id=\"trig\""));
        assert!(trigger.contains("&lt;Trigger&gt;"));

        let content = TooltipContent(
            &TooltipContentProps::default()
                .with_tooltip_id("tip")
                .with_content("<Copy>")
                .with_position(shared::POSITION_BOTTOM)
                .with_delay(350)
                .with_class("tip-extra")
                .with_attribute("data-testid", "tip-content"),
            html! { "Ignored" },
        )
        .into_string();
        assert!(content.contains("tip-extra"));
        assert!(content.contains("role=\"tooltip\""));
        assert!(content.contains("data-tooltip-content=\"tip\""));
        assert!(content.contains("data-tooltip-position=\"bottom\""));
        assert!(content.contains("data-tooltip-delay=\"350\""));
        assert!(content.contains("data-testid=\"tip-content\""));
        assert!(content.contains("&lt;Copy&gt;"));
        assert!(!content.contains("Ignored"));

        let fallback = TooltipContent(&TooltipContentProps::default(), html! { b { "Fallback" } })
            .into_string();
        assert!(fallback.contains("<b>Fallback</b>"));
    }

    #[test]
    /// Verifies convenience tooltips render expected variations.
    fn convenience_tooltips_render_expected_variations() {
        let simple = SimpleTooltip(
            "tip",
            "Info",
            shared::POSITION_RIGHT,
            100,
            html! { button { "?" } },
        )
        .into_string();
        assert!(simple.starts_with("<div class=\"relative inline-flex\" id=\"tip\">"));
        assert!(simple.contains("<button>?</button>"));
        assert!(simple.contains("data-tooltip-position=\"right\""));
        assert!(simple.contains("data-tooltip-delay=\"100\""));
        assert!(simple.contains(">Info</div>"));

        let with_trigger = TooltipWithTrigger(
            "tip2",
            "Details",
            shared::POSITION_LEFT,
            50,
            html! { span { "Hover" } },
        )
        .into_string();
        assert!(with_trigger.contains("data-tooltip-trigger=\"tip2\""));
        assert!(with_trigger.contains("<span>Hover</span>"));
        assert!(with_trigger.contains("data-tooltip-position=\"left\""));
        assert!(with_trigger.contains(">Details</div>"));

        assert!(
            TopTooltip("top", "Top", html! {})
                .into_string()
                .contains("data-tooltip-position=\"top\"")
        );
        assert!(
            RightTooltip("right", "Right", html! {})
                .into_string()
                .contains("data-tooltip-position=\"right\"")
        );
        assert!(
            BottomTooltip("bottom", "Bottom", html! {})
                .into_string()
                .contains("data-tooltip-position=\"bottom\"")
        );
        assert!(
            LeftTooltip("left", "Left", html! {})
                .into_string()
                .contains("data-tooltip-position=\"left\"")
        );
    }
}
