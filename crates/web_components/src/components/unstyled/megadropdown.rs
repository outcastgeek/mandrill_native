//! Megadropdown markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Ordered map of named HTML attributes available to component renderers.
type Attrs = BTreeMap<String, String>;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "megadropdown",
        name: "MegaDropdownNav",
    },
    ComponentInfo {
        family: "unstyled",
        module: "megadropdown",
        name: "MegaDropdownTrigger",
    },
    ComponentInfo {
        family: "unstyled",
        module: "megadropdown",
        name: "MegaDropdownPanel",
    },
    ComponentInfo {
        family: "unstyled",
        module: "megadropdown",
        name: "MegaDropdownFeatureLink",
    },
    ComponentInfo {
        family: "unstyled",
        module: "megadropdown",
        name: "MegaDropdownFeaturedCard",
    },
    ComponentInfo {
        family: "unstyled",
        module: "megadropdown",
        name: "MegaDropdownFooter",
    },
    ComponentInfo {
        family: "unstyled",
        module: "megadropdown",
        name: "MegaDropdownSection",
    },
    ComponentInfo {
        family: "unstyled",
        module: "megadropdown",
        name: "MegaDropdownTwoColumn",
    },
    ComponentInfo {
        family: "unstyled",
        module: "megadropdown",
        name: "SimpleMegaDropdown",
    },
];

/// Computes attr for the component's markup or client-side bindings.
fn attr<'a>(attrs: &'a Attrs, name: &str) -> Option<&'a str> {
    shared::attr_value(attrs, name)
}

/// Computes optional for the component's markup or client-side bindings.
const fn optional(value: &str) -> Option<&str> {
    if value.is_empty() { None } else { Some(value) }
}

