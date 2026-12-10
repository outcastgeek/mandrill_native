//! Themetoggle markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Client expression that switches the theme, persists the selection, and updates the document.
const TOGGLE_SCRIPT: &str = "document.documentElement.classList.toggle('dark'); localStorage.setItem('theme', document.documentElement.classList.contains('dark') ? 'dark' : 'light')";

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "themetoggle",
        name: "ThemeToggleButton",
    },
    ComponentInfo {
        family: "unstyled",
        module: "themetoggle",
        name: "SimpleThemeToggle",
    },
    ComponentInfo {
        family: "unstyled",
        module: "themetoggle",
        name: "ThemeToggleWithLabel",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering theme toggle button markup.
pub struct ThemeToggleButtonProps {
    /// Theme name used to choose the current toggle state.
    pub current_theme: String,
    /// Whether to display label.
    pub show_label: bool,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Label toggle used when rendering this component.
    pub label_toggle: String,
    /// Label switch light used when rendering this component.
    pub label_switch_light: String,
    /// Label switch dark used when rendering this component.
    pub label_switch_dark: String,
}

impl Default for ThemeToggleButtonProps {
    /// Creates the initial property values with `show_label = false`, `size = shared::SIZE_MD`.
    fn default() -> Self {
        Self {
            current_theme: "system".to_string(),
            show_label: false,
            size: shared::SIZE_MD,
            class: String::new(),
            attributes: BTreeMap::new(),
            label_toggle: String::new(),
            label_switch_light: String::new(),
            label_switch_dark: String::new(),
        }
    }
}

impl ThemeToggleButtonProps {
    #[must_use]
    /// Sets `current_theme` and returns the updated properties. Theme name used to choose the current toggle state.
    pub fn with_current_theme(mut self, value: impl Into<String>) -> Self {
        self.current_theme = value.into();
        self
    }

    #[must_use]
    /// Sets `show_label` and returns the updated properties.
    pub const fn with_show_label(mut self, value: bool) -> Self {
        self.show_label = value;
        self
    }

    #[must_use]
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, value: &'static str) -> Self {
        self.size = value;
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
    /// Sets `label_toggle` and returns the updated properties.
    pub fn with_label_toggle(mut self, value: impl Into<String>) -> Self {
        self.label_toggle = value.into();
        self
    }

    #[must_use]
    /// Sets `label_switch_light` and returns the updated properties.
    pub fn with_label_switch_light(mut self, value: impl Into<String>) -> Self {
        self.label_switch_light = value.into();
        self
    }

    #[must_use]
    /// Sets `label_switch_dark` and returns the updated properties.
    pub fn with_label_switch_dark(mut self, value: impl Into<String>) -> Self {
        self.label_switch_dark = value.into();
        self
    }

    #[must_use]
    /// Computes classes from `size`, `class`.
    pub fn build_classes(&self) -> String {
        let size_class = match self.size {
            shared::SIZE_SM => "h-8 w-8",
            shared::SIZE_LG => "h-12 w-12",
            _ => "h-10 w-10",
        };
        shared::build_classes(&[
            "inline-flex items-center justify-center rounded-md transition-colors duration-150 hover:bg-accent hover:text-accent-foreground focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring",
            size_class,
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }

    #[must_use]
    /// Reports whether dark for the current configuration.
    pub fn is_dark(&self) -> bool {
        self.current_theme == "dark"
    }

    #[must_use]
    /// Reports whether light for the current configuration.
    pub fn is_light(&self) -> bool {
        self.current_theme == "light"
    }
}

#[must_use]
/// Computes get sun icon class for the component's markup or client-side bindings.
pub const fn getSunIconClass(is_dark: bool) -> &'static str {
    if is_dark {
        "rotate-0 scale-100 transition-all dark:rotate-0 dark:scale-100"
    } else {
        "rotate-90 scale-0 absolute transition-all dark:rotate-0 dark:scale-100"
    }
}

#[must_use]
/// Computes get moon icon class for the component's markup or client-side bindings.
pub const fn getMoonIconClass(_is_light: bool) -> &'static str {
    "rotate-0 scale-100 transition-all dark:rotate-90 dark:scale-0 dark:absolute"
}

#[must_use]
/// Returns aria label for the current component configuration.
pub fn resolveAriaLabel(props: &ThemeToggleButtonProps) -> String {
    match props.current_theme.as_str() {
        "dark" => {
            if props.label_switch_light.is_empty() {
                "Switch to light mode".to_string()
            } else {
                props.label_switch_light.clone()
            }
        }
        "light" => {
            if props.label_switch_dark.is_empty() {
                "Switch to dark mode".to_string()
            } else {
                props.label_switch_dark.clone()
            }
        }
        _ => {
            if props.label_toggle.is_empty() {
                "Toggle theme".to_string()
            } else {
                props.label_toggle.clone()
            }
        }
    }
}

#[must_use]
/// Returns theme label for the current component configuration.
pub fn resolveThemeLabel(props: &ThemeToggleButtonProps) -> &'static str {
    match props.current_theme.as_str() {
        "dark" => "Dark",
        "light" => "Light",
        _ => "System",
    }
}

