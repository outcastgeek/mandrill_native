//! Button markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "ButtonWithLeadingIcon",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "ButtonWithTrailingIcon",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "loadingSpinner",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "Button",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "ButtonWithIcon",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "iconButtonContent",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "IconButton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "PrimaryButton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "SecondaryButton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "DestructiveButton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "GhostButton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "OutlineButton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "LinkButton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "SimpleButton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "LoadingButton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "SubmitButton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "FullWidthButton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "AnchorButton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "PrimaryAnchorButton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "button",
        name: "SecondaryAnchorButton",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering button markup.
pub struct ButtonProps {
    /// HTML element name selected for polymorphic rendering.
    pub as_element: &'static str,
    /// Visual variant token used to choose colors and emphasis.
    pub variant: &'static str,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Native button type controlling form-submission behavior.
    pub button_type: &'static str,
    /// Navigation destination emitted on the rendered link.
    pub href: String,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
    /// Whether the component stretches to the full width of its container.
    pub full_width: bool,
    /// Whether to render the component's loading state.
    pub loading: bool,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// IDs of elements that provide an accessible description.
    pub aria_described_by: String,
    /// Pressed-state value exposed to assistive technology for toggle buttons.
    pub aria_pressed: String,
}

impl Default for ButtonProps {
    /// Creates the initial property values with `as_element = shared::ELEMENT_BUTTON`, `variant = shared::VARIANT_DEFAULT`, `size = shared::SIZE_MD`, `disabled = false`, `full_width = false`.
    fn default() -> Self {
        Self {
            as_element: shared::ELEMENT_BUTTON,
            variant: shared::VARIANT_DEFAULT,
            size: shared::SIZE_MD,
            button_type: "button",
            href: String::new(),
            disabled: false,
            full_width: false,
            loading: false,
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_label: String::new(),
            aria_described_by: String::new(),
            aria_pressed: String::new(),
        }
    }
}

impl ButtonProps {
    #[must_use]
    /// Sets `as_element` and returns the updated properties. HTML element name selected for polymorphic rendering.
    pub const fn with_as(mut self, as_element: &'static str) -> Self {
        self.as_element = as_element;
        self
    }

    #[must_use]
    /// Sets `href` and returns the updated properties. Navigation destination emitted on the rendered link.
    pub fn with_href(mut self, href: impl Into<String>) -> Self {
        self.href = href.into();
        self
    }

    #[must_use]
    /// Sets `variant` and returns the updated properties. Visual variant token used to choose colors and emphasis.
    pub const fn with_variant(mut self, variant: &'static str) -> Self {
        self.variant = variant;
        self
    }

