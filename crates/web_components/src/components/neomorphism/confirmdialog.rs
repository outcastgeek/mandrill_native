//! Neomorphic confirmdialog markup built on the unstyled component contracts.

#![allow(non_snake_case)]
#![allow(clippy::needless_pass_by_value)]

use crate::components::ComponentInfo;
use crate::components::unstyled::confirmdialog as base;
use maud::Markup;

pub use base::{
    ConfirmDeleteButton, ConfirmDialogProps, ConfirmDialogWithDynamicForm, ConfirmDialogWithForm,
};

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "neomorphism",
        module: "confirmdialog",
        name: "ConfirmDialog",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "confirmdialog",
        name: "ConfirmDialogWithForm",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "confirmdialog",
        name: "ConfirmDialogWithDynamicForm",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "confirmdialog",
        name: "ConfirmDeleteButton",
    },
];

#[must_use]
/// Renders `ConfirmDialog` using the base markup with this family's styling applied.
pub fn ConfirmDialog(props: &ConfirmDialogProps, children: Markup) -> Markup {
    base::render_confirm_dialog_with_extra_class(props, "neomorph-flat", children)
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
                    && component.module == "confirmdialog")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "ConfirmDialog")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "ConfirmDialogWithForm")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "ConfirmDialogWithDynamicForm")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "ConfirmDeleteButton")
        );
    }

    #[test]
    /// Verifies wrapped components render unstyled html with neomorphism classes.
    fn wrapped_components_render_unstyled_html_with_neomorphism_classes() {
        let html = ConfirmDialog(&ConfirmDialogProps::default(), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
    }
}