/// Computes sun icon for the component's markup or client-side bindings.
fn sun_icon(props: &ThemeToggleButtonProps) -> Markup {
    html! {
        svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" class=(getSunIconClass(props.is_dark())) {
            circle cx="12" cy="12" r="4" {}
            path d="M12 2v2" {}
            path d="M12 20v2" {}
            path d="m4.93 4.93 1.41 1.41" {}
            path d="m17.66 17.66 1.41 1.41" {}
            path d="M2 12h2" {}
            path d="M20 12h2" {}
            path d="m6.34 17.66-1.41 1.41" {}
            path d="m19.07 4.93-1.41 1.41" {}
        }
    }
}

/// Computes moon icon for the component's markup or client-side bindings.
fn moon_icon(props: &ThemeToggleButtonProps) -> Markup {
    html! {
        svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" class=(getMoonIconClass(props.is_light())) {
            path d="M12 3a6 6 0 0 0 9 9 9 9 0 1 1-9-9Z" {}
        }
    }
}

/// Returns the resolved ARIA label as a borrowed string without allocating.
fn aria_label_str(props: &ThemeToggleButtonProps) -> &str {
    match props.current_theme.as_str() {
        "dark" => {
            if props.label_switch_light.is_empty() {
                "Switch to light mode"
            } else {
                props.label_switch_light.as_str()
            }
        }
        "light" => {
            if props.label_switch_dark.is_empty() {
                "Switch to dark mode"
            } else {
                props.label_switch_dark.as_str()
            }
        }
        _ => {
            if props.label_toggle.is_empty() {
                "Toggle theme"
            } else {
                props.label_toggle.as_str()
            }
        }
    }
}

#[must_use]
/// Renders theme toggle button markup with optional extra classes appended.
pub(crate) fn render_theme_toggle_button_with_extra_class(
    props: &ThemeToggleButtonProps,
    extra_class: &str,
) -> Markup {
    let attrs = &props.attributes;
    let size_class = match props.size {
        shared::SIZE_SM => "h-8 w-8",
        shared::SIZE_LG => "h-12 w-12",
        _ => "h-10 w-10",
    };
    html! {
        button
            type="button"
            class=(shared::render_classes(&[
                "inline-flex items-center justify-center rounded-md transition-colors duration-150 hover:bg-accent hover:text-accent-foreground focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring",
                size_class,
                props.class.as_str(),
                extra_class,
            ]))
            aria-label=(aria_label_str(props))
            data-theme-toggle=""
            data-current-theme=(&props.current_theme)
            data-on:click=(TOGGLE_SCRIPT)
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (sun_icon(props))
            (moon_icon(props))
            @if props.show_label {
                span class="ml-2 text-sm" {
                    (resolveThemeLabel(props))
                }
            }
        }
    }
}

#[must_use]
/// Renders theme toggle button markup. Emits client-side event bindings for its controls.
pub fn ThemeToggleButton(props: &ThemeToggleButtonProps) -> Markup {
    render_theme_toggle_button_with_extra_class(props, "")
}

#[must_use]
/// Renders simple theme toggle markup.
pub fn SimpleThemeToggle(class: &str) -> Markup {
    ThemeToggleButton(&ThemeToggleButtonProps::default().with_class(class))
}