/// Adds class and attribute builders to each supplied property type.
macro_rules! attrs_impl {
    ($name:ident) => {
        impl $name {
            #[must_use]
            /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
            pub fn with_class(mut self, value: impl Into<String>) -> Self {
                self.class = value.into();
                self
            }

            #[must_use]
            /// Adds or replaces one named attribute and returns the updated properties.
            pub fn with_attribute(
                mut self,
                name: impl Into<String>,
                value: impl Into<String>,
            ) -> Self {
                self.attributes.insert(name.into(), value.into());
                self
            }

            #[must_use]
            /// Builds attributes from component configuration and supplied attribute values.
            pub fn build_attributes(&self) -> Attrs {
                self.attributes.clone()
            }
        }
    };
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering mega dropdown nav markup.
pub struct MegaDropdownNavProps {
    /// Prefix used to isolate this instance's generated signals.
    pub signal_prefix: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for the backdrop element.
    pub backdrop_class: String,
    /// Additional CSS classes for the header element.
    pub header_class: String,
    /// Backdrop z index used when rendering this component.
    pub backdrop_z_index: String,
    /// Header z index used when rendering this component.
    pub header_z_index: String,
    /// Panel z index used when rendering this component.
    pub panel_z_index: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: Attrs,
}

impl Default for MegaDropdownNavProps {
    /// Creates the initial property values used by this component.
    fn default() -> Self {
        Self {
            signal_prefix: String::new(),
            class: String::new(),
            backdrop_class: String::new(),
            header_class: String::new(),
            backdrop_z_index: "z-[9998]".to_string(),
            header_z_index: "z-[9999]".to_string(),
            panel_z_index: "z-[10000]".to_string(),
            attributes: Attrs::new(),
        }
    }
}

attrs_impl!(MegaDropdownNavProps);

impl MegaDropdownNavProps {
    #[must_use]
    /// Sets `signal_prefix` and returns the updated properties. Prefix used to isolate this instance's generated signals.
    pub fn with_signal_prefix(mut self, value: impl Into<String>) -> Self {
        self.signal_prefix = value.into();
        self
    }
    #[must_use]
    /// Computes active dropdown signal for the component's markup or client-side bindings.
    pub fn active_dropdown_signal(&self) -> String {
        prefixed_signal(&self.signal_prefix, "ActiveDropdown", "activeDropdown")
    }
    #[must_use]
    /// Computes mobile menu signal for the component's markup or client-side bindings.
    pub fn mobile_menu_signal(&self) -> String {
        prefixed_signal(&self.signal_prefix, "MobileMenuOpen", "mobileMenuOpen")
    }
    #[must_use]
    /// Computes expanded section signal for the component's markup or client-side bindings.
    pub fn expanded_section_signal(&self) -> String {
        prefixed_signal(&self.signal_prefix, "ExpandedSection", "expandedSection")
    }
    #[must_use]
    /// Computes nav classes from `class`.
    pub fn build_nav_classes(&self) -> String {
        shared::build_classes(&["relative", self.class.as_str()])
    }
    #[must_use]
    /// Computes backdrop classes from `backdrop_z_index`, `backdrop_class`.
    pub fn build_backdrop_classes(&self) -> String {
        shared::build_classes(&[
            "fixed inset-0 bg-transparent",
            self.backdrop_z_index.as_str(),
            self.backdrop_class.as_str(),
        ])
    }
    #[must_use]
    /// Computes header classes from `header_z_index`, `header_class`.
    pub fn build_header_classes(&self) -> String {
        shared::build_classes(&[
            "relative",
            self.header_z_index.as_str(),
            self.header_class.as_str(),
        ])
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering mega dropdown trigger markup.
pub struct MegaDropdownTriggerProps {
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Prefix used to isolate this instance's generated signals.
    pub signal_prefix: String,
    /// Visible label displayed alongside the component's value or control.
    pub label: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for the button element.
    pub button_class: String,
    /// Whether to display chevron.
    pub show_chevron: bool,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: Attrs,
}

impl Default for MegaDropdownTriggerProps {
    /// Creates the initial property values with `show_chevron = true`.
    fn default() -> Self {
        Self {
            id: String::new(),
            signal_prefix: String::new(),
            label: String::new(),
            class: String::new(),
            button_class: String::new(),
            show_chevron: true,
            attributes: Attrs::new(),
        }
    }
}

attrs_impl!(MegaDropdownTriggerProps);

impl MegaDropdownTriggerProps {
    #[must_use]
    /// Sets `id` and returns the updated properties. DOM identifier used to associate this element with labels and controls.
    pub fn with_id(mut self, value: impl Into<String>) -> Self {
        self.id = value.into();
        self
    }
    #[must_use]
    /// Sets `label` and returns the updated properties. Visible label displayed alongside the component's value or control.
    pub fn with_label(mut self, value: impl Into<String>) -> Self {
        self.label = value.into();
        self
    }
    #[must_use]
    /// Sets `signal_prefix` and returns the updated properties. Prefix used to isolate this instance's generated signals.
    pub fn with_signal_prefix(mut self, value: impl Into<String>) -> Self {
        self.signal_prefix = value.into();
        self
    }
    #[must_use]
    /// Sets `show_chevron` and returns the updated properties.
    pub const fn with_show_chevron(mut self, value: bool) -> Self {
        self.show_chevron = value;
        self
    }
    #[must_use]
    /// Computes active dropdown signal for the component's markup or client-side bindings.
    pub fn active_dropdown_signal(&self) -> String {
        prefixed_signal(&self.signal_prefix, "ActiveDropdown", "activeDropdown")
    }
    #[must_use]
    /// Computes trigger classes from `class`.
    pub fn build_trigger_classes(&self) -> String {
        shared::build_classes(&["relative", self.class.as_str()])
    }
    #[must_use]
    /// Computes button classes from `button_class`.
    pub fn build_button_classes(&self) -> String {
        shared::build_classes(&[
            "inline-flex items-center gap-1.5 rounded-md px-3 py-2 text-sm font-medium text-foreground hover:bg-muted",
            self.button_class.as_str(),
        ])
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering mega dropdown panel markup.
pub struct MegaDropdownPanelProps {
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Prefix used to isolate this instance's generated signals.
    pub signal_prefix: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for the content element.
    pub content_class: String,
    /// CSS width used to size the rendered element.
    pub width: String,
    /// CSS max height used to size the rendered element.
    pub max_height: String,
    /// Top offset used when rendering this component.
    pub top_offset: String,
    /// Horizontal style used when rendering this component.
    pub horizontal_style: String,
    /// Z index used when rendering this component.
    pub z_index: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: Attrs,
}

impl Default for MegaDropdownPanelProps {
    /// Creates the initial property values used by this component.
    fn default() -> Self {
        Self {
            id: String::new(),
            signal_prefix: String::new(),
            class: String::new(),
            content_class: String::new(),
            width: "w-[calc(100vw-2rem)] xl:w-[1000px]".to_string(),
            max_height: "max-h-[450px]".to_string(),
            top_offset: "top-[4.5rem]".to_string(),
            horizontal_style: "right: 1rem; left: 1rem;".to_string(),
            z_index: "z-[10000]".to_string(),
            attributes: Attrs::new(),
        }
    }
}

attrs_impl!(MegaDropdownPanelProps);

impl MegaDropdownPanelProps {
    #[must_use]
    /// Sets `id` and returns the updated properties. DOM identifier used to associate this element with labels and controls.
    pub fn with_id(mut self, value: impl Into<String>) -> Self {
        self.id = value.into();
        self
    }
    #[must_use]
    /// Sets `signal_prefix` and returns the updated properties. Prefix used to isolate this instance's generated signals.
    pub fn with_signal_prefix(mut self, value: impl Into<String>) -> Self {
        self.signal_prefix = value.into();
        self
    }
    #[must_use]
    /// Computes active dropdown signal for the component's markup or client-side bindings.
    pub fn active_dropdown_signal(&self) -> String {
        prefixed_signal(&self.signal_prefix, "ActiveDropdown", "activeDropdown")
    }
    #[must_use]
    /// Computes panel classes from `width`, `max_height`, `top_offset`, `z_index`, `class`.
    pub fn build_panel_classes(&self) -> String {
        shared::build_classes(&[
            "fixed overflow-y-auto rounded-2xl border border-border bg-popover p-0 text-popover-foreground shadow-xl",
            self.width.as_str(),
            self.max_height.as_str(),
            self.top_offset.as_str(),
            self.z_index.as_str(),
            self.class.as_str(),
        ])
    }
    #[must_use]
    /// Returns panel style for the current component configuration.
    pub fn build_panel_style(&self) -> String {
        self.horizontal_style.clone()
    }
    #[must_use]
    /// Computes content classes from `content_class`.
    pub fn build_content_classes(&self) -> String {
        shared::build_classes(&["overflow-hidden rounded-2xl", self.content_class.as_str()])
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Default)]
/// Configuration for rendering mega dropdown feature link markup.
pub struct MegaDropdownFeatureLinkProps {
    /// Title used when rendering this component.
    pub title: String,
    /// Description used when rendering this component.
    pub description: String,
    /// Navigation destination emitted on the rendered link.
    pub href: String,
    /// Icon used when rendering this component.
    pub icon: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for the icon element.
    pub icon_class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: Attrs,
}

attrs_impl!(MegaDropdownFeatureLinkProps);

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering mega dropdown featured card markup.
pub struct MegaDropdownFeaturedCardProps {
    /// Title used when rendering this component.
    pub title: String,
    /// Subtitle used when rendering this component.
    pub subtitle: String,
    /// Description used when rendering this component.
    pub description: String,
    /// Icon used when rendering this component.
    pub icon: String,
    /// Navigation destination emitted on the rendered link.
    pub href: String,
    /// Additional CSS classes for the gradient element.
    pub gradient_class: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// CSS width used to size the rendered element.
    pub width: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: Attrs,
}

impl Default for MegaDropdownFeaturedCardProps {
    /// Creates the initial property values used by this component.
    fn default() -> Self {
        Self {
            title: String::new(),
            subtitle: String::new(),
            description: String::new(),
            icon: String::new(),
            href: String::new(),
            gradient_class: "from-primary to-accent".to_string(),
            class: String::new(),
            width: "w-[330px]".to_string(),
            attributes: Attrs::new(),
        }
    }
}

attrs_impl!(MegaDropdownFeaturedCardProps);

#[derive(Clone, Debug, Eq, PartialEq, Default)]
/// Value describing mega dropdown footer link in component rendering.
pub struct MegaDropdownFooterLink {
    /// Text used when rendering this component.
    pub text: String,
    /// Navigation destination emitted on the rendered link.
    pub href: String,
}

#[derive(Clone, Debug, Eq, PartialEq, Default)]
/// Configuration for rendering mega dropdown footer markup.
pub struct MegaDropdownFooterProps {
    /// Ordered links rendered by this component.
    pub links: Vec<MegaDropdownFooterLink>,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: Attrs,
}

attrs_impl!(MegaDropdownFooterProps);

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering mega dropdown section markup.
pub struct MegaDropdownSectionProps {
    /// Title used when rendering this component.
    pub title: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Grid cols used when rendering this component.
    pub grid_cols: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: Attrs,
}

impl Default for MegaDropdownSectionProps {
    /// Creates the initial property values used by this component.
    fn default() -> Self {
        Self {
            title: String::new(),
            class: String::new(),
            grid_cols: "grid-cols-2".to_string(),
            attributes: Attrs::new(),
        }
    }
}

attrs_impl!(MegaDropdownSectionProps);

#[must_use]
/// Computes prefixed signal for the component's markup or client-side bindings.
pub fn prefixed_signal(prefix: &str, suffix: &str, fallback: &str) -> String {
    if prefix.is_empty() {
        fallback.to_string()
    } else {
        format!("{prefix}{suffix}")
    }
}

#[must_use]
/// Computes build signals for the component's markup or client-side bindings.
pub fn buildSignals(props: &MegaDropdownNavProps) -> String {
    if props.signal_prefix.is_empty() {
        "{mobileMenuOpen: false, activeDropdown: '', expandedSection: ''}".to_string()
    } else {
        format!(
            "{{{}MobileMenuOpen: false, {}ActiveDropdown: '', {}ExpandedSection: ''}}",
            props.signal_prefix, props.signal_prefix, props.signal_prefix
        )
    }
}

#[must_use]
/// Computes trigger mouse enter expr for the component's markup or client-side bindings.
pub fn triggerMouseEnterExpr(props: &MegaDropdownTriggerProps) -> String {
    format!("${} = '{}'", props.active_dropdown_signal(), props.id)
}

#[must_use]
/// Computes trigger click expr for the component's markup or client-side bindings.
pub fn triggerClickExpr(props: &MegaDropdownTriggerProps) -> String {
    format!(
        "${0} = ${0} === '{1}' ? '' : '{1}'",
        props.active_dropdown_signal(),
        props.id
    )
}

#[must_use]
/// Computes trigger chevron class expr for the component's markup or client-side bindings.
pub fn triggerChevronClassExpr(props: &MegaDropdownTriggerProps) -> String {
    format!(
        "{{'rotate-180': ${} === '{}'}}",
        props.active_dropdown_signal(),
        props.id
    )
}

#[must_use]
/// Computes panel show expr for the component's markup or client-side bindings.
pub fn panelShowExpr(props: &MegaDropdownPanelProps) -> String {
    format!("${} === '{}'", props.active_dropdown_signal(), props.id)
}

#[must_use]
/// Renders mega dropdown nav markup. Initializes the client-side signals used by its bindings. Emits client-side event bindings for its controls.
pub fn MegaDropdownNav(props: &MegaDropdownNavProps) -> Markup {
    let attrs = &props.attributes;
    let active_signal = props.active_dropdown_signal();
    html! {
        div
            class=(shared::render_classes(&["relative w-full", props.class.as_str()]))
            data-signals=(buildSignals(props))
            data-testid=[attr(attrs, "data-testid")]
        {
            div
                data-show=(maud::display(format_args!("${active_signal} !== ''")))
                data-on:click=(maud::display(format_args!("${active_signal} = ''")))
                class=(shared::render_classes(&[
                    "fixed inset-0 bg-transparent",
                    props.backdrop_z_index.as_str(),
                    props.backdrop_class.as_str(),
                ]))
                style="display: none;"
            {}
            header
                role="banner"
                class=(shared::render_classes(&[
                    "relative",
                    props.header_z_index.as_str(),
                    props.header_class.as_str(),
                ]))
            {}
        }
    }
}

#[must_use]
/// Renders mega dropdown trigger markup. Emits client-side event bindings for its controls.
pub fn MegaDropdownTrigger(props: &MegaDropdownTriggerProps) -> Markup {
    let attrs = &props.attributes;
    let active_signal = props.active_dropdown_signal();
    html! {
        div
            class=(shared::render_classes(&["relative", props.class.as_str()]))
            data-on:mouseenter=(maud::display(format_args!("${active_signal} = '{}'", props.id)))
            data-testid=[attr(attrs, "data-testid")]
        {
            button
                class=(shared::render_classes(&[
                    "inline-flex items-center gap-1.5 rounded-md px-3 py-2 text-sm font-medium text-foreground hover:bg-muted",
                    props.button_class.as_str(),
                ]))
                data-on:click=(maud::display(format_args!(
                    "${active_signal} = ${active_signal} === '{0}' ? '' : '{0}'",
                    props.id
                )))
            {
                (&props.label)
                @if props.show_chevron {
                    svg
                        class="w-3 h-3 transition-transform"
                        data-class=(maud::display(format_args!(
                            "{{'rotate-180': ${active_signal} === '{}'}}",
                            props.id
                        )))
                        fill="none"
                        stroke="currentColor"
                        viewBox="0 0 24 24"
                    {
                        path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M19 9l-7 7-7-7" {}
                    }
                }
            }
        }
    }
}

#[must_use]
/// Renders mega dropdown panel markup.
pub fn MegaDropdownPanel(props: &MegaDropdownPanelProps) -> Markup {
    let attrs = &props.attributes;
    html! {
        div class=(props.build_panel_classes()) style=(maud::display(format_args!("display: none; {}", props.build_panel_style()))) data-show=(panelShowExpr(props)) data-testid=[attr(attrs, "data-testid")] {
            div class=(props.build_content_classes()) {}
        }
    }
}

/// Renders `MegaDropdownFeatureLink` with a fallback class used when `props.class` is empty.
pub(crate) fn render_feature_link_with_fallback_class(
    props: &MegaDropdownFeatureLinkProps,
    fallback_class: &str,
) -> Markup {
    let attrs = &props.attributes;
    let class_str = if props.class.is_empty() {
        fallback_class
    } else {
        props.class.as_str()
    };
    let link_parts = [
        "group flex items-start gap-3 rounded-xl p-3 transition-colors hover:bg-muted/60",
        class_str,
    ];
    let icon_parts = [
        "flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-muted text-foreground",
        props.icon_class.as_str(),
    ];
    html! {
        a href=(&props.href) class=(shared::render_classes(&link_parts)) data-testid=[attr(attrs, "data-testid")] {
            div class=(shared::render_classes(&icon_parts)) {
                span class="text-lg leading-none" { (&props.icon) }
            }
            div class="min-w-0" {
                div class="text-sm font-medium text-foreground leading-tight group-hover:text-primary transition-colors duration-150" { (&props.title) }
                div class="text-xs text-muted-foreground mt-0.5 leading-relaxed line-clamp-1" { (&props.description) }
            }
        }
    }
}

#[must_use]
/// Renders mega dropdown feature link markup.
pub fn MegaDropdownFeatureLink(props: &MegaDropdownFeatureLinkProps) -> Markup {
    render_feature_link_with_fallback_class(props, "")
}

/// Renders `MegaDropdownFeaturedCard` with a fallback class used when `props.class` is empty.
pub(crate) fn render_featured_card_with_fallback_class(
    props: &MegaDropdownFeaturedCardProps,
    fallback_class: &str,
) -> Markup {
    let attrs = &props.attributes;
    let class_str = if props.class.is_empty() {
        fallback_class
    } else {
        props.class.as_str()
    };
    let wrapper_parts = [props.width.as_str(), class_str];
    let icon_parts = [
        "w-8 h-8 rounded-full bg-gradient-to-br flex items-center justify-center text-primary-foreground text-sm font-bold",
        props.gradient_class.as_str(),
    ];
    let banner_parts = [
        "h-[140px] relative bg-gradient-to-br",
        props.gradient_class.as_str(),
    ];
    html! {
        div class=(shared::render_classes(&wrapper_parts)) data-testid=[attr(attrs, "data-testid")] {
            a href=(&props.href) class="block" {
                div class="bg-muted rounded-xl overflow-hidden flex flex-col hover:shadow-lg transition-shadow" {
                    div class="p-4" {
                        div class="flex items-center justify-between mb-2" {
                            div class="flex items-center gap-2" {
                                span class=(shared::render_classes(&icon_parts)) { (&props.icon) }
                                span class="font-medium text-foreground" { (&props.title) }
                            }
                            div class="w-7 h-7 rounded-full bg-muted hover:bg-muted/80 flex items-center justify-center transition-colors duration-150" { "→" }
                        }
                        h4 class="text-base font-medium text-foreground" { (&props.subtitle) }
                        p class="text-sm text-muted-foreground mt-1" { (&props.description) }
                    }
                    div class=(shared::render_classes(&banner_parts)) {
                        div class="absolute inset-0 flex items-center justify-center" { span class="text-primary-foreground/30 text-5xl" { "⚡" } }
                    }
                }
            }
        }
    }
}

#[must_use]
/// Renders mega dropdown featured card markup.
pub fn MegaDropdownFeaturedCard(props: &MegaDropdownFeaturedCardProps) -> Markup {
    render_featured_card_with_fallback_class(props, "")
}

#[must_use]
/// Renders mega dropdown footer markup.
pub fn MegaDropdownFooter(props: &MegaDropdownFooterProps) -> Markup {
    let attrs = &props.attributes;
    let footer_parts = [
        "flex items-center gap-2 border-t border-border bg-primary px-4 py-3",
        props.class.as_str(),
    ];
    html! {
        div class=(shared::render_classes(&footer_parts)) data-testid=[attr(attrs, "data-testid")] {
            @for (idx, link) in props.links.iter().enumerate() {
                @if idx > 0 { span class="text-muted-foreground/30" { "|" } }
                a href=(&link.href) class="text-xs text-primary-foreground hover:text-muted-foreground transition-colors duration-150" { (&link.text) }
            }
        }
    }
}

#[must_use]
/// Renders mega dropdown section markup.
pub fn MegaDropdownSection(props: &MegaDropdownSectionProps) -> Markup {
    let attrs = &props.attributes;
    let section_parts = ["grid gap-2", props.grid_cols.as_str(), props.class.as_str()];
    html! {
        div class=(shared::render_classes(&section_parts)) data-testid=[attr(attrs, "data-testid")] {
            @if !props.title.is_empty() {
                div class="col-span-full mb-2 text-xs font-semibold uppercase tracking-wider text-muted-foreground" { (&props.title) }
            }
        }
    }
}

#[must_use]
/// Renders mega dropdown two column markup.
pub fn MegaDropdownTwoColumn(leftWidth: &str, rightWidth: &str) -> Markup {
    html! {
        div class="flex gap-6" {
            div class=[optional(leftWidth)] {}
            div class=[optional(rightWidth)] {}
        }
    }
}

#[must_use]
/// Renders simple mega dropdown markup.
pub fn SimpleMegaDropdown(id: &str, label: &str, panelProps: &MegaDropdownPanelProps) -> Markup {
    html! {
        div {
            (MegaDropdownTrigger(&MegaDropdownTriggerProps::default().with_id(id).with_label(label).with_show_chevron(true)))
            (MegaDropdownPanel(&MegaDropdownPanelProps {
                id: id.to_string(),
                width: panelProps.width.clone(),
                max_height: panelProps.max_height.clone(),
                top_offset: panelProps.top_offset.clone(),
                horizontal_style: panelProps.horizontal_style.clone(),
                z_index: panelProps.z_index.clone(),
                class: panelProps.class.clone(),
                content_class: panelProps.content_class.clone(),
                signal_prefix: panelProps.signal_prefix.clone(),
                attributes: Attrs::new(),
            }))
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    /// Asserts contains in rendered HTML, reporting the output on failure.
    fn assert_contains(html: &str, expected: &str) {
        assert!(html.contains(expected), "missing `{expected}` in `{html}`");
    }

    #[test]
    /// Verifies helper functions build signals and expressions.
    fn helper_functions_build_signals_and_expressions() {
        assert_eq!(
            prefixed_signal("", "ActiveDropdown", "activeDropdown"),
            "activeDropdown"
        );
        assert_eq!(
            prefixed_signal("demo", "ActiveDropdown", "activeDropdown"),
            "demoActiveDropdown"
        );
        let nav = MegaDropdownNavProps::default().with_signal_prefix("demo");
        assert_eq!(
            buildSignals(&MegaDropdownNavProps::default()),
            "{mobileMenuOpen: false, activeDropdown: '', expandedSection: ''}"
        );
        assert_eq!(
            buildSignals(&nav),
            "{demoMobileMenuOpen: false, demoActiveDropdown: '', demoExpandedSection: ''}"
        );
        assert_eq!(nav.mobile_menu_signal(), "demoMobileMenuOpen");
        assert_eq!(nav.expanded_section_signal(), "demoExpandedSection");
        let trigger = MegaDropdownTriggerProps::default()
            .with_id("products")
            .with_signal_prefix("demo")
            .with_class("trigger-extra")
            .with_attribute("data-testid", "trigger");
        assert_eq!(trigger.class, "trigger-extra");
        assert_eq!(
            trigger.attributes.get("data-testid").map(String::as_str),
            Some("trigger")
        );
        assert_eq!(
            triggerMouseEnterExpr(&trigger),
            "$demoActiveDropdown = 'products'"
        );
        assert_eq!(
            triggerClickExpr(&trigger),
            "$demoActiveDropdown = $demoActiveDropdown === 'products' ? '' : 'products'"
        );
        assert_eq!(
            triggerChevronClassExpr(&trigger),
            "{'rotate-180': $demoActiveDropdown === 'products'}"
        );
        let panel = MegaDropdownPanelProps::default()
            .with_id("products")
            .with_signal_prefix("demo");
        assert_eq!(panelShowExpr(&panel), "$demoActiveDropdown === 'products'");
    }

    #[test]
    /// Verifies nav trigger and panel render datastar attributes.
    fn nav_trigger_and_panel_render_datastar_attributes() {
        let nav = MegaDropdownNav(
            &MegaDropdownNavProps::default()
                .with_signal_prefix("demo")
                .with_attribute("data-testid", "nav"),
        )
        .into_string();
        assert_contains(
            &nav,
            r#"data-signals="{demoMobileMenuOpen: false, demoActiveDropdown: '', demoExpandedSection: ''}""#,
        );
        assert_contains(&nav, r#"data-show="$demoActiveDropdown !== ''""#);
        assert_contains(&nav, r#"data-on:click="$demoActiveDropdown = ''""#);
        assert_contains(&nav, r#"role="banner""#);
        assert_contains(&nav, r#"data-testid="nav""#);

        let trigger = MegaDropdownTrigger(
            &MegaDropdownTriggerProps::default()
                .with_id("products")
                .with_label("Products")
                .with_signal_prefix("demo"),
        )
        .into_string();
        assert_contains(
            &trigger,
            r#"data-on:mouseenter="$demoActiveDropdown = 'products'""#,
        );
        assert_contains(
            &trigger,
            r#"data-on:click="$demoActiveDropdown = $demoActiveDropdown === 'products' ? '' : 'products'""#,
        );
        assert_contains(
            &trigger,
            r#"data-class="{'rotate-180': $demoActiveDropdown === 'products'}""#,
        );
        assert_contains(&trigger, "Products");

        let panel = MegaDropdownPanel(
            &MegaDropdownPanelProps::default()
                .with_id("products")
                .with_signal_prefix("demo"),
        )
        .into_string();
        assert_contains(&panel, r#"data-show="$demoActiveDropdown === 'products'""#);
        assert_contains(&panel, "display: none;");
        assert_contains(&panel, "w-[calc(100vw-2rem)]");
    }

    #[test]
    /// Verifies feature card footer section and layout render.
    fn feature_card_footer_section_and_layout_render() {
        let link = MegaDropdownFeatureLink(&MegaDropdownFeatureLinkProps {
            title: "Analytics".to_string(),
            description: "Reports".to_string(),
            href: "/analytics".to_string(),
            icon: "A".to_string(),
            ..Default::default()
        })
        .into_string();
        assert_contains(&link, r#"href="/analytics""#);
        assert_contains(&link, "Analytics");
        assert_contains(&link, "Reports");

        let card = MegaDropdownFeaturedCard(&MegaDropdownFeaturedCardProps {
            title: "Featured".to_string(),
            subtitle: "Launch".to_string(),
            description: "Go now".to_string(),
            icon: "F".to_string(),
            href: "/featured".to_string(),
            ..Default::default()
        })
        .into_string();
        assert_contains(&card, r#"href="/featured""#);
        assert_contains(&card, "from-primary to-accent");
        assert_contains(&card, "Launch");

        let footer = MegaDropdownFooter(&MegaDropdownFooterProps {
            links: vec![
                MegaDropdownFooterLink {
                    text: "Terms".to_string(),
                    href: "/terms".to_string(),
                },
                MegaDropdownFooterLink {
                    text: "Privacy".to_string(),
                    href: "/privacy".to_string(),
                },
            ],
            ..Default::default()
        })
        .into_string();
        assert_contains(&footer, "Terms");
        assert_contains(&footer, "|");
        assert_contains(&footer, r#"href="/privacy""#);

        let section = MegaDropdownSection(&MegaDropdownSectionProps {
            title: "Products".to_string(),
            grid_cols: "grid-cols-3".to_string(),
            ..Default::default()
        })
        .into_string();
        assert_contains(&section, "grid-cols-3");
        assert_contains(&section, "Products");
        let columns = MegaDropdownTwoColumn("w-1/3", "w-2/3").into_string();
        assert_contains(&columns, "w-1/3");
        assert_contains(&columns, "w-2/3");
    }

    #[test]
    /// Verifies simple mega dropdown combines trigger and panel.
    fn simple_mega_dropdown_combines_trigger_and_panel() {
        let output =
            SimpleMegaDropdown("lxp", "Learning", &MegaDropdownPanelProps::default()).into_string();
        assert_contains(&output, "Learning");
        assert_contains(&output, r#"data-show="$activeDropdown === 'lxp'""#);
        assert_contains(
            &output,
            r#"data-on:click="$activeDropdown = $activeDropdown === 'lxp' ? '' : 'lxp'""#,
        );
    }
}
