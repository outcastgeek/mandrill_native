//! Tabs markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Default client-side signal used to track the active tab.
const TABS_SIGNAL_NAME: &str = "activeTab";
/// Token selecting tab list variant pill (`pill`).
pub const TAB_LIST_VARIANT_PILL: &str = "pill";
/// Token selecting tab list variant underline (`underline`).
pub const TAB_LIST_VARIANT_UNDERLINE: &str = "underline";

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "tabs",
        name: "Tabs",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tabs",
        name: "TabList",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tabs",
        name: "TabTrigger",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tabs",
        name: "TabContent",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tabs",
        name: "SimpleTabs",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tabs",
        name: "VerticalTabs",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tabs",
        name: "SimpleTabList",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tabs",
        name: "SimpleTabTrigger",
    },
    ComponentInfo {
        family: "unstyled",
        module: "tabs",
        name: "SimpleTabContent",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering tabs markup.
pub struct TabsProps {
    /// Initial value used when configuring the rendered control.
    pub default_value: String,
    /// Axis along which the component lays out its content.
    pub orientation: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Named HTML attributes supplied for the data element.
    pub data_attributes: BTreeMap<String, String>,
}

impl Default for TabsProps {
    /// Creates the initial property values used by this component.
    fn default() -> Self {
        Self {
            default_value: String::new(),
            orientation: "horizontal".to_string(),
            class: String::new(),
            attributes: BTreeMap::new(),
            data_attributes: BTreeMap::new(),
        }
    }
}

impl TabsProps {
    #[must_use]
    /// Sets `default_value` and returns the updated properties. Initial value used when configuring the rendered control.
    pub fn with_default_value(mut self, value: impl Into<String>) -> Self {
        self.default_value = value.into();
        self
    }

    #[must_use]
    /// Sets `orientation` and returns the updated properties. Axis along which the component lays out its content.
    pub fn with_orientation(mut self, value: impl Into<String>) -> Self {
        self.orientation = value.into();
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
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_data_attribute(
        mut self,
        name: impl Into<String>,
        value: impl Into<String>,
    ) -> Self {
        self.data_attributes.insert(name.into(), value.into());
        self
    }

    #[must_use]
    /// Computes classes from `orientation`, `class`.
    pub fn build_classes(&self) -> String {
        let orientation_classes = if self.orientation == "vertical" {
            "flex flex-row gap-4"
        } else {
            "flex flex-col gap-2"
        };
        shared::build_classes(&["tabs", orientation_classes, self.class.as_str()])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.default_value.is_empty() {
            attrs.insert("data-default-value".to_string(), self.default_value.clone());
        }
        attrs
            .entry("data-signals".to_string())
            .or_insert_with(|| buildTabsSignals(&self.default_value));
        if !self.orientation.is_empty() {
            attrs.insert("data-orientation".to_string(), self.orientation.clone());
        }
        for (key, value) in &self.data_attributes {
            attrs.insert(format!("data-{key}"), value.clone());
        }
        attrs
    }
}

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Configuration for rendering tab list markup.
pub struct TabListProps {
    /// Visual variant token used to choose colors and emphasis.
    pub variant: &'static str,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
}

impl TabListProps {
    #[must_use]
    /// Sets `variant` and returns the updated properties. Visual variant token used to choose colors and emphasis.
    pub const fn with_variant(mut self, value: &'static str) -> Self {
        self.variant = value;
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
    /// Computes classes from `variant`, `class`.
    pub fn build_classes(&self) -> String {
        let base = if self.variant == TAB_LIST_VARIANT_UNDERLINE {
            "tabs-underlined-list"
        } else {
            "tabs-pill-list"
        };
        shared::build_classes(&[base, self.class.as_str()])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Configuration for rendering tab trigger markup.
pub struct TabTriggerProps {
    /// Current value used to render the component.
    pub value: String,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
    /// List variant used when rendering this component.
    pub list_variant: &'static str,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
}

impl TabTriggerProps {
    #[must_use]
    /// Sets `value` and returns the updated properties. Current value used to render the component.
    pub fn with_value(mut self, value: impl Into<String>) -> Self {
        self.value = value.into();
        self
    }

    #[must_use]
    /// Sets `disabled` and returns the updated properties. Whether the control is rendered in its disabled state.
    pub const fn with_disabled(mut self, value: bool) -> Self {
        self.disabled = value;
        self
    }

    #[must_use]
    /// Sets `list_variant` and returns the updated properties.
    pub const fn with_list_variant(mut self, value: &'static str) -> Self {
        self.list_variant = value;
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
    /// Computes classes from `disabled`, `list_variant`, `class`.
    pub fn build_classes(&self) -> String {
        let disabled_classes = if self.disabled {
            "pointer-events-none opacity-50"
        } else {
            ""
        };
        let base = if self.list_variant == TAB_LIST_VARIANT_UNDERLINE {
            "tab-trigger-underline focus-visible:outline-2 focus-visible:outline-ring focus-visible:-outline-offset-2 focus-visible:rounded-sm"
        } else {
            "tab-trigger-pill focus-visible:outline-2 focus-visible:outline-ring focus-visible:outline-offset-2"
        };
        shared::build_classes(&[base, disabled_classes, self.class.as_str()])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.value.is_empty() {
            attrs.insert("data-value".to_string(), self.value.clone());
            if !self.disabled {
                attrs.insert("data-on:click".to_string(), buildTabClickExpr(&self.value));
            }
            attrs.insert(
                "data-attr:data-state".to_string(),
                buildTabStateExpr(&self.value),
            );
            attrs.insert(
                "data-attr:aria-selected".to_string(),
                buildTabSelectedExpr(&self.value),
            );
            attrs.insert(
                "data-attr:tabindex".to_string(),
                buildTabTabIndexExpr(&self.value),
            );
        }
        if !self.aria_label.is_empty() {
            attrs.insert("aria-label".to_string(), self.aria_label.clone());
        }
        if self.disabled {
            attrs.insert("aria-disabled".to_string(), "true".to_string());
        }
        attrs
    }
}

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Configuration for rendering tab content markup.
pub struct TabContentProps {
    /// Current value used to render the component.
    pub value: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl TabContentProps {
    #[must_use]
    /// Sets `value` and returns the updated properties. Current value used to render the component.
    pub fn with_value(mut self, value: impl Into<String>) -> Self {
        self.value = value.into();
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
        shared::build_classes(&[
            "mt-2 ring-offset-background focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 data-[state=active]:animate-tab-content-in",
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.value.is_empty() {
            attrs.insert("data-value".to_string(), self.value.clone());
            attrs.insert("data-show".to_string(), buildTabSelectedExpr(&self.value));
            attrs.insert(
                "data-attr:data-state".to_string(),
                buildTabStateExpr(&self.value),
            );
        }
        attrs
            .entry("style".to_string())
            .or_insert_with(|| "display: none;".to_string());
        attrs
    }
}

/// Computes quote value for the component's markup or client-side bindings.
fn quote_value(value: &str) -> String {
    format!("{value:?}")
}

#[must_use]
/// Computes build tabs signals for the component's markup or client-side bindings.
pub fn buildTabsSignals(default_value: &str) -> String {
    format!("{{{TABS_SIGNAL_NAME}: {}}}", quote_value(default_value))
}

#[must_use]
/// Computes build tab click expr for the component's markup or client-side bindings.
pub fn buildTabClickExpr(value: &str) -> String {
    format!("${TABS_SIGNAL_NAME} = {}", quote_value(value))
}

#[must_use]
/// Computes build tab selected expr for the component's markup or client-side bindings.
pub fn buildTabSelectedExpr(value: &str) -> String {
    format!("${TABS_SIGNAL_NAME} === {}", quote_value(value))
}

#[must_use]
/// Computes build tab state expr for the component's markup or client-side bindings.
pub fn buildTabStateExpr(value: &str) -> String {
    format!(
        "${TABS_SIGNAL_NAME} === {} ? 'active' : 'inactive'",
        quote_value(value)
    )
}

#[must_use]
/// Computes build tab tab index expr for the component's markup or client-side bindings.
pub fn buildTabTabIndexExpr(value: &str) -> String {
    format!(
        "${TABS_SIGNAL_NAME} === {} ? '0' : '-1'",
        quote_value(value)
    )
}

#[must_use]
/// Returns tab list aria label for the current component configuration.
pub fn resolveTabListAriaLabel(props: &TabListProps) -> String {
    if props.aria_label.is_empty() {
        "Tabs".to_string()
    } else {
        props.aria_label.clone()
    }
}

/// Renders Datastar tab expressions directly into Maud's buffer without intermediate allocations.
enum TabExpr<'a> {
    /// `{activeTab: "value"}` signal initializer.
    Signals(&'a str),
    /// `$activeTab = "value"` click expression.
    Click(&'a str),
    /// `$activeTab === "value"` selection/visibility expression.
    Selected(&'a str),
    /// `$activeTab === "value" ? 'active' : 'inactive'` state expression.
    State(&'a str),
    /// `$activeTab === "value" ? '0' : '-1'` tabindex expression.
    TabIndex(&'a str),
    /// Borrowed raw custom attribute value.
    Raw(&'a str),
}

impl maud::Render for TabExpr<'_> {
    fn render_to(&self, output: &mut String) {
        match *self {
            Self::Signals(value) => {
                maud::display(format_args!("{{{TABS_SIGNAL_NAME}: {value:?}}}")).render_to(output);
            }
            Self::Click(value) => {
                maud::display(format_args!("${TABS_SIGNAL_NAME} = {value:?}")).render_to(output);
            }
            Self::Selected(value) => {
                maud::display(format_args!("${TABS_SIGNAL_NAME} === {value:?}")).render_to(output);
            }
            Self::State(value) => {
                maud::display(format_args!(
                    "${TABS_SIGNAL_NAME} === {value:?} ? 'active' : 'inactive'"
                ))
                .render_to(output);
            }
            Self::TabIndex(value) => {
                maud::display(format_args!(
                    "${TABS_SIGNAL_NAME} === {value:?} ? '0' : '-1'"
                ))
                .render_to(output);
            }
            Self::Raw(value) => value.render_to(output),
        }
    }
}

/// Resolves a `data-*` attribute for `Tabs` respecting `data_attributes` overrides, explicit prop, and `attributes`.
fn resolve_tabs_data_attr<'a>(
    data_attrs: &'a BTreeMap<String, String>,
    data_key: &str,
    attrs: &'a BTreeMap<String, String>,
    attr_key: &str,
    explicit: &'a str,
) -> Option<&'a str> {
    data_attrs.get(data_key).map_or_else(
        || shared::attr_or(attrs, attr_key, explicit),
        |value| shared::optional_attr(value),
    )
}

#[must_use]
/// Renders tabs markup. Initializes the client-side signals used by its bindings.
pub fn Tabs(props: &TabsProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    let data_attrs = &props.data_attributes;
    let orientation_classes = if props.orientation == "vertical" {
        "flex flex-row gap-4"
    } else {
        "flex flex-col gap-2"
    };
    let data_signals = data_attrs.get("signals").map_or_else(
        || {
            attrs.get("data-signals").map_or(
                Some(TabExpr::Signals(props.default_value.as_str())),
                |value| shared::optional_attr(value).map(TabExpr::Raw),
            )
        },
        |value| shared::optional_attr(value).map(TabExpr::Raw),
    );
    html! {
        div
            class=(shared::render_classes(&["tabs", orientation_classes, props.class.as_str()]))
            data-component="tabs"
            data-default-value=[resolve_tabs_data_attr(
                data_attrs,
                "default-value",
                attrs,
                "data-default-value",
                &props.default_value,
            )]
            data-signals=[data_signals]
            data-orientation=[resolve_tabs_data_attr(
                data_attrs,
                "orientation",
                attrs,
                "data-orientation",
                &props.orientation,
            )]
            id=[shared::attr_value(attrs, "id")]
            data-testid=[resolve_tabs_data_attr(data_attrs, "testid", attrs, "data-testid", "")]
            data-track=[resolve_tabs_data_attr(data_attrs, "track", attrs, "data-track", "")]
        {
            (children)
        }
    }
}

/// Renders `TabList` with an optional extra class appended without cloning props or attributes.
pub(crate) fn render_tab_list_with_extra_class(
    props: &TabListProps,
    extra_class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    let base_class = if props.variant == TAB_LIST_VARIANT_UNDERLINE {
        "tabs-underlined-list"
    } else {
        "tabs-pill-list"
    };
    let class_parts = [base_class, props.class.as_str(), extra_class];
    let aria_label = if props.aria_label.is_empty() {
        "Tabs"
    } else {
        props.aria_label.as_str()
    };
    html! {
        div
            role="tablist"
            class=(shared::render_classes(&class_parts))
            aria-label=(aria_label)
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (children)
        }
    }
}

#[must_use]
/// Renders tab list markup.
pub fn TabList(props: &TabListProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    render_tab_list_with_extra_class(props, "", children)
}

/// Renders `TabTrigger` with an optional prefix class before `props.class` without cloning props.
pub(crate) fn render_tab_trigger_with_prefix(
    props: &TabTriggerProps,
    prefix_class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    let disabled_classes = if props.disabled {
        "pointer-events-none opacity-50"
    } else {
        ""
    };
    let base_class = if props.list_variant == TAB_LIST_VARIANT_UNDERLINE {
        "tab-trigger-underline focus-visible:outline-2 focus-visible:outline-ring focus-visible:-outline-offset-2 focus-visible:rounded-sm"
    } else {
        "tab-trigger-pill focus-visible:outline-2 focus-visible:outline-ring focus-visible:outline-offset-2"
    };
    let class_parts = [
        base_class,
        disabled_classes,
        prefix_class,
        props.class.as_str(),
    ];
    let has_value = !props.value.is_empty();
    let on_click = if has_value && !props.disabled {
        Some(TabExpr::Click(props.value.as_str()))
    } else {
        shared::attr_value(attrs, "data-on:click").map(TabExpr::Raw)
    };
    let data_state = if has_value {
        Some(TabExpr::State(props.value.as_str()))
    } else {
        shared::attr_value(attrs, "data-attr:data-state").map(TabExpr::Raw)
    };
    let aria_selected = if has_value {
        Some(TabExpr::Selected(props.value.as_str()))
    } else {
        shared::attr_value(attrs, "data-attr:aria-selected").map(TabExpr::Raw)
    };
    let tabindex = if has_value {
        Some(TabExpr::TabIndex(props.value.as_str()))
    } else {
        shared::attr_value(attrs, "data-attr:tabindex").map(TabExpr::Raw)
    };
    let aria_disabled = if props.disabled {
        Some("true")
    } else {
        shared::attr_value(attrs, "aria-disabled")
    };
    html! {
        button
            type="button"
            role="tab"
            class=(shared::render_classes(&class_parts))
            disabled[props.disabled]
            data-value=[shared::attr_or(attrs, "data-value", &props.value)]
            data-on:click=[on_click]
            data-attr:data-state=[data_state]
            data-attr:aria-selected=[aria_selected]
            data-attr:tabindex=[tabindex]
            aria-label=[shared::attr_or(attrs, "aria-label", &props.aria_label)]
            aria-disabled=[aria_disabled]
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (children)
        }
    }
}

#[must_use]
/// Renders tab trigger markup. Emits client-side event bindings for its controls.
pub fn TabTrigger(props: &TabTriggerProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    render_tab_trigger_with_prefix(props, "", children)
}

#[must_use]
/// Renders tab content markup.
pub fn TabContent(props: &TabContentProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    let has_value = !props.value.is_empty();
    let data_show = if has_value {
        Some(TabExpr::Selected(props.value.as_str()))
    } else {
        shared::attr_value(attrs, "data-show").map(TabExpr::Raw)
    };
    let data_state = if has_value {
        Some(TabExpr::State(props.value.as_str()))
    } else {
        shared::attr_value(attrs, "data-attr:data-state").map(TabExpr::Raw)
    };
    html! {
        div
            role="tabpanel"
            class=(shared::render_classes(&[
                "mt-2 ring-offset-background focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 data-[state=active]:animate-tab-content-in",
                props.class.as_str(),
            ]))
            tabindex="0"
            data-value=[shared::attr_or(attrs, "data-value", &props.value)]
            data-show=[data_show]
            data-attr:data-state=[data_state]
            style=[shared::attr_or_default(attrs, "style", Some("display: none;"))]
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (children)
        }
    }
}

#[must_use]
/// Renders simple tabs markup.
pub fn SimpleTabs(default_value: &str, class: &str, children: Markup) -> Markup {
    Tabs(
        &TabsProps::default()
            .with_default_value(default_value)
            .with_orientation("horizontal")
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders vertical tabs markup.
pub fn VerticalTabs(default_value: &str, class: &str, children: Markup) -> Markup {
    Tabs(
        &TabsProps::default()
            .with_default_value(default_value)
            .with_orientation("vertical")
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders simple tab list markup.
pub fn SimpleTabList(aria_label: &str, class: &str, children: Markup) -> Markup {
    TabList(
        &TabListProps::default()
            .with_aria_label(aria_label)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders simple tab trigger markup.
pub fn SimpleTabTrigger(value: &str, class: &str, children: Markup) -> Markup {
    TabTrigger(
        &TabTriggerProps::default()
            .with_value(value)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders simple tab content markup.
pub fn SimpleTabContent(value: &str, class: &str, children: Markup) -> Markup {
    TabContent(
        &TabContentProps::default()
            .with_value(value)
            .with_class(class),
        children,
    )
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies tabs helpers cover classes attributes data and expressions.
    fn tabs_helpers_cover_classes_attributes_data_and_expressions() {
        let props = TabsProps::default();
        assert_eq!(props.orientation, "horizontal");
        assert_eq!(props.build_classes(), "tabs flex flex-col gap-2");
        assert_eq!(
            TabsProps::default()
                .with_orientation("vertical")
                .with_class("custom")
                .build_classes(),
            "tabs flex flex-row gap-4 custom"
        );
        assert_eq!(buildTabsSignals("overview"), "{activeTab: \"overview\"}");
        assert_eq!(buildTabClickExpr("overview"), "$activeTab = \"overview\"");
        assert_eq!(
            buildTabSelectedExpr("overview"),
            "$activeTab === \"overview\""
        );
        assert_eq!(
            buildTabStateExpr("overview"),
            "$activeTab === \"overview\" ? 'active' : 'inactive'"
        );
        assert_eq!(
            buildTabTabIndexExpr("overview"),
            "$activeTab === \"overview\" ? '0' : '-1'"
        );
        let attrs = TabsProps::default()
            .with_default_value("overview")
            .with_attribute("id", "tabs")
            .with_attribute("data-signals", "{custom: true}")
            .with_data_attribute("track", "settings")
            .build_attributes();
        assert_eq!(
            attrs.get("data-default-value").map(String::as_str),
            Some("overview")
        );
        assert_eq!(
            attrs.get("data-signals").map(String::as_str),
            Some("{custom: true}")
        );
        assert_eq!(
            attrs.get("data-orientation").map(String::as_str),
            Some("horizontal")
        );
        assert_eq!(
            attrs.get("data-track").map(String::as_str),
            Some("settings")
        );
    }

    #[test]
    /// Verifies tab list trigger and content helpers cover variants and overrides.
    fn tab_list_trigger_and_content_helpers_cover_variants_and_overrides() {
        assert_eq!(TabListProps::default().build_classes(), "tabs-pill-list");
        assert_eq!(
            TabListProps::default()
                .with_variant(TAB_LIST_VARIANT_UNDERLINE)
                .with_class("mb-4")
                .build_classes(),
            "tabs-underlined-list mb-4"
        );
        assert_eq!(resolveTabListAriaLabel(&TabListProps::default()), "Tabs");
        assert_eq!(
            resolveTabListAriaLabel(&TabListProps::default().with_aria_label("Sections")),
            "Sections"
        );
        let list_attrs = TabListProps::default()
            .with_attribute("data-testid", "tab-list")
            .build_attributes();
        assert_eq!(
            list_attrs.get("data-testid").map(String::as_str),
            Some("tab-list")
        );
        assert_eq!(
            TabTriggerProps::default()
                .with_disabled(true)
                .with_list_variant(TAB_LIST_VARIANT_UNDERLINE)
                .with_class("px-4")
                .build_classes(),
            "tab-trigger-underline focus-visible:outline-2 focus-visible:outline-ring focus-visible:-outline-offset-2 focus-visible:rounded-sm pointer-events-none opacity-50 px-4"
        );
        let disabled_attrs = TabTriggerProps::default()
            .with_value("disabled")
            .with_disabled(true)
            .with_aria_label("Disabled tab")
            .with_attribute("data-testid", "disabled-tab")
            .build_attributes();
        assert_eq!(disabled_attrs.get("data-on:click"), None);
        assert_eq!(
            disabled_attrs.get("aria-disabled").map(String::as_str),
            Some("true")
        );
        assert_eq!(
            disabled_attrs.get("data-testid").map(String::as_str),
            Some("disabled-tab")
        );
        assert_eq!(
            disabled_attrs.get("data-attr:tabindex").map(String::as_str),
            Some("$activeTab === \"disabled\" ? '0' : '-1'")
        );
        let content_attrs = TabContentProps::default()
            .with_value("overview")
            .with_attribute("style", "display: block;")
            .build_attributes();
        assert_eq!(
            content_attrs.get("style").map(String::as_str),
            Some("display: block;")
        );
        assert_eq!(
            content_attrs.get("data-show").map(String::as_str),
            Some("$activeTab === \"overview\"")
        );
        assert!(
            !TabTriggerProps::default()
                .build_attributes()
                .contains_key("data-attr:tabindex")
        );
    }

    #[test]
    /// Verifies tabs parts render datastar attributes and escaped children.
    fn tabs_parts_render_datastar_attributes_and_escaped_children() {
        let rendered = Tabs(
            &TabsProps::default()
                .with_default_value("overview")
                .with_attribute("id", "settings-tabs")
                .with_data_attribute("track", "settings"),
            html! {
                (TabList(
                    &TabListProps::default().with_aria_label("Settings sections"),
                    html! {
                        (TabTrigger(&TabTriggerProps::default().with_value("overview"), html! { "<Overview>" }))
                        (TabTrigger(&TabTriggerProps::default().with_value("billing").with_disabled(true), html! { "Billing" }))
                    },
                ))
                (TabContent(&TabContentProps::default().with_value("overview"), html! { p { "<Panel>" } }))
            },
        )
        .into_string();
        assert!(
            rendered.starts_with("<div class=\"tabs flex flex-col gap-2\" data-component=\"tabs\"")
        );
        assert!(rendered.contains("data-default-value=\"overview\""));
        assert!(rendered.contains("data-signals=\"{activeTab: &quot;overview&quot;}\""));
        assert!(rendered.contains("data-orientation=\"horizontal\""));
        assert!(rendered.contains("id=\"settings-tabs\""));
        assert!(rendered.contains("data-track=\"settings\""));
        assert!(rendered.contains(
            "<div role=\"tablist\" class=\"tabs-pill-list\" aria-label=\"Settings sections\">"
        ));
        assert!(rendered.contains("data-on:click=\"$activeTab = &quot;overview&quot;\""));
        assert!(rendered.contains(
            "data-attr:data-state=\"$activeTab === &quot;overview&quot; ? 'active' : 'inactive'\""
        ));
        assert!(
            rendered.contains("data-attr:aria-selected=\"$activeTab === &quot;overview&quot;\"")
        );
        assert!(rendered.contains("&lt;Overview&gt;"));
        assert!(rendered.contains("disabled"));
        assert!(rendered.contains("aria-disabled=\"true\""));
        assert!(rendered.contains("<div role=\"tabpanel\""));
        assert!(rendered.contains("tabindex=\"0\""));
        assert!(rendered.contains("data-show=\"$activeTab === &quot;overview&quot;\""));
        assert!(rendered.contains("style=\"display: none;\""));
        assert!(rendered.contains("<p>&lt;Panel&gt;</p>"));
    }

    #[test]
    /// Verifies convenience tab components render expected variations.
    fn convenience_tab_components_render_expected_variations() {
        let simple = SimpleTabs("home", "custom", html! { "Body" }).into_string();
        assert!(simple.contains("class=\"tabs flex flex-col gap-2 custom\""));
        assert!(simple.contains("data-default-value=\"home\""));
        let vertical = VerticalTabs("home", "", html! {}).into_string();
        assert!(vertical.contains("class=\"tabs flex flex-row gap-4\""));
        assert!(vertical.contains("data-orientation=\"vertical\""));
        let list = SimpleTabList("Primary", "list", html! { "Tabs" }).into_string();
        assert_eq!(
            list,
            "<div role=\"tablist\" class=\"tabs-pill-list list\" aria-label=\"Primary\">Tabs</div>"
        );
        let trigger = SimpleTabTrigger("home", "trigger", html! { "Home" }).into_string();
        assert!(trigger.contains("class=\"tab-trigger-pill focus-visible:outline-2 focus-visible:outline-ring focus-visible:outline-offset-2 trigger\""));
        assert!(trigger.contains("data-value=\"home\""));
        let content = SimpleTabContent("home", "panel", html! { "Home panel" }).into_string();
        assert!(content.contains("class=\"mt-2 ring-offset-background"));
        assert!(content.contains("panel\""));
        assert!(content.contains(">Home panel</div>"));
    }
}
