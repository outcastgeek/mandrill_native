//! Neomorphic gradienttext markup built on the unstyled component contracts.

#![allow(non_snake_case)]
#![allow(clippy::needless_pass_by_value)]

use crate::components::ComponentInfo;
use crate::components::unstyled::gradienttext as base;

pub use base::{GradientHeading, GradientSpan, GradientText, GradientTextProps};

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "neomorphism",
        module: "gradienttext",
        name: "GradientText",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "gradienttext",
        name: "GradientHeading",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "gradienttext",
        name: "GradientSpan",
    },
];

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;
    #[test]
    /// Verifies registry matches neomorphism source components.
    fn registry_matches_neomorphism_source_components() {
        assert_eq!(COMPONENTS.len(), 3);
        assert!(COMPONENTS.iter().all(
            |component| component.family == "neomorphism" && component.module == "gradienttext"
        ));
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "GradientText")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "GradientHeading")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "GradientSpan")
        );
    }
}
