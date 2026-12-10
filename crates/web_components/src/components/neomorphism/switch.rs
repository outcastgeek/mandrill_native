//! Neomorphic switch markup built on the unstyled component contracts.

#![allow(non_snake_case)]
#![allow(clippy::needless_pass_by_value)]

use crate::components::ComponentInfo;
#[cfg(test)]
use crate::components::shared;
use crate::components::unstyled::switch as base;

pub use base::{SwitchProps, SwitchWithLabel};

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "neomorphism",
        module: "switch",
        name: "Switch",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "switch",
        name: "SwitchWithLabel",
    },
];

#[cfg(test)]
#[must_use]
/// Clones the base properties and merges component classes with the caller's classes.
fn addNeomorphClasses(props: &SwitchProps) -> SwitchProps {
    let mut props = props.clone();
    props.class = shared::build_classes(&["neomorph-switch", props.class.as_str()]);
    props
}

#[must_use]
/// Renders `Switch` using the base markup with this family's styling applied.
pub fn Switch(props: &SwitchProps) -> maud::Markup {
    base::render_switch_with_prefix_class(props, "neomorph-switch")
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;
    #[test]
    /// Verifies registry matches neomorphism source components.
    fn registry_matches_neomorphism_source_components() {
        assert_eq!(COMPONENTS.len(), 2);
        assert!(
            COMPONENTS
                .iter()
                .all(|component| component.family == "neomorphism" && component.module == "switch")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "Switch")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "SwitchWithLabel")
        );
    }

    #[test]
    /// Verifies switch helper adds neomorph class and rendered html.
    fn switch_helper_adds_neomorph_class_and_rendered_html() {
        let props = addNeomorphClasses(&SwitchProps::default().with_class("custom"));
        assert_eq!(props.class, "neomorph-switch custom");

        let rendered = Switch(&SwitchProps::default().with_class("custom")).into_string();
        assert!(rendered.contains("neomorph-switch"));
        assert!(rendered.contains("custom"));
        assert!(rendered.contains("role=\"switch\""));
    }
}
