//! Neomorphic list markup built on the unstyled component contracts.

#![allow(non_snake_case)]
#![allow(clippy::needless_pass_by_value)]

use crate::components::ComponentInfo;
use crate::components::unstyled::list as base;
use maud::Markup;

pub use base::{
    DescriptionDetails, DescriptionDetailsProps, DescriptionListProps, DescriptionTerm,
    DescriptionTermProps, IconList, ListItemProps, ListProps, OrderedList, UnorderedList,
};

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "neomorphism",
        module: "list",
        name: "List",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "list",
        name: "ListItem",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "list",
        name: "DescriptionList",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "list",
        name: "DescriptionTerm",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "list",
        name: "DescriptionDetails",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "list",
        name: "UnorderedList",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "list",
        name: "OrderedList",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "list",
        name: "IconList",
    },
];

#[must_use]
/// Computes set ordered for the component's markup or client-side bindings.
pub fn setOrdered(props: &ListProps, ordered: bool) -> ListProps {
    let mut props = props.clone();
    props.ordered = ordered;
    props
}

#[must_use]
/// Renders `List` using the base markup with this family's styling applied.
pub fn List(props: &ListProps, children: Markup) -> Markup {
    base::render_list_with_extra_class(
        props,
        props.ordered,
        "neomorph-flat p-4 rounded-xl",
        children,
    )
}

#[must_use]
/// Renders `ListItem` using the base markup with this family's styling applied.
pub fn ListItem(props: &ListItemProps, children: Markup) -> Markup {
    base::render_list_item_with_extra_class(
        props,
        "neomorph-concave-sm p-2 my-2 rounded-lg",
        children,
    )
}

#[must_use]
/// Renders `DescriptionList` using the base markup with this family's styling applied.
pub fn DescriptionList(props: &DescriptionListProps, children: Markup) -> Markup {
    base::render_description_list_with_extra_class(props, "neomorph-card p-6", children)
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
        assert_eq!(COMPONENTS.len(), 8);
        assert!(
            COMPONENTS
                .iter()
                .all(|component| component.family == "neomorphism" && component.module == "list")
        );
        assert!(COMPONENTS.iter().any(|component| component.name == "List"));
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "ListItem")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "DescriptionList")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "DescriptionTerm")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "DescriptionDetails")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "UnorderedList")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "OrderedList")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "IconList")
        );
    }

    #[test]
    /// Verifies wrapped components render unstyled html with neomorphism classes.
    fn wrapped_components_render_unstyled_html_with_neomorphism_classes() {
        assert!(setOrdered(&ListProps::default(), true).ordered);
        assert!(!setOrdered(&ListProps::default().with_ordered(true), false).ordered);

        let html = List(&ListProps::default(), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
        assert!(html.contains("p-4"), "missing p-4: {html}");
        assert!(html.contains("rounded-xl"), "missing rounded-xl: {html}");
        let html = ListItem(&ListItemProps::default(), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-concave-sm"),
            "missing neomorph-concave-sm: {html}"
        );
        assert!(html.contains("p-2"), "missing p-2: {html}");
        assert!(html.contains("my-2"), "missing my-2: {html}");
        assert!(html.contains("rounded-lg"), "missing rounded-lg: {html}");
        let html =
            DescriptionList(&DescriptionListProps::default(), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-card"),
            "missing neomorph-card: {html}"
        );
        assert!(html.contains("p-6"), "missing p-6: {html}");
    }
}