    #[must_use]
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, size: &'static str) -> Self {
        self.size = size;
        self
    }

    #[must_use]
    /// Sets `button_type` and returns the updated properties. Native button type controlling form-submission behavior.
    pub const fn with_type(mut self, button_type: &'static str) -> Self {
        self.button_type = button_type;
        self
    }

    #[must_use]
    /// Sets `disabled` and returns the updated properties. Whether the control is rendered in its disabled state.
    pub const fn with_disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }

    #[must_use]
    /// Sets `full_width` and returns the updated properties. Whether the component stretches to the full width of its container.
    pub const fn with_full_width(mut self, full_width: bool) -> Self {
        self.full_width = full_width;
        self
    }

    #[must_use]
    /// Sets `loading` and returns the updated properties. Whether to render the component's loading state.
    pub const fn with_loading(mut self, loading: bool) -> Self {
        self.loading = loading;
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
    /// Sets `aria_label` and returns the updated properties. Accessible name supplied to assistive technology.
    pub fn with_aria_label(mut self, label: impl Into<String>) -> Self {
        self.aria_label = label.into();
        self
    }

    #[must_use]
    /// Sets `aria_described_by` and returns the updated properties. IDs of elements that provide an accessible description.
    pub fn with_aria_described_by(mut self, described_by: impl Into<String>) -> Self {
        self.aria_described_by = described_by.into();
        self
    }

    #[must_use]
    /// Sets `aria_pressed` and returns the updated properties. Pressed-state value exposed to assistive technology for toggle buttons.
    pub fn with_aria_pressed(mut self, pressed: impl Into<String>) -> Self {
        self.aria_pressed = pressed.into();
        self
    }

    #[must_use]
    /// Computes classes from `full_width`, `variant`, `size`, `class`.
    pub fn build_classes(&self) -> String {
        let width_class = if self.full_width { "w-full" } else { "" };
        shared::build_classes(&[
            "inline-flex items-center justify-center gap-2 whitespace-nowrap font-medium transition-all duration-150 ease-out cursor-pointer select-none focus-visible:outline-2 focus-visible:outline-ring focus-visible:outline-offset-2 disabled:pointer-events-none disabled:opacity-50 active:scale-[0.98]",
            shared::button_variant_classes(self.variant),
            shared::button_size_classes(self.size),
            width_class,
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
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
        if !self.aria_pressed.is_empty() {
            attrs.insert("aria-pressed".to_string(), self.aria_pressed.clone());
        }
        if self.loading {
            attrs.insert("aria-busy".to_string(), "true".to_string());
        }
        attrs
    }
}

#[must_use]
/// Computes loading spinner for the component's markup or client-side bindings.
pub fn loadingSpinner() -> Markup {
    html! {
        span class="animate-spin inline-block w-4 h-4 border-2 border-current border-t-transparent rounded-full" role="status" aria-label="Loading" {
            span class="sr-only" { "Loading..." }
        }
    }
}

/// Render children for the component's rendered output.
fn render_children(props: &ButtonProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children = children.borrow();
    html! {
        @if props.loading {
            (loadingSpinner())
        }
        (children)
    }
}

/// Renders button markup with optional prefix/suffix classes around `props.class` without cloning props.
pub(crate) fn render_button_with_classes(
    props: &ButtonProps,
    prefix_class: &str,
    suffix_class: &str,
    extra: &[(&str, &dyn maud::Render)],
    children: Markup,
) -> Markup {
    let attrs = props.build_attributes();
    let width_class = if props.full_width { "w-full" } else { "" };
    let class_parts = [
        "inline-flex items-center justify-center gap-2 whitespace-nowrap font-medium transition-all duration-150 ease-out cursor-pointer select-none focus-visible:outline-2 focus-visible:outline-ring focus-visible:outline-offset-2 disabled:pointer-events-none disabled:opacity-50 active:scale-[0.98]",
        shared::button_variant_classes(props.variant),
        shared::button_size_classes(props.size),
        width_class,
        prefix_class,
        props.class.as_str(),
        suffix_class,
    ];
    let classes = shared::render_classes(&class_parts);
    let disabled_or_loading = props.disabled || props.loading;
    let aria_disabled = disabled_or_loading.then_some("true");

    match props.as_element {
        shared::ELEMENT_A => crate::html! {
            a
                href=(props.href)
                class=(classes)
                aria-disabled=[aria_disabled]
                s=[crate::html_spread::spread_rendered_opt(crate::html_spread::override_attributes(&attrs, extra))]
            {
                (render_children(props, children))
            }
        },
        shared::ELEMENT_SPAN => crate::html! {
            span
                class=(classes)
                aria-disabled=[aria_disabled]
                s=[crate::html_spread::spread_rendered_opt(crate::html_spread::override_attributes(&attrs, extra))]
            {
                (render_children(props, children))
            }
        },
        shared::ELEMENT_DIV => crate::html! {
            div
                class=(classes)
                role="button"
                tabindex="0"
                aria-disabled=[aria_disabled]
                s=[crate::html_spread::spread_rendered_opt(crate::html_spread::override_attributes(&attrs, extra))]
            {
                (render_children(props, children))
            }
        },
        _ => crate::html! {
            button
                type=(props.button_type)
                class=(classes)
                disabled[disabled_or_loading]
                s=[crate::html_spread::spread_rendered_opt(crate::html_spread::override_attributes(&attrs, extra))]
            {
                (render_children(props, children))
            }
        },
    }
}

#[must_use]
/// Renders button markup.
pub fn Button(props: &ButtonProps, children: Markup) -> Markup {
    render_button_with_classes(props, "", "", &[], children)
}
/// Render borrowed attributes through the same button output writer.
#[must_use]
pub fn ButtonWithAttributes(
    props: &ButtonProps,
    extra: &[(&str, &dyn maud::Render)],
    children: Markup,
) -> Markup {
    render_button_with_classes(props, "", "", extra, children)
}

/// Renders `ButtonWithIcon` with an optional prefix class before `props.class` without cloning props.
pub(crate) fn render_button_with_icon_and_prefix(
    props: &ButtonProps,
    prefix_class: &str,
    icon_position: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    let width_class = if props.full_width { "w-full" } else { "" };
    let class_parts = [
        "inline-flex items-center justify-center gap-2 whitespace-nowrap font-medium transition-all duration-150 ease-out cursor-pointer select-none focus-visible:outline-2 focus-visible:outline-ring focus-visible:outline-offset-2 disabled:pointer-events-none disabled:opacity-50 active:scale-[0.98]",
        shared::button_variant_classes(props.variant),
        shared::button_size_classes(props.size),
        width_class,
        prefix_class,
        props.class.as_str(),
    ];
    let attrs = &props.attributes;
    let disabled_or_loading = props.disabled || props.loading;
    html! {
        button
            type=(props.button_type)
            class=(shared::render_classes(&class_parts))
            disabled[disabled_or_loading]
            aria-label=[shared::attr_or(attrs, "aria-label", &props.aria_label)]
            aria-describedby=[shared::attr_or(attrs, "aria-describedby", &props.aria_described_by)]
            aria-pressed=[shared::attr_or(attrs, "aria-pressed", &props.aria_pressed)]
            aria-busy=[if props.loading { Some("true") } else { shared::attr_value(attrs, "aria-busy") }]
            title=[shared::attr_value(attrs, "title")]
            id=[shared::attr_value(attrs, "id")]
            data-on:click=[shared::attr_value(attrs, "data-on:click")]
            data-on:change=[shared::attr_value(attrs, "data-on:change")]
            data-on:submit=[shared::attr_value(attrs, "data-on:submit")]
            data-on:input=[shared::attr_value(attrs, "data-on:input")]
            data-on:load=[shared::attr_value(attrs, "data-on:load")]
            data-on:click__outside=[shared::attr_value(attrs, "data-on:click__outside")]
            data-bind=[shared::attr_value(attrs, "data-bind")]
            data-show=[shared::attr_value(attrs, "data-show")]
            data-text=[shared::attr_value(attrs, "data-text")]
            data-signals=[shared::attr_value(attrs, "data-signals")]
            data-init=[shared::attr_value(attrs, "data-init")]
        {
            @if props.loading {
                (loadingSpinner())
            } @else if icon_position == "left" {
                span class="button-icon-left" { (children) }
            }
            span class="button-content" { (children) }
            @if !props.loading && icon_position == "right" {
                span class="button-icon-right" { (children) }
            }
        }
    }
}

#[must_use]
/// Renders button with icon markup. Initializes the client-side signals used by its bindings. Emits client-side event bindings for its controls.
pub fn ButtonWithIcon(
    props: &ButtonProps,
    icon_position: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    render_button_with_icon_and_prefix(props, "", icon_position, children)
}

#[must_use]
/// Computes icon button content for the component's markup or client-side bindings.
pub fn iconButtonContent(loading: bool, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children = children.borrow();
    html! {
        @if loading {
            (loadingSpinner())
        } @else {
            (children)
        }
    }
}

/// Renders `IconButton` with an optional prefix class before `props.class` without cloning props.
pub(crate) fn render_icon_button_with_prefix(
    props: &ButtonProps,
    prefix_class: &str,
    children: Markup,
) -> Markup {
    render_button_with_classes(
        props,
        prefix_class,
        "aspect-square p-0",
        &[],
        iconButtonContent(props.loading, children),
    )
}

#[must_use]
/// Renders icon button markup.
pub fn IconButton(props: &ButtonProps, children: Markup) -> Markup {
    render_icon_button_with_prefix(props, "", children)
}

#[must_use]
/// Renders primary button markup. Selects the `VARIANT_PRIMARY` visual variant.
pub fn PrimaryButton(class: impl Into<String>, children: Markup) -> Markup {
    Button(
        &ButtonProps::default()
            .with_variant(shared::VARIANT_PRIMARY)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders secondary button markup. Selects the `VARIANT_SECONDARY` visual variant.
pub fn SecondaryButton(class: impl Into<String>, children: Markup) -> Markup {
    Button(
        &ButtonProps::default()
            .with_variant(shared::VARIANT_SECONDARY)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders destructive button markup. Selects the `VARIANT_DESTRUCTIVE` visual variant.
pub fn DestructiveButton(class: impl Into<String>, children: Markup) -> Markup {
    Button(
        &ButtonProps::default()
            .with_variant(shared::VARIANT_DESTRUCTIVE)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders ghost button markup. Selects the `VARIANT_GHOST` visual variant.
pub fn GhostButton(class: impl Into<String>, children: Markup) -> Markup {
    Button(
        &ButtonProps::default()
            .with_variant(shared::VARIANT_GHOST)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders outline button markup. Selects the `VARIANT_OUTLINE` visual variant.
pub fn OutlineButton(class: impl Into<String>, children: Markup) -> Markup {
    Button(
        &ButtonProps::default()
            .with_variant(shared::VARIANT_OUTLINE)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders link button markup. Selects the `VARIANT_LINK` visual variant.
pub fn LinkButton(class: impl Into<String>, children: Markup) -> Markup {
    Button(
        &ButtonProps::default()
            .with_variant(shared::VARIANT_LINK)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders simple button markup. Selects the `variant` visual variant.
pub fn SimpleButton(label: &str, variant: &'static str, class: impl Into<String>) -> Markup {
    Button(
        &ButtonProps::default()
            .with_variant(variant)
            .with_class(class),
        html! { (label) },
    )
}

#[must_use]
/// Renders loading button markup.
pub fn LoadingButton(label: &str, is_loading: bool, class: impl Into<String>) -> Markup {
    Button(
        &ButtonProps::default()
            .with_loading(is_loading)
            .with_class(class),
        html! { (label) },
    )
}

#[must_use]
/// Renders submit button markup. Selects the `VARIANT_PRIMARY` visual variant. Uses native `type="submit"` behavior.
pub fn SubmitButton(label: &str, class: impl Into<String>) -> Markup {
    Button(
        &ButtonProps::default()
            .with_type("submit")
            .with_variant(shared::VARIANT_PRIMARY)
            .with_class(class),
        html! { (label) },
    )
}

#[must_use]
/// Renders full width button markup. Selects the `variant` visual variant.
pub fn FullWidthButton(label: &str, variant: &'static str, class: impl Into<String>) -> Markup {
    Button(
        &ButtonProps::default()
            .with_variant(variant)
            .with_full_width(true)
            .with_class(class),
        html! { (label) },
    )
}

#[must_use]
/// Renders anchor button markup. Selects the `variant` visual variant.
pub fn AnchorButton(
    href: impl Into<String>,
    variant: &'static str,
    class: impl Into<String>,
    children: Markup,
) -> Markup {
    Button(
        &ButtonProps::default()
            .with_as(shared::ELEMENT_A)
            .with_href(href)
            .with_variant(variant)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders primary anchor button markup. Selects the `VARIANT_PRIMARY` visual variant.
pub fn PrimaryAnchorButton(
    href: impl Into<String>,
    class: impl Into<String>,
    children: Markup,
) -> Markup {
    Button(
        &ButtonProps::default()
            .with_as(shared::ELEMENT_A)
            .with_href(href)
            .with_variant(shared::VARIANT_PRIMARY)
            .with_class(class),
        children,
    )
}

#[must_use]
/// Renders secondary anchor button markup. Selects the `VARIANT_SECONDARY` visual variant.
pub fn SecondaryAnchorButton(
    href: impl Into<String>,
    class: impl Into<String>,
    children: Markup,
) -> Markup {
    Button(
        &ButtonProps::default()
            .with_as(shared::ELEMENT_A)
            .with_href(href)
            .with_variant(shared::VARIANT_SECONDARY)
            .with_class(class),
        children,
    )
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    /// Supported variants exercised by the rendering contract checks.
    const VARIANTS: &[&str] = &[
        shared::VARIANT_DEFAULT,
        shared::VARIANT_PRIMARY,
        shared::VARIANT_SECONDARY,
        shared::VARIANT_DESTRUCTIVE,
        shared::VARIANT_SUCCESS,
        shared::VARIANT_WARNING,
        shared::VARIANT_INFO,
        shared::VARIANT_GHOST,
        shared::VARIANT_OUTLINE,
        shared::VARIANT_LINK,
    ];
    /// Supported sizes exercised by the rendering contract checks.
    const SIZES: &[&str] = &[
        shared::SIZE_XS,
        shared::SIZE_SM,
        shared::SIZE_MD,
        shared::SIZE_LG,
        shared::SIZE_XL,
    ];

    #[test]
    /// Verifies default props match templ defaults.
    fn default_props_match_templ_defaults() {
        let props = ButtonProps::default();
        assert_eq!(props.as_element, shared::ELEMENT_BUTTON);
        assert_eq!(props.variant, shared::VARIANT_DEFAULT);
        assert_eq!(props.size, shared::SIZE_MD);
        assert_eq!(props.button_type, "button");
        assert!(!props.disabled);
        assert!(!props.loading);
    }

    #[test]
    /// Verifies build classes covers all variant size width combinations.
    fn build_classes_covers_all_variant_size_width_combinations() {
        for &variant in VARIANTS {
            for &size in SIZES {
                for full_width in [false, true] {
                    let classes = ButtonProps::default()
                        .with_variant(variant)
                        .with_size(size)
                        .with_full_width(full_width)
                        .with_class("custom")
                        .build_classes();

                    assert!(classes.contains(shared::button_variant_classes(variant)));
                    assert!(classes.contains(shared::button_size_classes(size)));
                    assert!(classes.contains("custom"));
                    assert_eq!(classes.contains("w-full"), full_width);
                }
            }
        }
    }

    #[test]
    /// Verifies build attributes covers aria and loading variations.
    fn build_attributes_covers_aria_and_loading_variations() {
        let attrs = ButtonProps::default()
            .with_attribute("data-on:click", "$open = true")
            .with_aria_label("Open")
            .with_aria_described_by("hint")
            .with_aria_pressed("mixed")
            .with_loading(true)
            .build_attributes();

        assert_eq!(
            attrs.get("data-on:click"),
            Some(&"$open = true".to_string())
        );
        assert_eq!(attrs.get("aria-label"), Some(&"Open".to_string()));
        assert_eq!(attrs.get("aria-describedby"), Some(&"hint".to_string()));
        assert_eq!(attrs.get("aria-pressed"), Some(&"mixed".to_string()));
        assert_eq!(attrs.get("aria-busy"), Some(&"true".to_string()));
    }

    #[test]
    /// Verifies renders all polymorphic elements and disabled loading states.
    fn renders_all_polymorphic_elements_and_disabled_loading_states() {
        for as_element in [
            shared::ELEMENT_BUTTON,
            shared::ELEMENT_A,
            shared::ELEMENT_SPAN,
            shared::ELEMENT_DIV,
        ] {
            for disabled in [false, true] {
                for loading in [false, true] {
                    let html = Button(
                        &ButtonProps::default()
                            .with_as(as_element)
                            .with_href("/go")
                            .with_disabled(disabled)
                            .with_loading(loading),
                        html! { "Action" },
                    )
                    .into_string();

                    match as_element {
                        shared::ELEMENT_A => assert!(html.starts_with("<a ")),
                        shared::ELEMENT_SPAN => assert!(html.starts_with("<span ")),
                        shared::ELEMENT_DIV => assert!(html.starts_with("<div ")),
                        _ => assert!(html.starts_with("<button ")),
                    }
                    if disabled || loading {
                        let has_disabled_attr = html.contains(" disabled");
                        let has_aria_disabled_attr = html.contains("aria-disabled");
                        assert_ne!(
                            (has_disabled_attr as u8) + (has_aria_disabled_attr as u8),
                            0
                        );
                    }
                    if loading {
                        assert!(html.contains("Loading..."));
                    }
                }
            }
        }
    }

    #[test]
    /// Verifies convenience buttons render expected variants.
    fn convenience_buttons_render_expected_variants() {
        assert!(
            PrimaryButton("", html! { "Save" })
                .into_string()
                .contains("btn-primary-gradient")
        );
        assert!(
            SecondaryButton("", html! { "More" })
                .into_string()
                .contains("bg-secondary")
        );
        assert!(
            DestructiveButton("", html! { "Delete" })
                .into_string()
                .contains("bg-destructive")
        );
        assert!(
            GhostButton("", html! { "Ghost" })
                .into_string()
                .contains("hover:bg-muted")
        );
        assert!(
            OutlineButton("", html! { "Outline" })
                .into_string()
                .contains("border-border")
        );
        assert!(
            LinkButton("", html! { "Link" })
                .into_string()
                .contains("btn-link-underline")
        );
        assert!(
            SubmitButton("Submit", "")
                .into_string()
                .contains(r#"type="submit""#)
        );
        assert!(
            FullWidthButton("Full", shared::VARIANT_PRIMARY, "")
                .into_string()
                .contains("w-full")
        );
    }

    #[test]
    /// Verifies anchor buttons render links.
    fn anchor_buttons_render_links() {
        let primary = PrimaryAnchorButton("/primary", "", html! { "Primary" }).into_string();
        let secondary =
            SecondaryAnchorButton("/secondary", "", html! { "Secondary" }).into_string();
        let custom =
            AnchorButton("/custom", shared::VARIANT_GHOST, "", html! { "Custom" }).into_string();

        assert!(primary.starts_with(r#"<a href="/primary""#));
        assert!(secondary.starts_with(r#"<a href="/secondary""#));
        assert!(custom.starts_with(r#"<a href="/custom""#));
        assert!(custom.contains("hover:bg-muted"));
    }

    #[test]
    /// Verifies renders maud escaped attributes and datastar colon names.
    fn renders_maud_escaped_attributes_and_datastar_colon_names() {
        let html = Button(
            &ButtonProps::default()
                .with_attribute("title", r#""Quoted" & <safe>"#)
                .with_attribute("data-on:click", "$open = true")
                .with_attribute("data-on:load__interval.1000ms", "@get('/tick')")
                .with_attribute("data-bind", "query")
                .with_aria_label("Open"),
            html! { "<Save>" },
        )
        .into_string();

        assert!(html.contains(r#"title="&quot;Quoted&quot; &amp; &lt;safe&gt;""#));
        assert!(html.contains(r#"data-on:click="$open = true""#));
        assert!(html.contains(r#"data-on:load__interval.1000ms="@get('/tick')""#));
        assert!(html.contains(r#"data-bind="query""#));
        assert!(html.contains(r#"aria-label="Open""#));
        assert!(html.contains("&lt;Save&gt;"));
        assert!(!html.contains("data-on-click"));
    }

    #[test]
    /// Verifies icon button helpers and simple variants render actual html.
    fn icon_button_helpers_and_simple_variants_render_actual_html() {
        let left = ButtonWithIcon(
            &ButtonProps::default()
                .with_attribute("id", "left")
                .with_attribute("data-on:click", "$left = true"),
            "left",
            html! { "Icon" },
        )
        .into_string();
        assert!(left.starts_with(r#"<button type="button" class=""#));
        assert!(left.contains(r#"id="left""#));
        assert!(left.contains(r#"data-on:click="$left = true""#));
        assert!(left.contains(r#"<span class="button-icon-left">Icon</span>"#));
        assert!(left.contains(r#"<span class="button-content">Icon</span>"#));

        let right =
            ButtonWithIcon(&ButtonProps::default(), "right", html! { "<Icon>" }).into_string();
        assert!(right.contains(r#"<span class="button-content">&lt;Icon&gt;</span>"#));
        assert!(right.contains(r#"<span class="button-icon-right">&lt;Icon&gt;</span>"#));

        let loading = ButtonWithIcon(&ButtonProps::default().with_loading(true), "left", html! {})
            .into_string();
        assert!(loading.contains(r#"aria-busy="true""#));
        assert!(loading.contains("Loading..."));
        assert!(!loading.contains("button-icon-left"));

        assert_eq!(
            iconButtonContent(false, html! { "<Glyph>" }).into_string(),
            "&lt;Glyph&gt;"
        );
        assert!(
            iconButtonContent(true, html! {})
                .into_string()
                .contains("Loading...")
        );

        let icon_button = IconButton(
            &ButtonProps::default()
                .with_aria_label("Settings")
                .with_attribute("data-testid", "settings"),
            html! { "S" },
        )
        .into_string();
        assert!(icon_button.contains("aspect-square p-0"));
        assert!(icon_button.contains(r#"aria-label="Settings""#));
        assert!(icon_button.contains(">S</button>"));

        let simple = SimpleButton("<Save>", shared::VARIANT_INFO, "info").into_string();
        assert!(simple.contains("bg-info"));
        assert!(simple.contains("info"));
        assert!(simple.contains("&lt;Save&gt;"));

        let idle = LoadingButton("Load", false, "idle").into_string();
        assert!(idle.contains(">Load</button>"));
        assert!(!idle.contains("Loading..."));
        let busy = LoadingButton("Load", true, "busy").into_string();
        assert!(busy.contains("busy"));
        assert!(busy.contains("Loading..."));
    }
}

/// Compose a decorative leading icon using the canonical button renderer.
#[must_use]
pub fn ButtonWithLeadingIcon(
    props: &ButtonProps,
    icon: impl std::borrow::Borrow<Markup>,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let icon = icon.borrow();
    let children = children.borrow();
    Button(
        props,
        html! {span class="inline-flex shrink-0" aria-hidden="true" {(icon)}span {(children)}},
    )
}
/// Compose a decorative trailing icon using the canonical button renderer.
#[must_use]
pub fn ButtonWithTrailingIcon(
    props: &ButtonProps,
    icon: impl std::borrow::Borrow<Markup>,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let icon = icon.borrow();
    let children = children.borrow();
    Button(
        props,
        html! {span {(children)}span class="inline-flex shrink-0" aria-hidden="true" {(icon)}},
    )
}
