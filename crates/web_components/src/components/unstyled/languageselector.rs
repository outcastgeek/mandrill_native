//! Languageselector markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "languageselector",
        name: "LanguageSelector",
    },
    ComponentInfo {
        family: "unstyled",
        module: "languageselector",
        name: "SimpleLanguageSelector",
    },
    ComponentInfo {
        family: "unstyled",
        module: "languageselector",
        name: "CompactLanguageSelector",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Value describing language in component rendering.
pub struct Language {
    /// Code used when rendering this component.
    pub code: String,
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// Flag used when rendering this component.
    pub flag: String,
    /// Whether to enable default for this component.
    pub default: bool,
}

impl Language {
    #[must_use]
    /// Constructs this value from the supplied configuration.
    pub fn new(code: impl Into<String>, name: impl Into<String>, flag: impl Into<String>) -> Self {
        Self {
            code: code.into(),
            name: name.into(),
            flag: flag.into(),
            default: false,
        }
    }

    #[must_use]
    /// Sets `default` and returns the updated properties.
    pub const fn with_default(mut self, value: bool) -> Self {
        self.default = value;
        self
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering language selector markup.
pub struct LanguageSelectorProps {
    /// Ordered languages rendered by this component.
    pub languages: Vec<Language>,
    /// Language code used to mark the selected language.
    pub current_language: String,
    /// Client-side expression run by the change handler.
    pub on_change: String,
    /// Whether to display flags.
    pub show_flags: bool,
    /// Whether to render the compact layout.
    pub compact: bool,
    /// Whether to enable drop up for this component.
    pub drop_up: bool,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attrs: BTreeMap<String, String>,
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
}

impl Default for LanguageSelectorProps {
    /// Creates the initial property values with `show_flags = true`, `compact = false`, `drop_up = false`.
    fn default() -> Self {
        Self {
            languages: vec![
                Language::new("en", "English", "\u{1F1FA}\u{1F1F8}").with_default(true),
                Language::new("es", "Espa\u{00F1}ol", "\u{1F1EA}\u{1F1F8}"),
                Language::new("pt", "Portugu\u{00EA}s", "\u{1F1E7}\u{1F1F7}"),
            ],
            current_language: "en".to_string(),
            on_change: String::new(),
            show_flags: true,
            compact: false,
            drop_up: false,
            class: String::new(),
            attrs: BTreeMap::new(),
            id: "langSel".to_string(),
        }
    }
}

impl LanguageSelectorProps {
    #[must_use]
    /// Sets `id` and returns the updated properties. DOM identifier used to associate this element with labels and controls.
    pub fn with_id(mut self, value: impl Into<String>) -> Self {
        self.id = value.into();
        self
    }

    #[must_use]
    /// Sets `languages` and returns the updated properties.
    pub fn with_languages(mut self, value: Vec<Language>) -> Self {
        self.languages = value;
        self
    }

    #[must_use]
    /// Sets `current_language` and returns the updated properties. Language code used to mark the selected language.
    pub fn with_current_language(mut self, value: impl Into<String>) -> Self {
        self.current_language = value.into();
        self
    }

    #[must_use]
    /// Sets `on_change` and returns the updated properties. Client-side expression run by the change handler.
    pub fn with_on_change(mut self, value: impl Into<String>) -> Self {
        self.on_change = value.into();
        self
    }

    #[must_use]
    /// Sets `show_flags` and returns the updated properties.
    pub const fn with_show_flags(mut self, value: bool) -> Self {
        self.show_flags = value;
        self
    }

    #[must_use]
    /// Sets `compact` and returns the updated properties. Whether to render the compact layout.
    pub const fn with_compact(mut self, value: bool) -> Self {
        self.compact = value;
        self
    }

    #[must_use]
    /// Sets `drop_up` and returns the updated properties.
    pub const fn with_drop_up(mut self, value: bool) -> Self {
        self.drop_up = value;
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
    pub fn with_attr(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attrs.insert(name.into(), value.into());
        self
    }

    #[must_use]
    /// Returns current language for the current component configuration.
    pub fn get_current_language(&self) -> Language {
        for language in &self.languages {
            if language.code == self.current_language {
                return language.clone();
            }
        }
        if let Some(language) = self.languages.first() {
            return language.clone();
        }
        Language::new("en", "English", "")
    }
}

#[must_use]
/// Computes build language selector classes for the component's markup or client-side bindings.
pub fn buildLanguageSelectorClasses(props: &LanguageSelectorProps) -> String {
    if props.class.is_empty() {
        "language-selector relative inline-block".to_string()
    } else {
        format!("language-selector relative inline-block {}", props.class)
    }
}

#[must_use]
/// Computes get language item classes for the component's markup or client-side bindings.
pub fn getLanguageItemClasses(code: &str, current_code: &str) -> String {
    let base = "flex items-center gap-2 w-full px-3 py-2 text-left hover:bg-muted transition-colors duration-150";
    if code == current_code {
        format!("{base} bg-muted/50")
    } else {
        base.to_string()
    }
}

/// Computes signal id for the component's markup or client-side bindings.
fn signal_id(props: &LanguageSelectorProps) -> &str {
    if props.id.is_empty() {
        "langSel"
    } else {
        &props.id
    }
}

#[must_use]
/// Computes build signals for the component's markup or client-side bindings.
pub fn buildSignals(props: &LanguageSelectorProps) -> String {
    format!("{{{}Open: false}}", signal_id(props))
}

#[must_use]
/// Computes build open expression for the component's markup or client-side bindings.
pub fn buildOpenExpression(props: &LanguageSelectorProps) -> String {
    format!("${}Open", signal_id(props))
}

#[must_use]
/// Computes build toggle expression for the component's markup or client-side bindings.
pub fn buildToggleExpression(props: &LanguageSelectorProps) -> String {
    let id = signal_id(props);
    format!("${id}Open = !${id}Open")
}

#[must_use]
/// Computes build close expression for the component's markup or client-side bindings.
pub fn buildCloseExpression(props: &LanguageSelectorProps) -> String {
    format!("${}Open = false", signal_id(props))
}

#[must_use]
/// Computes dropdown classes for the component's markup or client-side bindings.
pub fn dropdownClasses(props: &LanguageSelectorProps) -> String {
    let base = "absolute z-50 min-w-[150px] rounded-md border border-border bg-background text-foreground shadow-lg transition-all duration-200";
    if props.drop_up {
        format!("{base} bottom-full mb-1")
    } else {
        format!("{base} mt-1")
    }
}

#[must_use]
/// Computes build rotate expression for the component's markup or client-side bindings.
pub fn buildRotateExpression(props: &LanguageSelectorProps) -> String {
    format!("${}Open ? 'rotate-180' : ''", signal_id(props))
}

/// Formats a language option's click handler expression directly without allocating.
struct OptionClickExpr<'a> {
    /// Optional change handler function name.
    on_change: &'a str,
    /// Language code argument passed to `on_change`.
    code: &'a str,
    /// Signal identifier prefix.
    id: &'a str,
}

impl std::fmt::Display for OptionClickExpr<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if self.on_change.is_empty() {
            write!(f, "${}Open = false", self.id)
        } else {
            write!(
                f,
                "{}('{}'); ${}Open = false",
                self.on_change, self.code, self.id
            )
        }
    }
}

/// Computes chevron for the component's markup or client-side bindings.
fn chevron_for_id(id: &str) -> Markup {
    html! {
        svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" class="transition-transform" data-class=(maud::display(format_args!("${id}Open ? 'rotate-180' : ''"))) {
            polyline points="6 9 12 15 18 9" {}
        }
    }
}

