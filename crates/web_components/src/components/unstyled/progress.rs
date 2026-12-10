//! Progress markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "progress",
        name: "Progress",
    },
    ComponentInfo {
        family: "unstyled",
        module: "progress",
        name: "ProgressWithLabel",
    },
    ComponentInfo {
        family: "unstyled",
        module: "progress",
        name: "CircularProgress",
    },
    ComponentInfo {
        family: "unstyled",
        module: "progress",
        name: "PrimaryProgress",
    },
    ComponentInfo {
        family: "unstyled",
        module: "progress",
        name: "SuccessProgress",
    },
    ComponentInfo {
        family: "unstyled",
        module: "progress",
        name: "WarningProgress",
    },
    ComponentInfo {
        family: "unstyled",
        module: "progress",
        name: "InfoProgress",
    },
    ComponentInfo {
        family: "unstyled",
        module: "progress",
        name: "IndeterminateProgress",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering progress markup.
pub struct ProgressProps {
    /// Current value used to render the component.
    pub value: i32,
    /// Upper bound used by the control or value calculation.
    pub max: i32,
    /// Whether progress is shown without a known completion percentage.
    pub indeterminate: bool,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Visual variant token used to choose colors and emphasis.
    pub variant: &'static str,
    /// Whether to display label.
    pub show_label: bool,
    /// Visible label displayed alongside the component's value or control.
    pub label: String,
    /// Whether animation classes are applied to the rendered indicator.
    pub animated: bool,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// IDs of elements that provide an accessible description.
    pub aria_described_by: String,
}

impl Default for ProgressProps {
    /// Creates the initial property values with `value = 0`, `indeterminate = false`, `size = shared::SIZE_MD`, `variant = shared::VARIANT_PRIMARY`, `show_label = false`.
    fn default() -> Self {
        Self {
            value: 0,
            max: 100,
            indeterminate: false,
            size: shared::SIZE_MD,
            variant: shared::VARIANT_PRIMARY,
            show_label: false,
            label: String::new(),
            animated: false,
            class: String::new(),
            attributes: BTreeMap::new(),
            aria_label: String::new(),
            aria_described_by: String::new(),
        }
    }
}

impl ProgressProps {
    #[must_use]
    /// Sets `value` and returns the updated properties. Current value used to render the component.
    pub const fn with_value(mut self, value: i32) -> Self {
        self.value = value;
        self
    }

    #[must_use]
    /// Sets `max` and returns the updated properties. Upper bound used by the control or value calculation.
    pub const fn with_max(mut self, max: i32) -> Self {
        self.max = max;
        self
    }

    #[must_use]
    /// Sets `indeterminate` and returns the updated properties. Whether progress is shown without a known completion percentage.
    pub const fn with_indeterminate(mut self, indeterminate: bool) -> Self {
        self.indeterminate = indeterminate;
        self
    }

    #[must_use]
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, size: &'static str) -> Self {
        self.size = size;
        self
    }

    #[must_use]
    /// Sets `variant` and returns the updated properties. Visual variant token used to choose colors and emphasis.
    pub const fn with_variant(mut self, variant: &'static str) -> Self {
        self.variant = variant;
        self
    }

    #[must_use]
    /// Sets `show_label` and returns the updated properties.
    pub const fn with_show_label(mut self, show_label: bool) -> Self {
        self.show_label = show_label;
        self
    }

    #[must_use]
    /// Sets `label` and returns the updated properties. Visible label displayed alongside the component's value or control.
    pub fn with_label(mut self, label: impl Into<String>) -> Self {
        self.label = label.into();
        self
    }

    #[must_use]
    /// Sets `animated` and returns the updated properties. Whether animation classes are applied to the rendered indicator.
    pub const fn with_animated(mut self, animated: bool) -> Self {
        self.animated = animated;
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
    pub fn with_aria_label(mut self, aria_label: impl Into<String>) -> Self {
        self.aria_label = aria_label.into();
        self
    }

    #[must_use]
    /// Sets `aria_described_by` and returns the updated properties. IDs of elements that provide an accessible description.
    pub fn with_aria_described_by(mut self, aria_described_by: impl Into<String>) -> Self {
        self.aria_described_by = aria_described_by.into();
        self
    }

    #[must_use]
    /// Computes container classes from `size`, `class`.
    pub fn build_container_classes(&self) -> String {
        shared::build_classes(&[
            "w-full overflow-hidden bg-muted rounded-full",
            shared::progress_size_classes(self.size),
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Computes bar classes from `variant`, `animated`, `indeterminate`.
    pub fn build_bar_classes(&self) -> String {
        shared::build_classes(&[
            "h-full transition-all duration-300 ease-in-out",
            shared::progress_variant_classes(self.variant),
            if self.animated { "animate-pulse" } else { "" },
            if self.indeterminate {
                "animate-progress-indeterminate"
            } else {
                ""
            },
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        attrs.insert("role".to_string(), "progressbar".to_string());
        if !self.indeterminate {
            attrs.insert("aria-valuenow".to_string(), self.value.to_string());
            attrs.insert("aria-valuemin".to_string(), "0".to_string());
            attrs.insert("aria-valuemax".to_string(), self.max.to_string());
        }
        if !self.aria_label.is_empty() {
            attrs.insert("aria-label".to_string(), self.aria_label.clone());
        }
        if !self.aria_described_by.is_empty() {
            attrs.insert(
                "aria-describedby".to_string(),
                self.aria_described_by.clone(),
            );
        }
        attrs
    }

    #[must_use]
    /// Returns percentage for the current component configuration.
    pub fn get_percentage(&self) -> i32 {
        if self.max == 0 {
            return 0;
        }
        ((self.value * 100) / self.max).clamp(0, 100)
    }

    #[must_use]
    /// Returns label text for the current component configuration.
    pub fn get_label_text(&self) -> String {
        if !self.label.is_empty() {
            return self.label.clone();
        }
        if self.indeterminate {
            return shared::default_strings().loading_text.to_string();
        }
        format!("{}%", self.get_percentage())
    }
}

#[must_use]
/// Computes get size class for the component's markup or client-side bindings.
pub fn getSizeClass(size: &str) -> &'static str {
    match size {
        shared::SIZE_XS => "h-4 w-4",
        shared::SIZE_SM => "h-6 w-6",
        shared::SIZE_LG => "h-10 w-10",
        shared::SIZE_XL => "h-12 w-12",
        _ => "h-8 w-8",
    }
}

/// Renders either a numeric ARIA bound or a fallback attribute value without allocating.
enum AriaBound<'a> {
    /// Numeric value rendered directly.
    Int(i32),
    /// Borrowed custom attribute value.
    Str(&'a str),
}

impl maud::Render for AriaBound<'_> {
    fn render_to(&self, output: &mut String) {
        match *self {
            Self::Int(value) => value.render_to(output),
            Self::Str(value) => value.render_to(output),
        }
    }
}

#[must_use]
/// Renders progress markup with an explicit label toggle and optional extra classes appended.
pub(crate) fn render_progress_with_extra_class(
    props: &ProgressProps,
    show_label: bool,
    extra_class: &str,
) -> Markup {
    let attrs = &props.attributes;
    let percentage = if props.indeterminate {
        100
    } else {
        props.get_percentage()
    };
    let aria_valuenow = if props.indeterminate {
        shared::attr_value(attrs, "aria-valuenow").map(AriaBound::Str)
    } else {
        Some(AriaBound::Int(props.value))
    };
    let aria_valuemin = if props.indeterminate {
        shared::attr_value(attrs, "aria-valuemin")
    } else {
        Some("0")
    };
    let aria_valuemax = if props.indeterminate {
        shared::attr_value(attrs, "aria-valuemax").map(AriaBound::Str)
    } else {
        Some(AriaBound::Int(props.max))
    };
    html! {
        div class="w-full" {
            @if show_label {
                div class="flex justify-between items-center mb-1" {
                    span class="text-sm font-medium text-foreground" {
                        @if !props.label.is_empty() {
                            (&props.label)
                        } @else if props.indeterminate {
                            (shared::default_strings().loading_text)
                        } @else {
                            (percentage) "%"
                        }
                    }
                }
            }
            div
                class=(shared::render_classes(&[
                    "w-full overflow-hidden bg-muted rounded-full",
                    shared::progress_size_classes(props.size),
                    props.class.as_str(),
                    extra_class,
                ]))
                role="progressbar"
                aria-valuenow=[aria_valuenow]
                aria-valuemin=[aria_valuemin]
                aria-valuemax=[aria_valuemax]
                aria-label=[shared::attr_or(attrs, "aria-label", &props.aria_label)]
                aria-describedby=[shared::attr_or(attrs, "aria-describedby", &props.aria_described_by)]
                id=[shared::attr_value(attrs, "id")]
                title=[shared::attr_value(attrs, "title")]
            {
                div
                    class=(shared::render_classes(&[
                        "h-full transition-all duration-300 ease-in-out",
                        shared::progress_variant_classes(props.variant),
                        if props.animated { "animate-pulse" } else { "" },
                        if props.indeterminate {
                            "animate-progress-indeterminate"
                        } else {
                            ""
                        },
                    ]))
                    style=(maud::display(format_args!("width: {percentage}%")))
                {}
            }
        }
    }
}

#[must_use]
/// Renders progress markup.
pub fn Progress(props: &ProgressProps) -> Markup {
    render_progress_with_extra_class(props, props.show_label, "")
}

#[must_use]
/// Renders progress with label markup.
pub fn ProgressWithLabel(props: &ProgressProps) -> Markup {
    render_progress_with_extra_class(props, true, "")
}

#[must_use]
/// Renders circular progress markup.
pub fn CircularProgress(
    size: &'static str,
    variant: &'static str,
    class: impl Into<String>,
) -> Markup {
    let class = class.into();
    html! {
        div
            class=(shared::render_classes(&["inline-flex items-center justify-center", class.as_str()]))
            role="progressbar"
            aria-label=(shared::default_strings().progress_loading_aria_label)
        {
            svg class=(shared::render_classes(&["animate-spin", getSizeClass(size)])) fill="none" viewBox="0 0 24 24" {
                circle class="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" stroke-width="4" {}
                path class=(shared::progress_variant_classes(variant)) fill="currentColor" d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4zm2 5.291A7.962 7.962 0 014 12H0c0 3.042 1.135 5.824 3 7.938l3-2.647z" {}
            }
        }
    }
}

#[must_use]
/// Renders primary progress markup. Selects the `VARIANT_PRIMARY` visual variant.
pub fn PrimaryProgress(value: i32, max: i32, size: &'static str, show_label: bool) -> Markup {
    Progress(
        &ProgressProps::default()
            .with_value(value)
            .with_max(max)
            .with_size(size)
            .with_variant(shared::VARIANT_PRIMARY)
            .with_show_label(show_label),
    )
}

#[must_use]
/// Renders success progress markup. Selects the `VARIANT_SUCCESS` visual variant.
pub fn SuccessProgress(value: i32, max: i32, size: &'static str, show_label: bool) -> Markup {
    Progress(
        &ProgressProps::default()
            .with_value(value)
            .with_max(max)
            .with_size(size)
            .with_variant(shared::VARIANT_SUCCESS)
            .with_show_label(show_label),
    )
}

#[must_use]
/// Renders warning progress markup. Selects the `VARIANT_WARNING` visual variant.
pub fn WarningProgress(value: i32, max: i32, size: &'static str, show_label: bool) -> Markup {
    Progress(
        &ProgressProps::default()
            .with_value(value)
            .with_max(max)
            .with_size(size)
            .with_variant(shared::VARIANT_WARNING)
            .with_show_label(show_label),
    )
}

#[must_use]
/// Renders info progress markup. Selects the `VARIANT_INFO` visual variant.
pub fn InfoProgress(value: i32, max: i32, size: &'static str, show_label: bool) -> Markup {
    Progress(
        &ProgressProps::default()
            .with_value(value)
            .with_max(max)
            .with_size(size)
            .with_variant(shared::VARIANT_INFO)
            .with_show_label(show_label),
    )
}

#[must_use]
/// Renders indeterminate progress markup. Selects the `variant` visual variant.
pub fn IndeterminateProgress(size: &'static str, variant: &'static str) -> Markup {
    Progress(
        &ProgressProps::default()
            .with_indeterminate(true)
            .with_size(size)
            .with_variant(variant)
            .with_show_label(false),
    )
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    /// Supported sizes exercised by the rendering contract checks.
    const SIZES: &[(&str, &str, &str)] = &[
        (shared::SIZE_XS, "h-2", "h-4 w-4"),
        (shared::SIZE_SM, "h-1", "h-6 w-6"),
        (shared::SIZE_MD, "h-2", "h-8 w-8"),
        (shared::SIZE_LG, "h-4", "h-10 w-10"),
        (shared::SIZE_XL, "h-2", "h-12 w-12"),
    ];
    /// Supported variants exercised by the rendering contract checks.
    const VARIANTS: &[&str] = &[
        shared::VARIANT_PRIMARY,
        shared::VARIANT_SECONDARY,
        shared::VARIANT_DESTRUCTIVE,
        shared::VARIANT_SUCCESS,
        shared::VARIANT_WARNING,
        shared::VARIANT_INFO,
        "unknown",
    ];

    #[test]
    /// Verifies default props match go defaults.
    fn default_props_match_go_defaults() {
        let props = ProgressProps::default();
        assert_eq!(props.value, 0);
        assert_eq!(props.max, 100);
        assert!(!props.indeterminate);
        assert_eq!(props.size, shared::SIZE_MD);
        assert_eq!(props.variant, shared::VARIANT_PRIMARY);
        assert!(!props.show_label);
    }

    #[test]
    /// Verifies helper methods cover sizes variants animated indeterminate and attrs.
    fn helper_methods_cover_sizes_variants_animated_indeterminate_and_attrs() {
        for &(size, container_size, circular_size) in SIZES {
            assert_eq!(getSizeClass(size), circular_size);
            for &variant in VARIANTS {
                for animated in [false, true] {
                    for indeterminate in [false, true] {
                        let props = ProgressProps::default()
                            .with_size(size)
                            .with_variant(variant)
                            .with_animated(animated)
                            .with_indeterminate(indeterminate)
                            .with_class("custom")
                            .with_attribute("title", "Progress")
                            .with_aria_label("Upload")
                            .with_aria_described_by("hint");
                        let container = props.build_container_classes();
                        assert!(container.contains("w-full overflow-hidden bg-muted rounded-full"));
                        assert!(container.contains(container_size));
                        assert!(container.contains("custom"));
                        let bar = props.build_bar_classes();
                        assert!(bar.contains("h-full transition-all duration-300 ease-in-out"));
                        assert!(bar.contains(shared::progress_variant_classes(variant)));
                        assert_eq!(bar.contains("animate-pulse"), animated);
                        assert_eq!(
                            bar.contains("animate-progress-indeterminate"),
                            indeterminate
                        );
                        let attrs = props.build_attributes();
                        assert_eq!(attrs.get("role"), Some(&"progressbar".to_string()));
                        assert_eq!(attrs.get("title"), Some(&"Progress".to_string()));
                        assert_eq!(attrs.get("aria-label"), Some(&"Upload".to_string()));
                        assert_eq!(attrs.get("aria-describedby"), Some(&"hint".to_string()));
                    }
                }
            }
        }
    }

    #[test]
    /// Verifies percentage and label text cover clamping zero max custom and indeterminate.
    fn percentage_and_label_text_cover_clamping_zero_max_custom_and_indeterminate() {
        assert_eq!(ProgressProps::default().with_value(50).get_percentage(), 50);
        assert_eq!(
            ProgressProps::default()
                .with_value(150)
                .with_max(100)
                .get_percentage(),
            100
        );
        assert_eq!(
            ProgressProps::default()
                .with_value(-10)
                .with_max(100)
                .get_percentage(),
            0
        );
        assert_eq!(ProgressProps::default().with_max(0).get_percentage(), 0);
        assert_eq!(
            ProgressProps::default().with_value(25).get_label_text(),
            "25%"
        );
        assert_eq!(
            ProgressProps::default()
                .with_label("Uploading")
                .get_label_text(),
            "Uploading"
        );
        assert_eq!(
            ProgressProps::default()
                .with_indeterminate(true)
                .get_label_text(),
            "Loading..."
        );
    }

    #[test]
    /// Verifies progress renders determinate and indeterminate html.
    fn progress_renders_determinate_and_indeterminate_html() {
        let determinate = Progress(
            &ProgressProps::default()
                .with_value(25)
                .with_max(50)
                .with_show_label(true)
                .with_attribute("title", "\"Progress\" & more"),
        )
        .into_string();
        assert!(determinate.starts_with(r#"<div class="w-full">"#));
        assert!(
            determinate.contains(r#"<span class="text-sm font-medium text-foreground">50%</span>"#)
        );
        assert!(determinate.contains(
            r#"role="progressbar" aria-valuenow="25" aria-valuemin="0" aria-valuemax="50""#
        ));
        assert!(determinate.contains(r#"title="&quot;Progress&quot; &amp; more""#));
        assert!(determinate.contains(r#"style="width: 50%""#));

        let indeterminate = Progress(
            &ProgressProps::default()
                .with_indeterminate(true)
                .with_show_label(true),
        )
        .into_string();
        assert!(indeterminate.contains(">Loading...</span>"));
        assert!(!indeterminate.contains("aria-valuenow"));
        assert!(indeterminate.contains("animate-progress-indeterminate"));
        assert!(indeterminate.contains(r#"style="width: 100%""#));
    }

    #[test]
    /// Verifies circular progress renders sizes variants and accessible label.
    fn circular_progress_renders_sizes_variants_and_accessible_label() {
        for &(size, _, circular_size) in SIZES {
            let html = CircularProgress(size, shared::VARIANT_SUCCESS, "spin").into_string();
            assert!(html.contains(r#"role="progressbar" aria-label="Loading""#));
            assert!(html.contains(circular_size));
            assert!(html.contains(shared::progress_variant_classes(shared::VARIANT_SUCCESS)));
            assert!(html.contains("spin"));
            assert!(html.contains(r#"<circle class="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" stroke-width="4"></circle>"#));
        }
    }

    #[test]
    /// Verifies convenience progress components render expected variants.
    fn convenience_progress_components_render_expected_variants() {
        assert!(
            PrimaryProgress(1, 2, shared::SIZE_MD, true)
                .into_string()
                .contains("bg-primary")
        );
        assert!(
            SuccessProgress(1, 2, shared::SIZE_MD, false)
                .into_string()
                .contains("bg-success")
        );
        assert!(
            WarningProgress(1, 2, shared::SIZE_MD, false)
                .into_string()
                .contains("bg-warning")
        );
        assert!(
            InfoProgress(1, 2, shared::SIZE_MD, false)
                .into_string()
                .contains("bg-info")
        );
        let indeterminate =
            IndeterminateProgress(shared::SIZE_LG, shared::VARIANT_DESTRUCTIVE).into_string();
        assert!(indeterminate.contains("animate-progress-indeterminate"));
        assert!(indeterminate.contains("bg-destructive"));
        assert!(indeterminate.contains("h-4"));
    }

    #[test]
    /// Verifies progress with label forces label on.
    fn progress_with_label_forces_label_on() {
        let html = ProgressWithLabel(&ProgressProps::default().with_value(10)).into_string();
        assert!(html.contains(">10%</span>"));
    }
}
