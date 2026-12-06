//! Neomorphic navigationarrow markup built on the unstyled component contracts.

#![allow(non_snake_case)]
#![allow(clippy::needless_pass_by_value)]

use crate::components::ComponentInfo;
use crate::components::unstyled::navigationarrow as base;

pub use base::{NavigationArrow, NavigationArrowProps};

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[ComponentInfo {
    family: "neomorphism",
    module: "navigationarrow",
    name: "NavigationArrow",
}];

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;
    #[test]
    /// Verifies registry matches neomorphism source components.
    fn registry_matches_neomorphism_source_components() {
        assert_eq!(COMPONENTS.len(), 1);
        assert!(
            COMPONENTS
                .iter()
                .all(|component| component.family == "neomorphism"
                    && component.module == "navigationarrow")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "NavigationArrow")
        );
    }
}
