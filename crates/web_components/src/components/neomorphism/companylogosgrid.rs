//! Neomorphic companylogosgrid markup built on the unstyled component contracts.

#![allow(non_snake_case)]
#![allow(clippy::needless_pass_by_value)]

use crate::components::ComponentInfo;
use crate::components::unstyled::companylogosgrid as base;

pub use base::{CompanyLogosGrid, CompanyLogosGridProps};

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[ComponentInfo {
    family: "neomorphism",
    module: "companylogosgrid",
    name: "CompanyLogosGrid",
}];

#[must_use]
/// Computes int to string for the component's markup or client-side bindings.
pub fn intToString(i: i32) -> String {
    i.to_string()
}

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
                    && component.module == "companylogosgrid")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "CompanyLogosGrid")
        );
    }

    #[test]
    /// Verifies int to string matches go helper.
    fn int_to_string_matches_go_helper() {
        assert_eq!(intToString(0), "0");
        assert_eq!(intToString(12), "12");
    }
}
