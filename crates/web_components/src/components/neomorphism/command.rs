//! Neomorphic command markup built on the unstyled component contracts.

#![allow(non_snake_case)]
#![allow(clippy::needless_pass_by_value)]

use crate::components::ComponentInfo;
use crate::components::unstyled::command as base;
use maud::Markup;

pub use base::{
    CommandGroupProps, CommandInputProps, CommandItemProps, CommandItemWithIcon, CommandListProps,
    CommandProps,
};

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "neomorphism",
        module: "command",
        name: "Command",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "command",
        name: "CommandInput",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "command",
        name: "CommandList",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "command",
        name: "CommandGroup",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "command",
        name: "CommandItem",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "command",
        name: "CommandItemWithIcon",
    },
];

#[must_use]
/// Renders `Command` using the base markup with this family's styling applied.
pub fn Command(props: &CommandProps, children: Markup) -> Markup {
    base::render_command_with_extra_class(props, "neomorph-flat", children)
}

#[must_use]
/// Renders `CommandInput` using the base markup with this family's styling applied.
pub fn CommandInput(props: &CommandInputProps) -> Markup {
    base::render_command_input_with_extra_class(props, "neomorph-inset")
}

#[must_use]
/// Renders `CommandList` using the base markup with this family's styling applied.
pub fn CommandList(props: &CommandListProps, children: Markup) -> Markup {
    base::render_command_list_with_extra_class(props, "neomorph-flat", children)
}

#[must_use]
/// Renders `CommandGroup` using the base markup with this family's styling applied.
pub fn CommandGroup(props: &CommandGroupProps, children: Markup) -> Markup {
    base::render_command_group_with_extra_class(props, "neomorph-flat", children)
}

#[must_use]
/// Renders `CommandItem` using the base markup with this family's styling applied.
pub fn CommandItem(props: &CommandItemProps, children: Markup) -> Markup {
    base::render_command_item_with_extra_class(props, "neomorph-hover-lift", children)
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
        assert_eq!(COMPONENTS.len(), 6);
        assert!(COMPONENTS.iter().all(|component| component.family == "neomorphism" && component.module == "command"));
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "Command")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "CommandInput")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "CommandList")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "CommandGroup")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "CommandItem")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "CommandItemWithIcon")
        );
    }

    #[test]
    /// Verifies wrapped components render unstyled html with neomorphism classes.
    fn wrapped_components_render_unstyled_html_with_neomorphism_classes() {
        let html =
            Command(&CommandProps::default().with_open(true), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
        let html = CommandInput(&CommandInputProps::default()).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-inset"),
            "missing neomorph-inset: {html}"
        );
        let html = CommandList(&CommandListProps::default(), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
        let html = CommandGroup(&CommandGroupProps::default(), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
        let html = CommandItem(&CommandItemProps::default(), html! { "child" }).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-hover-lift"),
            "missing neomorph-hover-lift: {html}"
        );
    }
}
