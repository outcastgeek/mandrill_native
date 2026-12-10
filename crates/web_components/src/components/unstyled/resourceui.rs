//! Resourceui markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::unstyled::{card, heading};
use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "resourceui",
        name: "Toolbar",
    },
    ComponentInfo {
        family: "unstyled",
        module: "resourceui",
        name: "Split",
    },
    ComponentInfo {
        family: "unstyled",
        module: "resourceui",
        name: "StatGroup",
    },
    ComponentInfo {
        family: "unstyled",
        module: "resourceui",
        name: "StatChip",
    },
    ComponentInfo {
        family: "unstyled",
        module: "resourceui",
        name: "FilterGroup",
    },
    ComponentInfo {
        family: "unstyled",
        module: "resourceui",
        name: "FilterChip",
    },
    ComponentInfo {
        family: "unstyled",
        module: "resourceui",
        name: "Panel",
    },
    ComponentInfo {
        family: "unstyled",
        module: "resourceui",
        name: "ResultList",
    },
    ComponentInfo {
        family: "unstyled",
        module: "resourceui",
        name: "ResultRow",
    },
    ComponentInfo {
        family: "unstyled",
        module: "resourceui",
        name: "PreviewFrame",
    },
    ComponentInfo {
        family: "unstyled",
        module: "resourceui",
        name: "ActionGroup",
    },
    ComponentInfo {
        family: "unstyled",
        module: "resourceui",
        name: "PaginationBar",
    },
    ComponentInfo {
        family: "unstyled",
        module: "resourceui",
        name: "FormLayout",
    },
    ComponentInfo {
        family: "unstyled",
        module: "resourceui",
        name: "FormSection",
    },
];

