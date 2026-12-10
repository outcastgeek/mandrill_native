//! Neomorphic slidepager markup built on the unstyled component contracts.

#![allow(non_snake_case)]
#![allow(clippy::needless_pass_by_value)]

use crate::components::ComponentInfo;
use crate::components::unstyled::slidepager as base;
use maud::Markup;

pub use base::{
    SlideCounterProps, SlideNavigation, SlidePagerProps, SlidePanel, SlideThumbnail,
    SlideThumbnailStripProps,
};

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "neomorphism",
        module: "slidepager",
        name: "SlidePager",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "slidepager",
        name: "SlidePanel",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "slidepager",
        name: "SlideCounter",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "slidepager",
        name: "SlideNavigation",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "slidepager",
        name: "SlideThumbnailStrip",
    },
];

#[must_use]
/// Renders `SlidePager` using the base markup with this family's styling applied.
pub fn SlidePager(props: &SlidePagerProps, children: Markup) -> Markup {
    base::render_slide_pager_with_extra_class(props, children, "neomorph-flat")
}

#[must_use]
/// Renders `SlideCounter` using the base markup with this family's styling applied.
pub fn SlideCounter(props: &SlideCounterProps) -> Markup {
    base::render_slide_counter_with_extra_class(props, "neomorph-flat")
}

#[must_use]
/// Renders `SlideThumbnailStrip` using the base markup with this family's styling applied.
pub fn SlideThumbnailStrip(props: &SlideThumbnailStripProps) -> Markup {
    base::render_slide_thumbnail_strip_with_extra_class(props, "neomorph-flat")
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
        assert_eq!(COMPONENTS.len(), 5);
        assert!(
            COMPONENTS
                .iter()
                .all(|component| component.family == "neomorphism"
                    && component.module == "slidepager")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "SlidePager")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "SlidePanel")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "SlideCounter")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "SlideNavigation")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "SlideThumbnailStrip")
        );
    }

    #[test]
    /// Verifies wrapped components render unstyled html with neomorphism classes.
    fn wrapped_components_render_unstyled_html_with_neomorphism_classes() {
        let html = SlidePager(&SlidePagerProps::default(), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
        let html = SlideCounter(&SlideCounterProps::default()).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
        let html = SlideThumbnailStrip(&SlideThumbnailStripProps::default()).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
    }
}