/// Computes checkmark for the component's markup or client-side bindings.
fn checkmark() -> Markup {
    html! {
        svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" class="ml-auto" {
            polyline points="20 6 9 17 4 12" {}
        }
    }
}

#[must_use]
/// Renders language selector markup with optional extra classes appended.
pub(crate) fn render_language_selector_with_extra_class(
    props: &LanguageSelectorProps,
    extra_class: &str,
) -> Markup {
    let (current_flag, current_name) = props
        .languages
        .iter()
        .find(|language| language.code == props.current_language)
        .or_else(|| props.languages.first())
        .map_or(("", "English"), |language| {
            (language.flag.as_str(), language.name.as_str())
        });
    let id = signal_id(props);
    let dropdown_class = if props.drop_up {
        "absolute z-50 min-w-[150px] rounded-md border border-border bg-background text-foreground shadow-lg transition-all duration-200 bottom-full mb-1"
    } else {
        "absolute z-50 min-w-[150px] rounded-md border border-border bg-background text-foreground shadow-lg transition-all duration-200 mt-1"
    };
    html! {
        div
            class=(shared::render_classes(&[
                "language-selector relative inline-block",
                props.class.as_str(),
                extra_class,
            ]))
            data-signals=(maud::display(format_args!("{{{id}Open: false}}")))
            data-on:click__outside=(maud::display(format_args!("${id}Open = false")))
        {
            button
                type="button"
                class="inline-flex items-center gap-2 px-3 py-2 rounded-md border border-border bg-background text-foreground hover:bg-muted transition-colors duration-150"
                data-on:click=(maud::display(format_args!("${id}Open = !${id}Open")))
                aria-haspopup="listbox"
                data-attr:aria-expanded=(maud::display(format_args!("${id}Open")))
            {
                @if props.show_flags {
                    span class="text-base" { (current_flag) }
                }
                @if !props.compact {
                    span class="text-sm" { (current_name) }
                }
                (chevron_for_id(id))
            }
            div
                data-show=(maud::display(format_args!("${id}Open")))
                style="display: none"
                class=(dropdown_class)
                role="listbox"
            {
                @for language in &props.languages {
                    @let is_current = language.code == props.current_language;
                    button
                        type="button"
                        class=(if is_current {
                            "flex items-center gap-2 w-full px-3 py-2 text-left hover:bg-muted transition-colors duration-150 bg-muted/50"
                        } else {
                            "flex items-center gap-2 w-full px-3 py-2 text-left hover:bg-muted transition-colors duration-150"
                        })
                        role="option"
                        aria-selected=(if is_current { "true" } else { "false" })
                        data-on:click=(maud::display(OptionClickExpr {
                            on_change: props.on_change.as_str(),
                            code: language.code.as_str(),
                            id,
                        }))
                        data-lang=(&language.code)
                    {
                        @if props.show_flags {
                            span class="text-base" { (&language.flag) }
                        }
                        span class="text-sm" { (&language.name) }
                        @if is_current {
                            (checkmark())
                        }
                    }
                }
            }
        }
    }
}

