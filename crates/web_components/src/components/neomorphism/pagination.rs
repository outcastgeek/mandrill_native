//! Neomorphic pagination markup built on the unstyled component contracts.

#![allow(non_snake_case)]
#![allow(clippy::needless_pass_by_value)]

use crate::components::ComponentInfo;
use crate::components::unstyled::pagination as base;
use maud::Markup;

pub use base::{PaginationItemProps, PaginationProps, SimplePaginationProps};

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "neomorphism",
        module: "pagination",
        name: "PaginationItem",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "pagination",
        name: "Pagination",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "pagination",
        name: "SimplePagination",
    },
];

#[must_use]
/// Renders `PaginationItem` using the base markup with this family's styling applied.
pub fn PaginationItem(props: &PaginationItemProps) -> Markup {
    base::render_pagination_item_with_extra_class(props, "neomorph-flat")
}

#[must_use]
/// Renders `Pagination` using the base markup with this family's styling applied.
pub fn Pagination(props: &PaginationProps) -> Markup {
    base::render_pagination_with_extra_class(props, "neomorph-flat")
}

#[must_use]
/// Renders `SimplePagination` using the base markup with this family's styling applied.
pub fn SimplePagination(props: &SimplePaginationProps) -> Markup {
    base::render_simple_pagination_with_extra_class(props, "neomorph-flat")
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;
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
        assert_eq!(COMPONENTS.len(), 3);
        assert!(
            COMPONENTS
                .iter()
                .all(|component| component.family == "neomorphism"
                    && component.module == "pagination")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "PaginationItem")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "Pagination")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "SimplePagination")
        );
    }

    #[test]
    /// Verifies wrapped components render unstyled html with neomorphism classes.
    fn wrapped_components_render_unstyled_html_with_neomorphism_classes() {
        let html = PaginationItem(&PaginationItemProps::default()).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
        let html = Pagination(
            &PaginationProps::default()
                .with_total_pages(3)
                .with_base_href("/page"),
        )
        .into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
        let html = SimplePagination(
            &SimplePaginationProps::default()
                .with_current_page(2)
                .with_total_pages(3)
                .with_prev_href("/page/1")
                .with_next_href("/page/3"),
        )
        .into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
    }
}