#[must_use]
/// Renders theme toggle with label markup.
pub fn ThemeToggleWithLabel(current_theme: &str, class: &str) -> Markup {
    ThemeToggleButton(
        &ThemeToggleButtonProps::default()
            .with_current_theme(current_theme)
            .with_show_label(true)
            .with_class(class),
    )
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies helpers cover defaults sizes icon classes labels and attrs.
    fn helpers_cover_defaults_sizes_icon_classes_labels_and_attrs() {
        let props = ThemeToggleButtonProps::default();
        assert_eq!(props.current_theme, "system");
        assert!(!props.show_label);
        assert_eq!(props.size, shared::SIZE_MD);
        assert_eq!(
            props.build_classes(),
            "inline-flex items-center justify-center rounded-md transition-colors duration-150 hover:bg-accent hover:text-accent-foreground focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring h-10 w-10"
        );
        assert_eq!(
            ThemeToggleButtonProps::default()
                .with_size(shared::SIZE_SM)
                .with_class("custom")
                .build_classes(),
            "inline-flex items-center justify-center rounded-md transition-colors duration-150 hover:bg-accent hover:text-accent-foreground focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring h-8 w-8 custom"
        );
        assert!(
            ThemeToggleButtonProps::default()
                .with_current_theme("dark")
                .is_dark()
        );
        assert!(
            ThemeToggleButtonProps::default()
                .with_current_theme("light")
                .is_light()
        );
        assert_eq!(
            getSunIconClass(true),
            "rotate-0 scale-100 transition-all dark:rotate-0 dark:scale-100"
        );
        assert_eq!(
            getSunIconClass(false),
            "rotate-90 scale-0 absolute transition-all dark:rotate-0 dark:scale-100"
        );
        assert_eq!(
            getMoonIconClass(true),
            "rotate-0 scale-100 transition-all dark:rotate-90 dark:scale-0 dark:absolute"
        );
        assert_eq!(resolveAriaLabel(&props), "Toggle theme");
        assert_eq!(
            resolveAriaLabel(&ThemeToggleButtonProps::default().with_current_theme("dark")),
            "Switch to light mode"
        );
        assert_eq!(
            resolveAriaLabel(&ThemeToggleButtonProps::default().with_current_theme("light")),
            "Switch to dark mode"
        );
        assert_eq!(
            resolveAriaLabel(&ThemeToggleButtonProps::default().with_label_toggle("Toggle")),
            "Toggle"
        );
        assert_eq!(
            resolveAriaLabel(
                &ThemeToggleButtonProps::default()
                    .with_current_theme("dark")
                    .with_label_switch_light("Light please")
            ),
            "Light please"
        );
        assert_eq!(
            resolveAriaLabel(
                &ThemeToggleButtonProps::default()
                    .with_current_theme("light")
                    .with_label_switch_dark("Dark please")
            ),
            "Dark please"
        );
        assert_eq!(
            ThemeToggleButtonProps::default()
                .with_attribute("id", "theme")
                .build_attributes()
                .get("id")
                .map(String::as_str),
            Some("theme")
        );
    }

    #[test]
    /// Verifies theme toggle button renders datastar attrs icons label and escaping.
    fn theme_toggle_button_renders_datastar_attrs_icons_label_and_escaping() {
        let html = ThemeToggleButton(
            &ThemeToggleButtonProps::default()
                .with_current_theme("dark")
                .with_show_label(true)
                .with_size(shared::SIZE_LG)
                .with_class("custom")
                .with_attribute("data-testid", "theme-toggle"),
        )
        .into_string();
        assert!(html.starts_with(
            "<button type=\"button\" class=\"inline-flex items-center justify-center"
        ));
        assert!(html.contains("h-12 w-12 custom"));
        assert!(html.contains("aria-label=\"Switch to light mode\""));
        assert!(html.contains("data-theme-toggle=\"\""));
        assert!(html.contains("data-current-theme=\"dark\""));
        assert!(html.contains("data-on:click=\"document.documentElement.classList.toggle('dark'); localStorage.setItem('theme', document.documentElement.classList.contains('dark') ? 'dark' : 'light')\""));
        assert!(html.contains("data-testid=\"theme-toggle\""));
        assert_eq!(html.matches("<svg ").count(), 2);
        assert!(html.contains("<circle cx=\"12\" cy=\"12\" r=\"4\"></circle>"));
        assert!(html.contains("<path d=\"M12 3a6 6 0 0 0 9 9 9 9 0 1 1-9-9Z\"></path>"));
        assert!(html.contains("<span class=\"ml-2 text-sm\">Dark</span>"));
    }

    #[test]
    /// Verifies simple and label variants render expected html.
    fn simple_and_label_variants_render_expected_html() {
        let simple = SimpleThemeToggle("compact").into_string();
        assert!(simple.contains("data-current-theme=\"system\""));
        assert!(simple.contains("compact"));
        assert!(!simple.contains("ml-2 text-sm"));

        let light = ThemeToggleWithLabel("light", "wide").into_string();
        assert!(light.contains("aria-label=\"Switch to dark mode\""));
        assert!(light.contains("data-current-theme=\"light\""));
        assert!(light.contains("<span class=\"ml-2 text-sm\">Light</span>"));

        let system = ThemeToggleWithLabel("system", "").into_string();
        assert!(system.contains("<span class=\"ml-2 text-sm\">System</span>"));
    }
}
