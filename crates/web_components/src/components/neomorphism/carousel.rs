//! Neomorphic carousel markup built on the unstyled component contracts.

#![allow(non_snake_case)]
#![allow(clippy::needless_pass_by_value)]

use crate::components::ComponentInfo;
use crate::components::unstyled::carousel as base;

pub use base::{Carousel, CarouselProps};

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[ComponentInfo {
    family: "neomorphism",
    module: "carousel",
    name: "Carousel",
}];

// The reexported component and its public helpers share the same borrowed scripts.
pub use base::{CarouselScript, buildDatastarSignals, buildNextClick, buildPrevClick};

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;
    #[test]
    /// Verifies registry matches neomorphism source components.
    fn registry_matches_neomorphism_source_components() {
        assert_eq!(COMPONENTS.len(), 1);
        assert!(
            COMPONENTS.iter().all(
                |component| component.family == "neomorphism" && component.module == "carousel"
            )
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "Carousel")
        );
    }

    #[test]
    /// Verifies datastar expression helpers match templ output.
    fn datastar_expression_helpers_match_templ_output() {
        assert_eq!(
            buildDatastarSignals("slides", 3).to_string(),
            "{slidesCurrent: 0, slidesTotal: 3}"
        );
        assert_eq!(
            buildPrevClick("slides").to_string(),
            "$slidesCurrent = ($slidesCurrent - 1 + $slidesTotal) % $slidesTotal"
        );
        assert_eq!(
            buildNextClick("slides").to_string(),
            "$slidesCurrent = ($slidesCurrent + 1) % $slidesTotal"
        );
    }
}