#[must_use]
/// Renders language selector markup. Initializes the client-side signals used by its bindings. Emits client-side event bindings for its controls.
pub fn LanguageSelector(props: &LanguageSelectorProps) -> Markup {
    render_language_selector_with_extra_class(props, "")
}

#[must_use]
/// Renders simple language selector markup.
pub fn SimpleLanguageSelector() -> Markup {
    LanguageSelector(&LanguageSelectorProps::default())
}

#[must_use]
/// Renders compact language selector markup.
pub fn CompactLanguageSelector() -> Markup {
    LanguageSelector(
        &LanguageSelectorProps::default()
            .with_compact(true)
            .with_id("langSelCompact"),
    )
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies helpers cover defaults current language classes and datastar expressions.
    fn helpers_cover_defaults_current_language_classes_and_datastar_expressions() {
        let props = LanguageSelectorProps::default();
        assert_eq!(props.current_language, "en");
        assert!(props.show_flags);
        assert!(!props.compact);
        assert_eq!(props.id, "langSel");
        assert_eq!(props.get_current_language().name, "English");
        assert_eq!(
            props
                .clone()
                .with_current_language("missing")
                .get_current_language()
                .code,
            "en"
        );
        assert_eq!(
            props
                .clone()
                .with_languages(Vec::new())
                .get_current_language(),
            Language::new("en", "English", "")
        );
        assert_eq!(
            buildLanguageSelectorClasses(&props),
            "language-selector relative inline-block"
        );
        assert_eq!(
            buildLanguageSelectorClasses(&props.clone().with_class("ml-2")),
            "language-selector relative inline-block ml-2"
        );
        assert_eq!(
            getLanguageItemClasses("en", "en"),
            "flex items-center gap-2 w-full px-3 py-2 text-left hover:bg-muted transition-colors duration-150 bg-muted/50"
        );
        assert_eq!(
            getLanguageItemClasses("es", "en"),
            "flex items-center gap-2 w-full px-3 py-2 text-left hover:bg-muted transition-colors duration-150"
        );
        assert_eq!(buildSignals(&props), "{langSelOpen: false}");
        assert_eq!(buildOpenExpression(&props), "$langSelOpen");
        assert_eq!(
            buildToggleExpression(&props),
            "$langSelOpen = !$langSelOpen"
        );
        assert_eq!(buildCloseExpression(&props), "$langSelOpen = false");
        assert_eq!(
            buildRotateExpression(&props),
            "$langSelOpen ? 'rotate-180' : ''"
        );
        assert_eq!(
            props
                .clone()
                .with_attr("data-testid", "language")
                .attrs
                .get("data-testid")
                .map(String::as_str),
            Some("language")
        );
        assert!(dropdownClasses(&props).ends_with(" mt-1"));
        assert!(dropdownClasses(&props.with_drop_up(true)).ends_with(" bottom-full mb-1"));
    }

    #[test]
    /// Verifies language selector renders trigger menu flags current check and onchange.
    fn language_selector_renders_trigger_menu_flags_current_check_and_onchange() {
        let props = LanguageSelectorProps::default()
            .with_id("locale")
            .with_current_language("es")
            .with_on_change("setLocale")
            .with_class("custom");
        let html = LanguageSelector(&props).into_string();
        assert!(html.starts_with("<div class=\"language-selector relative inline-block custom\""));
        assert!(html.contains("data-signals=\"{localeOpen: false}\""));
        assert!(html.contains("data-on:click__outside=\"$localeOpen = false\""));
        assert!(html.contains("data-on:click=\"$localeOpen = !$localeOpen\""));
        assert!(html.contains("data-attr:aria-expanded=\"$localeOpen\""));
        assert!(html.contains("data-class=\"$localeOpen ? 'rotate-180' : ''\""));
        assert!(html.contains("<span class=\"text-sm\">Espa\u{00F1}ol</span>"));
        assert!(html.contains("data-show=\"$localeOpen\""));
        assert!(html.contains("role=\"listbox\""));
        assert_eq!(html.matches("role=\"option\"").count(), 3);
        assert!(html.contains("aria-selected=\"true\" data-on:click=\"setLocale('es'); $localeOpen = false\" data-lang=\"es\""));
        assert!(html.contains("<polyline points=\"20 6 9 17 4 12\"></polyline>"));
    }

    #[test]
    /// Verifies compact no flags empty id and simple variants render expected html.
    fn compact_no_flags_empty_id_and_simple_variants_render_expected_html() {
        let custom = LanguageSelector(
            &LanguageSelectorProps::default()
                .with_id("")
                .with_show_flags(false)
                .with_compact(true)
                .with_languages(vec![Language::new("fr", "Fran\u{00E7}ais", "")])
                .with_current_language("fr"),
        )
        .into_string();
        assert!(custom.contains("data-signals=\"{langSelOpen: false}\""));
        assert!(!custom.contains("🇺🇸"));
        assert!(!custom.contains("Fran\u{00E7}ais</span></button><svg"));
        assert!(custom.contains("data-on:click=\"$langSelOpen = false\" data-lang=\"fr\""));
        assert!(custom.contains("<span class=\"text-sm\">Fran\u{00E7}ais</span>"));

        let simple = SimpleLanguageSelector().into_string();
        assert!(simple.contains("data-signals=\"{langSelOpen: false}\""));
        assert!(simple.contains("<span class=\"text-sm\">English</span>"));

        let compact = CompactLanguageSelector().into_string();
        assert!(compact.contains("data-signals=\"{langSelCompactOpen: false}\""));
        assert!(!compact.contains("<span class=\"text-sm\">English</span></button>"));
    }
}
