//! Neomorphic label markup built on the unstyled component contracts.

#![allow(non_snake_case)]
#![allow(clippy::needless_pass_by_value)]

use crate::components::ComponentInfo;
use crate::components::unstyled::label as base;

pub use base::{FormField, Label, LabelProps, LabelWithHelperText};

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "neomorphism",
        module: "label",
        name: "Label",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "label",
        name: "LabelWithHelperText",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "label",
        name: "FormField",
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
        assert!(
            COMPONENTS
                .iter()
                .all(|component| component.family == "neomorphism" && component.module == "label")
        );
        assert!(COMPONENTS.iter().any(|component| component.name == "Label"));
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "LabelWithHelperText")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "FormField")
        );
    }
}
