//! Neomorphic accordion markup built on the unstyled component contracts.

#![allow(non_snake_case)]
#![allow(clippy::needless_pass_by_value)]

use crate::components::ComponentInfo;
use crate::components::unstyled::accordion as base;
use maud::Markup;

pub use base::{
    ACCORDION_TYPE_MULTIPLE, ACCORDION_TYPE_SINGLE, AccordionContentProps, AccordionItemProps,
    AccordionProps, AccordionTriggerProps,
};

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "neomorphism",
        module: "accordion",
        name: "Accordion",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "accordion",
        name: "AccordionItem",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "accordion",
        name: "AccordionTrigger",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "accordion",
        name: "AccordionContent",
    },
];

#[must_use]
/// Renders `Accordion` using the base markup with this family's styling applied.
pub fn Accordion(props: &AccordionProps, children: Markup) -> Markup {
    base::render_accordion_with_extra_class(props, "neomorph-flat", children)
}

#[must_use]
/// Renders `AccordionItem` using the base markup with this family's styling applied.
pub fn AccordionItem(props: &AccordionItemProps, children: Markup) -> Markup {
    base::render_accordion_item_with_extra_class(props, "neomorph-flat", children)
}

#[must_use]
/// Renders `AccordionTrigger` using the base markup with this family's styling applied.
pub fn AccordionTrigger(props: &AccordionTriggerProps, children: Markup) -> Markup {
    base::render_accordion_trigger_with_extra_class(props, "neomorph-hover-lift", children)
}

#[must_use]
/// Renders `AccordionContent` using the base markup with this family's styling applied.
pub fn AccordionContent(props: &AccordionContentProps, children: Markup) -> Markup {
    base::AccordionContent(props, children)
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;
    use maud::html;
    /// Asserts no placeholder markers in rendered HTML, reporting the output on failure.
    fn assert_no_placeholder_markers(html: &str) {
        assert!(
            !html.contains("data-family="),
            "placeholder family marker leaked: {html}"
        );
        assert!(
            !html.contains("data-module="),
            "placeholder module marker leaked: {html}"
        );
        assert!(
            !html.contains("data-component=\""),
            "placeholder component marker leaked: {html}"
        );
    }

    #[test]
    /// Verifies registry matches neomorphism source components.
    fn registry_matches_neomorphism_source_components() {
        assert_eq!(COMPONENTS.len(), 4);
        assert!(
            COMPONENTS
                .iter()
                .all(|component| component.family == "neomorphism"
                    && component.module == "accordion")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "Accordion")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "AccordionItem")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "AccordionTrigger")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "AccordionContent")
        );
    }

    #[test]
    /// Verifies wrapped components render unstyled html with neomorphism classes.
    fn wrapped_components_render_unstyled_html_with_neomorphism_classes() {
        let html = Accordion(&AccordionProps::default(), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
        let html = AccordionItem(&AccordionItemProps::default(), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
        let html =
            AccordionTrigger(&AccordionTriggerProps::default(), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-hover-lift"),
            "missing neomorph-hover-lift: {html}"
        );
        let html =
            AccordionContent(&AccordionContentProps::default(), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
    }
}