#[derive(Clone, Debug, Default)]
/// Configuration for rendering surface markup.
pub struct SurfaceProps {
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl SurfaceProps {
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
    pub fn build_classes(&self, base: &str) -> String {
        shared::build_classes(&[base, &self.class])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering toolbar markup.
pub struct ToolbarProps {
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl ToolbarProps {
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
            "rounded-xl border border-border bg-card p-4 shadow-sm",
            &self.class,
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering split markup.
pub struct SplitProps {
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl SplitProps {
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
            "grid gap-4 lg:grid-cols-[minmax(0,1fr)_auto] lg:items-center",
            &self.class,
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering stat group markup.
pub struct StatGroupProps {
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl StatGroupProps {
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
        shared::build_classes(&["flex flex-wrap gap-2", &self.class])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering stat chip markup.
pub struct StatChipProps {
    /// Visible label displayed alongside the component's value or control.
    pub label: String,
    /// Current value used to render the component.
    pub value: String,
    /// Optional icon; `None` leaves this content or override unset.
    pub icon: Option<Markup>,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl StatChipProps {
    #[must_use]
    /// Sets `label` and returns the updated properties. Visible label displayed alongside the component's value or control.
    pub fn with_label(mut self, value: impl Into<String>) -> Self {
        self.label = value.into();
        self
    }

    #[must_use]
    /// Sets `value` and returns the updated properties. Current value used to render the component.
    pub fn with_value(mut self, value: impl Into<String>) -> Self {
        self.value = value.into();
        self
    }

    #[must_use]
    /// Sets `icon` and returns the updated properties.
    pub fn with_icon(mut self, value: Markup) -> Self {
        self.icon = Some(value);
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
            "inline-flex min-h-9 items-center gap-2 rounded-full border border-border bg-background px-3 py-1.5 text-sm",
            &self.class,
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering filter group markup.
pub struct FilterGroupProps {
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl FilterGroupProps {
    #[must_use]
    /// Sets `aria_label` and returns the updated properties. Accessible name supplied to assistive technology.
    pub fn with_aria_label(mut self, value: impl Into<String>) -> Self {
        self.aria_label = value.into();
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
        shared::build_classes(&["flex flex-wrap gap-2", &self.class])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.aria_label.is_empty() {
            attrs.insert("aria-label".into(), self.aria_label.clone());
        }
        attrs.entry("role".into()).or_insert_with(|| "group".into());
        attrs
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering filter chip markup.
pub struct FilterChipProps {
    /// Visible label displayed alongside the component's value or control.
    pub label: String,
    /// Count used when rendering this component.
    pub count: String,
    /// Navigation destination emitted on the rendered link.
    pub href: String,
    /// Whether the item uses its active-state presentation.
    pub active: bool,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl FilterChipProps {
    #[must_use]
    /// Sets `label` and returns the updated properties. Visible label displayed alongside the component's value or control.
    pub fn with_label(mut self, value: impl Into<String>) -> Self {
        self.label = value.into();
        self
    }

    #[must_use]
    /// Sets `count` and returns the updated properties.
    pub fn with_count(mut self, value: impl Into<String>) -> Self {
        self.count = value.into();
        self
    }

    #[must_use]
    /// Sets `href` and returns the updated properties. Navigation destination emitted on the rendered link.
    pub fn with_href(mut self, value: impl Into<String>) -> Self {
        self.href = value.into();
        self
    }

    #[must_use]
    /// Sets `active` and returns the updated properties. Whether the item uses its active-state presentation.
    pub const fn with_active(mut self, value: bool) -> Self {
        self.active = value;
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
    /// Computes classes from `active`, `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "inline-flex min-h-9 items-center gap-2 rounded-full border px-3 py-1.5 text-sm font-medium no-underline transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2",
            if self.active {
                "border-primary bg-primary text-primary-foreground"
            } else {
                "border-border bg-card text-foreground hover:bg-muted"
            },
            &self.class,
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if self.active {
            attrs.insert("aria-current".into(), "true".into());
        }
        attrs
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering panel markup.
pub struct PanelProps {
    /// Title used when rendering this component.
    pub title: String,
    /// Description used when rendering this component.
    pub description: String,
    /// Additional CSS classes for the header element.
    pub header_class: String,
    /// Additional CSS classes for the body element.
    pub body_class: String,
    /// Whether to enable no padding for this component.
    pub no_padding: bool,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl PanelProps {
    #[must_use]
    /// Sets `title` and returns the updated properties.
    pub fn with_title(mut self, value: impl Into<String>) -> Self {
        self.title = value.into();
        self
    }

    #[must_use]
    /// Sets `description` and returns the updated properties.
    pub fn with_description(mut self, value: impl Into<String>) -> Self {
        self.description = value.into();
        self
    }

    #[must_use]
    /// Sets `header_class` and returns the updated properties.
    pub fn with_header_class(mut self, value: impl Into<String>) -> Self {
        self.header_class = value.into();
        self
    }

    #[must_use]
    /// Sets `body_class` and returns the updated properties.
    pub fn with_body_class(mut self, value: impl Into<String>) -> Self {
        self.body_class = value.into();
        self
    }

    #[must_use]
    /// Sets `no_padding` and returns the updated properties.
    pub const fn with_no_padding(mut self, value: bool) -> Self {
        self.no_padding = value;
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
            "overflow-hidden rounded-xl border border-border bg-card text-card-foreground shadow-sm",
            &self.class,
        ])
    }

    #[must_use]
    /// Computes header classes from `header_class`.
    pub fn build_header_classes(&self) -> String {
        shared::build_classes(&[
            "border-b border-border bg-muted/40 px-4 py-3",
            &self.header_class,
        ])
    }

    #[must_use]
    /// Computes body classes from `no_padding`, `body_class`.
    pub fn build_body_classes(&self) -> String {
        shared::build_classes(&[if self.no_padding { "" } else { "p-4" }, &self.body_class])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering result list markup.
pub struct ResultListProps {
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl ResultListProps {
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
        shared::build_classes(&["divide-y divide-border", &self.class])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        attrs.entry("role".into()).or_insert_with(|| "list".into());
        attrs
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering result row markup.
pub struct ResultRowProps {
    /// Title used when rendering this component.
    pub title: String,
    /// Navigation destination for the title link.
    pub title_href: String,
    /// Displayed secondary text.
    pub secondary_text: String,
    /// Displayed meta text.
    pub meta_text: String,
    /// Preview content or state displayed by the component.
    pub preview: Option<Markup>,
    /// Optional badges; `None` leaves this content or override unset.
    pub badges: Option<Markup>,
    /// Optional actions; `None` leaves this content or override unset.
    pub actions: Option<Markup>,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl ResultRowProps {
    #[must_use]
    /// Sets `title` and returns the updated properties.
    pub fn with_title(mut self, value: impl Into<String>) -> Self {
        self.title = value.into();
        self
    }

    #[must_use]
    /// Sets `title_href` and returns the updated properties.
    pub fn with_title_href(mut self, value: impl Into<String>) -> Self {
        self.title_href = value.into();
        self
    }

    #[must_use]
    /// Sets `secondary_text` and returns the updated properties.
    pub fn with_secondary_text(mut self, value: impl Into<String>) -> Self {
        self.secondary_text = value.into();
        self
    }

    #[must_use]
    /// Sets `meta_text` and returns the updated properties.
    pub fn with_meta_text(mut self, value: impl Into<String>) -> Self {
        self.meta_text = value.into();
        self
    }

    #[must_use]
    /// Sets `preview` and returns the updated properties. Preview content or state displayed by the component.
    pub fn with_preview(mut self, value: Markup) -> Self {
        self.preview = Some(value);
        self
    }

    #[must_use]
    /// Sets `badges` and returns the updated properties.
    pub fn with_badges(mut self, value: Markup) -> Self {
        self.badges = Some(value);
        self
    }

    #[must_use]
    /// Sets `actions` and returns the updated properties.
    pub fn with_actions(mut self, value: Markup) -> Self {
        self.actions = Some(value);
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
            "grid gap-4 p-4 transition-colors hover:bg-muted/40 md:grid-cols-[4.5rem_minmax(0,1fr)_auto]",
            &self.class,
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        attrs
            .entry("role".into())
            .or_insert_with(|| "listitem".into());
        attrs
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering preview frame markup.
pub struct PreviewFrameProps {
    /// Source URL for the rendered media element.
    pub src: String,
    /// Alternative text describing the rendered image.
    pub alt: String,
    /// Optional fallback; `None` leaves this content or override unset.
    pub fallback: Option<Markup>,
    /// Whether to enable large for this component.
    pub large: bool,
    /// Whether the graphic is decorative for accessibility purposes.
    pub decorative: bool,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl PreviewFrameProps {
    #[must_use]
    /// Sets `src` and returns the updated properties. Source URL for the rendered media element.
    pub fn with_src(mut self, value: impl Into<String>) -> Self {
        self.src = value.into();
        self
    }

    #[must_use]
    /// Sets `alt` and returns the updated properties. Alternative text describing the rendered image.
    pub fn with_alt(mut self, value: impl Into<String>) -> Self {
        self.alt = value.into();
        self
    }

    #[must_use]
    /// Sets `fallback` and returns the updated properties.
    pub fn with_fallback(mut self, value: Markup) -> Self {
        self.fallback = Some(value);
        self
    }

    #[must_use]
    /// Sets `large` and returns the updated properties.
    pub const fn with_large(mut self, value: bool) -> Self {
        self.large = value;
        self
    }

    #[must_use]
    /// Sets `decorative` and returns the updated properties. Whether the graphic is decorative for accessibility purposes.
    pub const fn with_decorative(mut self, value: bool) -> Self {
        self.decorative = value;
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
    /// Computes classes from `large`, `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "flex items-center justify-center overflow-hidden rounded-lg border border-border bg-background text-muted-foreground",
            if self.large {
                "aspect-video w-full"
            } else {
                "h-[72px] w-[72px]"
            },
            &self.class,
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if self.decorative {
            attrs.insert("aria-hidden".into(), "true".into());
        }
        attrs
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering action group markup.
pub struct ActionGroupProps {
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl ActionGroupProps {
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
            "flex flex-wrap items-start justify-start gap-2 md:justify-end",
            &self.class,
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering pagination bar markup.
pub struct PaginationBarProps {
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl PaginationBarProps {
    #[must_use]
    /// Sets `aria_label` and returns the updated properties. Accessible name supplied to assistive technology.
    pub fn with_aria_label(mut self, value: impl Into<String>) -> Self {
        self.aria_label = value.into();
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
            "flex flex-wrap items-center justify-end gap-2 border-t border-border p-4",
            &self.class,
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.aria_label.is_empty() {
            attrs.insert("aria-label".into(), self.aria_label.clone());
        }
        attrs
            .entry("role".into())
            .or_insert_with(|| "navigation".into());
        attrs
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering form layout markup.
pub struct FormLayoutProps {
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl FormLayoutProps {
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
            "grid grid-cols-1 gap-6 lg:grid-cols-[minmax(0,1fr)_22rem]",
            &self.class,
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

#[derive(Clone, Debug, Default)]
/// Configuration for rendering form section markup.
pub struct FormSectionProps {
    /// Title used when rendering this component.
    pub title: String,
    /// Description used when rendering this component.
    pub description: String,
    /// Additional CSS classes for the body element.
    pub body_class: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl FormSectionProps {
    #[must_use]
    /// Sets `title` and returns the updated properties.
    pub fn with_title(mut self, value: impl Into<String>) -> Self {
        self.title = value.into();
        self
    }

    #[must_use]
    /// Sets `description` and returns the updated properties.
    pub fn with_description(mut self, value: impl Into<String>) -> Self {
        self.description = value.into();
        self
    }

    #[must_use]
    /// Sets `body_class` and returns the updated properties.
    pub fn with_body_class(mut self, value: impl Into<String>) -> Self {
        self.body_class = value.into();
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
            "space-y-4 rounded-xl border border-border bg-background/60 p-4",
            &self.class,
        ])
    }

    #[must_use]
    /// Computes body classes from `body_class`.
    pub fn build_body_classes(&self) -> String {
        shared::build_classes(&["space-y-4", &self.body_class])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

/// Defines a resource element renderer with consistent attribute forwarding.
macro_rules! resource_element {
    ($tag:ident, $props:expr, $children:expr) => {{
        let props = $props;
        let attrs = props.build_attributes();
        crate::html! {
            $tag
                class=(props.build_classes())
                ..(&attrs)
            { ($children) }
        }
    }};
}

/// Defines a resource element renderer that borrows `props.attributes` directly without cloning.
macro_rules! resource_element_borrowed {
    ($tag:ident, $props:expr, $children:expr) => {{
        let props = $props;
        crate::html! {
            $tag
                class=(props.build_classes())
                ..(&props.attributes)
            { ($children) }
        }
    }};
}

#[must_use]
/// Renders toolbar markup.
pub fn Toolbar(props: &ToolbarProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children: &Markup = children.borrow();
    resource_element_borrowed!(section, props, children)
}

#[must_use]
/// Renders split markup.
pub fn Split(props: &SplitProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children: &Markup = children.borrow();
    resource_element_borrowed!(div, props, children)
}

#[must_use]
/// Renders stat group markup.
pub fn StatGroup(props: &StatGroupProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children: &Markup = children.borrow();
    resource_element_borrowed!(div, props, children)
}

#[must_use]
/// Renders filter group markup.
pub fn FilterGroup(props: &FilterGroupProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children: &Markup = children.borrow();
    resource_element!(div, props, children)
}

#[must_use]
/// Renders result list markup.
pub fn ResultList(props: &ResultListProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children: &Markup = children.borrow();
    resource_element!(div, props, children)
}

#[must_use]
/// Renders action group markup.
pub fn ActionGroup(props: &ActionGroupProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children: &Markup = children.borrow();
    resource_element_borrowed!(div, props, children)
}

#[must_use]
/// Renders pagination bar markup.
pub fn PaginationBar(
    props: &PaginationBarProps,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children: &Markup = children.borrow();
    resource_element!(nav, props, children)
}

#[must_use]
/// Renders form layout markup.
pub fn FormLayout(props: &FormLayoutProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children: &Markup = children.borrow();
    resource_element_borrowed!(div, props, children)
}

#[must_use]
/// Renders stat chip markup.
pub fn StatChip(props: &StatChipProps) -> Markup {
    resource_element_borrowed!(
        div,
        props,
        html! {
            @if let Some(icon) = &props.icon {
                span class="text-primary" aria-hidden="true" { (icon) }
            }
            span class="text-muted-foreground" { (&props.label) }
            span class="font-semibold text-foreground" { (&props.value) }
        }
    )
}

#[must_use]
/// Renders filter chip markup.
pub fn FilterChip(props: &FilterChipProps) -> Markup {
    let contents = html! {
        span { (&props.label) }
        @if !props.count.trim().is_empty() {
            span class="rounded-full bg-background px-2 py-0.5 text-xs font-semibold text-foreground" { (&props.count) }
        }
    };
    if props.href.trim().is_empty() {
        resource_element!(span, props, contents)
    } else {
        let attrs = props.build_attributes();
        crate::html! {
            a href=(&props.href) class=(props.build_classes())
                ..(&attrs)
            { (contents) }
        }
    }
}

#[must_use]
/// Renders panel markup.
pub fn Panel(props: &PanelProps, children: Markup) -> Markup {
    card::Card(
        &card::CardProps {
            class: props.build_classes(),
            attributes: props.build_attributes(),
            ..card::CardProps::default()
        },
        html! {
            @if !props.title.trim().is_empty() || !props.description.trim().is_empty() {
                div class=(props.build_header_classes()) {
                    @if !props.title.trim().is_empty() {
                        (heading::H2("lg", false, "font-semibold", html! { (&props.title) }))
                    }
                    @if !props.description.trim().is_empty() {
                        p class="mt-0.5 text-sm text-muted-foreground" { (&props.description) }
                    }
                }
            }
            (card::CardContent(
                &card::CardContentProps {
                    no_padding: props.no_padding,
                    class: props.build_body_classes(),
                    ..card::CardContentProps::default()
                },
                children,
            ))
        },
    )
}

#[must_use]
/// Renders result row markup.
pub fn ResultRow(props: &ResultRowProps) -> Markup {
    resource_element!(
        div,
        props,
        html! {
            @if let Some(preview) = &props.preview { (preview) }
            div class="min-w-0" {
                @if !props.title_href.trim().is_empty() {
                    a href=(&props.title_href) class="break-words font-semibold text-foreground no-underline [overflow-wrap:anywhere] hover:text-primary" {
                        (&props.title)
                    }
                } @else {
                    p class="break-words font-semibold text-foreground [overflow-wrap:anywhere]" { (&props.title) }
                }
                @if !props.secondary_text.trim().is_empty() {
                    p class="mt-1 break-words font-mono text-xs text-muted-foreground [overflow-wrap:anywhere]" { (&props.secondary_text) }
                }
                @if !props.meta_text.trim().is_empty() {
                    p class="mt-1 text-sm text-muted-foreground" { (&props.meta_text) }
                }
                @if let Some(badges) = &props.badges { (badges) }
            }
            @if let Some(actions) = &props.actions { (actions) }
        }
    )
}

#[must_use]
/// Renders preview frame markup.
pub fn PreviewFrame(props: &PreviewFrameProps) -> Markup {
    resource_element!(
        div,
        props,
        html! {
            @if !props.src.trim().is_empty() {
                img src=(&props.src) alt=(&props.alt) class="h-full w-full object-cover";
            } @else if let Some(fallback) = &props.fallback {
                (fallback)
            }
        }
    )
}

#[must_use]
/// Renders form section markup.
pub fn FormSection(props: &FormSectionProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children: &Markup = children.borrow();
    resource_element_borrowed!(
        section,
        props,
        html! {
            @if !props.title.trim().is_empty() || !props.description.trim().is_empty() {
                div class="space-y-1" {
                    @if !props.title.trim().is_empty() {
                        (heading::H2("lg", false, "font-semibold", html! { (&props.title) }))
                    }
                    @if !props.description.trim().is_empty() {
                        p class="text-sm text-muted-foreground" { (&props.description) }
                    }
                }
            }
            div class=(props.build_body_classes()) { (children) }
        }
    )
}
