//! Neomorphic topnav markup built on the unstyled component contracts.

#![allow(non_snake_case)]
#![allow(clippy::needless_pass_by_value)]

use crate::components::ComponentInfo;
use crate::components::shared;
use crate::components::unstyled::topnav as base;
use maud::Markup;

pub use base::{SimpleTopNav, SimpleTopNavLink, TopNavLinkProps, TopNavProps};

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "neomorphism",
        module: "topnav",
        name: "TopNavLink",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "topnav",
        name: "TopNav",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "topnav",
        name: "SimpleTopNav",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "topnav",
        name: "SimpleTopNavLink",
    },
];

#[must_use]
/// Clones the base properties and merges component classes with the caller's classes.
fn addLinkNeomorphClasses(props: &TopNavLinkProps) -> TopNavLinkProps {
    let mut props = props.clone();
    props.class = shared::build_classes(&[props.class.as_str(), "neomorph-flat"]);
    props
}

#[must_use]
/// Renders `TopNavLink` using the base markup with this family's styling applied.
pub fn TopNavLink(props: &TopNavLinkProps, children: Markup) -> Markup {
    let neo_props = addLinkNeomorphClasses(props);
    base::TopNavLink(&neo_props, children)
}

#[must_use]
/// Clones the base properties and merges component classes with the caller's classes.
fn addNavNeomorphClasses(props: &TopNavProps) -> TopNavProps {
    let mut props = props.clone();
    props.class = shared::build_classes(&[props.class.as_str(), "neomorph-flat"]);
    props
}

#[must_use]
/// Renders `TopNav` using the base markup with this family's styling applied.
pub fn TopNav(props: &TopNavProps, children: Markup) -> Markup {
    let neo_props = addNavNeomorphClasses(props);
    base::TopNav(&neo_props, children)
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
                .all(|component| component.family == "neomorphism" && component.module == "topnav")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "TopNavLink")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "TopNav")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "SimpleTopNav")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "SimpleTopNavLink")
        );
    }

    #[test]
    /// Verifies wrapped components render unstyled html with neomorphism classes.
    fn wrapped_components_render_unstyled_html_with_neomorphism_classes() {
        let html = TopNavLink(&TopNavLinkProps::default(), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
        let html = TopNav(&TopNavProps::default(), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
    }
}
