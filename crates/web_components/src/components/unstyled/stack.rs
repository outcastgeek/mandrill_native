//! Stack markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "stack",
        name: "Stack",
    },
    ComponentInfo {
        family: "unstyled",
        module: "stack",
        name: "VStack",
    },
    ComponentInfo {
        family: "unstyled",
        module: "stack",
        name: "HStack",
    },
    ComponentInfo {
        family: "unstyled",
        module: "stack",
        name: "Spacer",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering stack markup.
pub struct StackProps {
    /// Direction used when rendering this component.
    pub direction: &'static str,
    /// Spacing token between adjacent children.
    pub gap: &'static str,
    /// Alignment token for content within the available space.
    pub align: &'static str,
    /// Distribution token for children along the layout axis.
    pub justify: &'static str,
    /// Whether children may wrap onto another line.
    pub wrap: bool,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for StackProps {
    /// Creates the initial property values with `direction = shared::STACK_VERTICAL`, `gap = shared::SIZE_MD`, `align = shared::STACK_ALIGN_STRETCH`, `justify = shared::STACK_JUSTIFY_START`, `wrap = false`.
    fn default() -> Self {
        Self {
            direction: shared::STACK_VERTICAL,
            gap: shared::SIZE_MD,
            align: shared::STACK_ALIGN_STRETCH,
            justify: shared::STACK_JUSTIFY_START,
            wrap: false,
            class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl StackProps {
    #[must_use]
    /// Sets `direction` and returns the updated properties.
    pub const fn with_direction(mut self, direction: &'static str) -> Self {
        self.direction = direction;
        self
    }

    #[must_use]
    /// Sets `gap` and returns the updated properties. Spacing token between adjacent children.
    pub const fn with_gap(mut self, gap: &'static str) -> Self {
        self.gap = gap;
        self
    }

    #[must_use]
    /// Sets `align` and returns the updated properties. Alignment token for content within the available space.
    pub const fn with_align(mut self, align: &'static str) -> Self {
        self.align = align;
        self
    }

    #[must_use]
    /// Sets `justify` and returns the updated properties. Distribution token for children along the layout axis.
    pub const fn with_justify(mut self, justify: &'static str) -> Self {
        self.justify = justify;
        self
    }

    #[must_use]
    /// Sets `wrap` and returns the updated properties. Whether children may wrap onto another line.
    pub const fn with_wrap(mut self, wrap: bool) -> Self {
        self.wrap = wrap;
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
    /// Computes classes from `direction`, `gap`, `align`, `justify`, `wrap`.
    pub fn build_classes(&self) -> String {
        let direction_class = match self.direction {
            shared::STACK_HORIZONTAL => "flex-row",
            _ => "flex-col",
        };
        let gap_class = match self.gap {
            "none" => "gap-0",
            shared::SIZE_XS => "gap-1",
            shared::SIZE_SM => "gap-2",
            shared::SIZE_LG => "gap-6",
            shared::SIZE_XL => "gap-8",
            _ => "gap-4",
        };
        let align_class = match self.align {
            shared::STACK_ALIGN_START => "items-start",
            shared::STACK_ALIGN_CENTER => "items-center",
            shared::STACK_ALIGN_END => "items-end",
            _ => "items-stretch",
        };
        let justify_class = match self.justify {
            shared::STACK_JUSTIFY_START => "justify-start",
            shared::STACK_JUSTIFY_CENTER => "justify-center",
            shared::STACK_JUSTIFY_END => "justify-end",
            shared::STACK_JUSTIFY_BETWEEN => "justify-between",
            shared::STACK_JUSTIFY_AROUND => "justify-around",
            "evenly" => "justify-evenly",
            _ => "justify-start",
        };
        shared::build_classes(&[
            "flex",
            direction_class,
            gap_class,
            align_class,
            justify_class,
            if self.wrap { "flex-wrap" } else { "" },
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
/// Renders stack markup with optional extra classes appended.
pub(crate) fn render_stack_with_extra_class(
    props: &StackProps,
    children: impl std::borrow::Borrow<Markup>,
    extra_class: &str,
) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    let direction_class = match props.direction {
        shared::STACK_HORIZONTAL => "flex-row",
        _ => "flex-col",
    };
    let gap_class = match props.gap {
        "none" => "gap-0",
        shared::SIZE_XS => "gap-1",
        shared::SIZE_SM => "gap-2",
        shared::SIZE_LG => "gap-6",
        shared::SIZE_XL => "gap-8",
        _ => "gap-4",
    };
    let align_class = match props.align {
        shared::STACK_ALIGN_START => "items-start",
        shared::STACK_ALIGN_CENTER => "items-center",
        shared::STACK_ALIGN_END => "items-end",
        _ => "items-stretch",
    };
    let justify_class = match props.justify {
        shared::STACK_JUSTIFY_START => "justify-start",
        shared::STACK_JUSTIFY_CENTER => "justify-center",
        shared::STACK_JUSTIFY_END => "justify-end",
        shared::STACK_JUSTIFY_BETWEEN => "justify-between",
        shared::STACK_JUSTIFY_AROUND => "justify-around",
        "evenly" => "justify-evenly",
        _ => "justify-start",
    };
    html! {
        div
            class=(shared::render_classes(&[
                "flex",
                direction_class,
                gap_class,
                align_class,
                justify_class,
                if props.wrap { "flex-wrap" } else { "" },
                props.class.as_str(),
                extra_class,
            ]))
            id=[shared::attr_value(attrs, "id")]
            title=[shared::attr_value(attrs, "title")]
            role=[shared::attr_value(attrs, "role")]
            data-on:click=[shared::attr_value(attrs, "data-on:click")]
            data-show=[shared::attr_value(attrs, "data-show")]
            data-bind=[shared::attr_value(attrs, "data-bind")]
        {
            (children)
        }
    }
}

#[must_use]
/// Renders stack markup. Emits client-side event bindings for its controls.
pub fn Stack(props: &StackProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    render_stack_with_extra_class(props, children, "")
}

#[must_use]
/// Renders vstack markup.
pub fn VStack(
    gap: &'static str,
    align: &'static str,
    class: impl Into<String>,
    children: Markup,
) -> Markup {
    Stack(
        &StackProps::default()
            .with_direction(shared::STACK_VERTICAL)
            .with_gap(gap)
            .with_align(align)
            .with_justify(shared::STACK_JUSTIFY_START)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders hstack markup.
pub fn HStack(
    gap: &'static str,
    align: &'static str,
    class: impl Into<String>,
    children: Markup,
) -> Markup {
    Stack(
        &StackProps::default()
            .with_direction(shared::STACK_HORIZONTAL)
            .with_gap(gap)
            .with_align(align)
            .with_justify(shared::STACK_JUSTIFY_START)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders spacer markup.
pub fn Spacer() -> Markup {
    html! {
        div class="flex-1" {}
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    /// Supported directions exercised by the rendering contract checks.
    const DIRECTIONS: &[(&str, &str)] = &[
        (shared::STACK_VERTICAL, "flex-col"),
        (shared::STACK_HORIZONTAL, "flex-row"),
        ("unknown", "flex-col"),
    ];
    /// Supported gaps exercised by the rendering contract checks.
    const GAPS: &[(&str, &str)] = &[
        ("none", "gap-0"),
        (shared::SIZE_XS, "gap-1"),
        (shared::SIZE_SM, "gap-2"),
        (shared::SIZE_MD, "gap-4"),
        (shared::SIZE_LG, "gap-6"),
        (shared::SIZE_XL, "gap-8"),
        ("unknown", "gap-4"),
    ];
    /// Supported aligns exercised by the rendering contract checks.
    const ALIGNS: &[(&str, &str)] = &[
        (shared::STACK_ALIGN_START, "items-start"),
        (shared::STACK_ALIGN_CENTER, "items-center"),
        (shared::STACK_ALIGN_END, "items-end"),
        (shared::STACK_ALIGN_STRETCH, "items-stretch"),
        ("unknown", "items-stretch"),
    ];
    /// Supported justifies exercised by the rendering contract checks.
    const JUSTIFIES: &[(&str, &str)] = &[
        (shared::STACK_JUSTIFY_START, "justify-start"),
        (shared::STACK_JUSTIFY_CENTER, "justify-center"),
        (shared::STACK_JUSTIFY_END, "justify-end"),
        (shared::STACK_JUSTIFY_BETWEEN, "justify-between"),
        (shared::STACK_JUSTIFY_AROUND, "justify-around"),
        ("evenly", "justify-evenly"),
        ("unknown", "justify-start"),
    ];

    #[test]
    /// Verifies default props match go defaults.
    fn default_props_match_go_defaults() {
        let props = StackProps::default();
        assert_eq!(props.direction, shared::STACK_VERTICAL);
        assert_eq!(props.gap, shared::SIZE_MD);
        assert_eq!(props.align, shared::STACK_ALIGN_STRETCH);
        assert_eq!(props.justify, shared::STACK_JUSTIFY_START);
        assert!(!props.wrap);
    }

    #[test]
    /// Verifies build classes covers all direction gap align justify wrap combinations.
    fn build_classes_covers_all_direction_gap_align_justify_wrap_combinations() {
        for &(direction, direction_class) in DIRECTIONS {
            for &(gap, gap_class) in GAPS {
                for &(align, align_class) in ALIGNS {
                    for &(justify, justify_class) in JUSTIFIES {
                        for wrap in [false, true] {
                            let classes = StackProps::default()
                                .with_direction(direction)
                                .with_gap(gap)
                                .with_align(align)
                                .with_justify(justify)
                                .with_wrap(wrap)
                                .with_class("custom")
                                .build_classes();

                            assert!(classes.contains("flex"));
                            assert!(classes.contains(direction_class));
                            assert!(classes.contains(gap_class));
                            assert!(classes.contains(align_class));
                            assert!(classes.contains(justify_class));
                            assert_eq!(classes.contains("flex-wrap"), wrap);
                            assert!(classes.contains("custom"));
                        }
                    }
                }
            }
        }
    }

    #[test]
    /// Verifies build attributes returns custom attributes.
    fn build_attributes_returns_custom_attributes() {
        let attrs = StackProps::default()
            .with_attribute("data-on:click", "$open = true")
            .with_attribute("title", "Stack")
            .build_attributes();

        assert_eq!(
            attrs.get("data-on:click"),
            Some(&"$open = true".to_string())
        );
        assert_eq!(attrs.get("title"), Some(&"Stack".to_string()));
    }

    #[test]
    /// Verifies stack renders actual html attributes children and escaping.
    fn stack_renders_actual_html_attributes_children_and_escaping() {
        let html = Stack(
            &StackProps::default()
                .with_attribute("title", "\"Stack\" & more")
                .with_attribute("data-on:click", "$clicked = true")
                .with_wrap(true),
            html! { "<Item>" },
        )
        .into_string();

        assert!(html.starts_with(
            r#"<div class="flex flex-col gap-4 items-stretch justify-start flex-wrap""#
        ));
        assert!(html.contains(r#"title="&quot;Stack&quot; &amp; more""#));
        assert!(html.contains(r#"data-on:click="$clicked = true""#));
        assert!(html.contains("&lt;Item&gt;"));
        assert!(!html.contains("data-on-click"));
    }

    #[test]
    /// Verifies convenience stacks and spacer render expected html.
    fn convenience_stacks_and_spacer_render_expected_html() {
        let vstack = VStack(
            shared::SIZE_SM,
            shared::STACK_ALIGN_CENTER,
            "v",
            html! { "V" },
        )
        .into_string();
        assert!(vstack.contains("flex-col"));
        assert!(vstack.contains("gap-2"));
        assert!(vstack.contains("items-center"));
        assert!(vstack.contains("v"));
        assert!(vstack.ends_with(">V</div>"));

        let hstack =
            HStack(shared::SIZE_LG, shared::STACK_ALIGN_END, "h", html! { "H" }).into_string();
        assert!(hstack.contains("flex-row"));
        assert!(hstack.contains("gap-6"));
        assert!(hstack.contains("items-end"));
        assert!(hstack.contains("h"));
        assert!(hstack.ends_with(">H</div>"));

        assert_eq!(Spacer().into_string(), r#"<div class="flex-1"></div>"#);
    }
}
