//! Neomorphic chatmessage markup built on the unstyled component contracts.

#![allow(non_snake_case)]
#![allow(clippy::needless_pass_by_value)]

use crate::components::ComponentInfo;
use crate::components::unstyled::chatmessage as base;
use maud::Markup;

pub use base::{
    ChatInputProps, ChatMessageProps, ROLE_ASSISTANT, ROLE_SYSTEM, ROLE_USER, SimpleChatInput,
    SimpleChatMessage, TypingDots, TypingIndicatorProps, VARIANT_DOTS, VARIANT_TEXT,
};

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "neomorphism",
        module: "chatmessage",
        name: "ChatMessage",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "chatmessage",
        name: "ChatInput",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "chatmessage",
        name: "TypingIndicator",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "chatmessage",
        name: "TypingDots",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "chatmessage",
        name: "SimpleChatMessage",
    },
    ComponentInfo {
        family: "neomorphism",
        module: "chatmessage",
        name: "SimpleChatInput",
    },
];

#[must_use]
/// Renders `ChatMessage` using the base markup with this family's styling applied.
pub fn ChatMessage(props: &ChatMessageProps) -> Markup {
    base::render_chat_message_with_extra_class(props, "neomorph-flat")
}

#[must_use]
/// Renders `ChatInput` using the base markup with this family's styling applied.
pub fn ChatInput(props: &ChatInputProps) -> Markup {
    base::render_chat_input_with_extra_class(props, "neomorph-flat")
}

#[must_use]
/// Renders `TypingIndicator` using the base markup with this family's styling applied.
pub fn TypingIndicator(props: &TypingIndicatorProps) -> Markup {
    base::render_typing_indicator_with_extra_class(props, "neomorph-flat")
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;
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
        assert!(COMPONENTS.iter().all(
            |component| component.family == "neomorphism" && component.module == "chatmessage"
        ));
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "ChatMessage")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "ChatInput")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "TypingIndicator")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "TypingDots")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "SimpleChatMessage")
        );
        assert!(
            COMPONENTS
                .iter()
                .any(|component| component.name == "SimpleChatInput")
        );
    }

    #[test]
    /// Verifies wrapped components render unstyled html with neomorphism classes.
    fn wrapped_components_render_unstyled_html_with_neomorphism_classes() {
        let html = ChatMessage(&ChatMessageProps::default()).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
        let html = ChatInput(&ChatInputProps::default()).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
        let html = TypingIndicator(&TypingIndicatorProps::default()).into_string();
        assert_no_placeholder_markers(&html);
        assert!(html.starts_with("<"), "expected rendered element: {html}");
        assert!(
            html.contains("neomorph-flat"),
            "missing neomorph-flat: {html}"
        );
    }
}
