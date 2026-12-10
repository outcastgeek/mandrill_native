//! Chatinput markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::unstyled::button::{Button, ButtonProps, loadingSpinner};
use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;
use std::fmt::Write as _;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "chatinput",
        name: "ChatInput",
    },
    ComponentInfo {
        family: "unstyled",
        module: "chatinput",
        name: "SimpleChatInput",
    },
];

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
/// Value describing chat input submission in component rendering.
pub struct ChatInputSubmission {
    /// Whether the form control requires a value for submission.
    pub required: bool,
    /// Whether Enter is prevented from submitting the chat input.
    pub disable_enter_submit: bool,
}

impl Default for ChatInputSubmission {
    /// Creates the initial property values with `required = true`, `disable_enter_submit = false`.
    fn default() -> Self {
        Self {
            required: true,
            disable_enter_submit: false,
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering chat input markup.
pub struct ChatInputProps {
    /// Submission used when rendering this component.
    pub submission: ChatInputSubmission,
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// Prompt displayed while the input has no value.
    pub placeholder: String,
    /// Rows used when rendering this component.
    pub rows: i32,
    /// Current value used to render the component.
    pub value: String,
    /// DOM identifier for the form element or controlled region.
    pub form_id: String,
    /// Form action used when rendering this component.
    pub form_action: String,
    /// CSRF token included as a hidden field in form markup.
    pub csrf_token: String,
    /// Name of the hidden input carrying the CSRF token.
    pub csrf_field_name: String,
    /// Displayed submit button text.
    pub submit_button_text: String,
    /// Displayed stop button text.
    pub stop_button_text: String,
    /// Data model used when rendering this component.
    pub data_model: String,
    /// Client-side signal controlling the loading presentation.
    pub loading_signal: String,
    /// Whether to display loading state.
    pub show_loading_state: bool,
    /// Whether to enable sticky bottom for this component.
    pub sticky_bottom: bool,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// CSS min height used to size the rendered element.
    pub min_height: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for the textarea element.
    pub textarea_class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Named HTML attributes supplied for the textarea element.
    pub textarea_attributes: BTreeMap<String, String>,
    /// On submit extra used when rendering this component.
    pub on_submit_extra: String,
    /// Keyboard hint used when rendering this component.
    pub keyboard_hint: String,
    /// Upper limit for length.
    pub max_length: i32,
    /// Whether to display char count.
    pub show_char_count: bool,
}

impl Default for ChatInputProps {
    /// Creates the initial property values with `rows = 1`, `show_loading_state = true`, `sticky_bottom = true`, `size = shared::SIZE_MD`, `max_length = 0`.
    fn default() -> Self {
        Self {
            submission: ChatInputSubmission::default(),
            name: "message".to_string(),
            placeholder: String::new(),
            rows: 1,
            value: String::new(),
            form_id: String::new(),
            form_action: String::new(),
            csrf_token: String::new(),
            csrf_field_name: "_csrf".to_string(),
            submit_button_text: String::new(),
            stop_button_text: String::new(),
            data_model: "message".to_string(),
            loading_signal: "isLoading".to_string(),
            show_loading_state: true,
            sticky_bottom: true,
            size: shared::SIZE_MD,
            min_height: String::new(),
            class: String::new(),
            textarea_class: String::new(),
            attributes: BTreeMap::new(),
            textarea_attributes: BTreeMap::new(),
            on_submit_extra: String::new(),
            keyboard_hint: String::new(),
            max_length: 0,
            show_char_count: false,
        }
    }
}

impl ChatInputProps {
    #[must_use]
    /// Sets `name` and returns the updated properties. Name used to identify this value in forms or component state.
    pub fn with_name(mut self, value: impl Into<String>) -> Self {
        self.name = value.into();
        self
    }
    #[must_use]
    /// Sets `placeholder` and returns the updated properties. Prompt displayed while the input has no value.
    pub fn with_placeholder(mut self, value: impl Into<String>) -> Self {
        self.placeholder = value.into();
        self
    }
    #[must_use]
    /// Sets `rows` and returns the updated properties.
    pub const fn with_rows(mut self, value: i32) -> Self {
        self.rows = value;
        self
    }
    #[must_use]
    /// Sets `value` and returns the updated properties. Current value used to render the component.
    pub fn with_value(mut self, value: impl Into<String>) -> Self {
        self.value = value.into();
        self
    }
    #[must_use]
    /// Sets `form_id` and returns the updated properties.
    pub fn with_form_id(mut self, value: impl Into<String>) -> Self {
        self.form_id = value.into();
        self
    }
    #[must_use]
    /// Sets `form_action` and returns the updated properties.
    pub fn with_form_action(mut self, value: impl Into<String>) -> Self {
        self.form_action = value.into();
        self
    }
    #[must_use]
    /// Sets `csrf_token` and returns the updated properties. CSRF token included as a hidden field in form markup.
    pub fn with_csrf_token(mut self, value: impl Into<String>) -> Self {
        self.csrf_token = value.into();
        self
    }
    #[must_use]
    /// Sets `csrf_field_name` and returns the updated properties. Name of the hidden input carrying the CSRF token.
    pub fn with_csrf_field_name(mut self, value: impl Into<String>) -> Self {
        self.csrf_field_name = value.into();
        self
    }
    #[must_use]
    /// Sets `submit_button_text` and returns the updated properties.
    pub fn with_submit_button_text(mut self, value: impl Into<String>) -> Self {
        self.submit_button_text = value.into();
        self
    }
    #[must_use]
    /// Sets `stop_button_text` and returns the updated properties.
    pub fn with_stop_button_text(mut self, value: impl Into<String>) -> Self {
        self.stop_button_text = value.into();
        self
    }
    #[must_use]
    /// Sets `data_model` and returns the updated properties.
    pub fn with_data_model(mut self, value: impl Into<String>) -> Self {
        self.data_model = value.into();
        self
    }
    #[must_use]
    /// Sets `loading_signal` and returns the updated properties. Client-side signal controlling the loading presentation.
    pub fn with_loading_signal(mut self, value: impl Into<String>) -> Self {
        self.loading_signal = value.into();
        self
    }
    #[must_use]
    /// Sets `sticky_bottom` and returns the updated properties.
    pub const fn with_sticky_bottom(mut self, value: bool) -> Self {
        self.sticky_bottom = value;
        self
    }
    #[must_use]
    /// Sets `show_loading_state` and returns the updated properties.
    pub const fn with_show_loading_state(mut self, value: bool) -> Self {
        self.show_loading_state = value;
        self
    }
    #[must_use]
    /// Sets `submission.required` and returns the updated properties.
    pub const fn with_required(mut self, value: bool) -> Self {
        self.submission.required = value;
        self
    }
    #[must_use]
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, value: &'static str) -> Self {
        self.size = value;
        self
    }
    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, value: impl Into<String>) -> Self {
        self.class = value.into();
        self
    }
    #[must_use]
    /// Sets `textarea_class` and returns the updated properties.
    pub fn with_textarea_class(mut self, value: impl Into<String>) -> Self {
        self.textarea_class = value.into();
        self
    }
    #[must_use]
    /// Sets `min_height` and returns the updated properties.
    pub fn with_min_height(mut self, value: impl Into<String>) -> Self {
        self.min_height = value.into();
        self
    }
    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }
    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_textarea_attribute(
        mut self,
        name: impl Into<String>,
        value: impl Into<String>,
    ) -> Self {
        self.textarea_attributes.insert(name.into(), value.into());
        self
    }
    #[must_use]
    /// Sets `on_submit_extra` and returns the updated properties.
    pub fn with_on_submit_extra(mut self, value: impl Into<String>) -> Self {
        self.on_submit_extra = value.into();
        self
    }
    #[must_use]
    /// Sets `submission.disable_enter_submit` and returns the updated properties.
    pub const fn with_disable_enter_submit(mut self, value: bool) -> Self {
        self.submission.disable_enter_submit = value;
        self
    }
    #[must_use]
    /// Sets `keyboard_hint` and returns the updated properties.
    pub fn with_keyboard_hint(mut self, value: impl Into<String>) -> Self {
        self.keyboard_hint = value.into();
        self
    }
    #[must_use]
    /// Sets `max_length` and returns the updated properties.
    pub const fn with_max_length(mut self, value: i32) -> Self {
        self.max_length = value;
        self
    }
    #[must_use]
    /// Sets `show_char_count` and returns the updated properties.
    pub const fn with_show_char_count(mut self, value: bool) -> Self {
        self.show_char_count = value;
        self
    }
    #[must_use]
    /// Computes container classes from `sticky_bottom`, `class`.
    pub fn build_container_classes(&self) -> String {
        shared::build_classes(&[
            "flex-shrink-0 bg-background border-t border-border px-3 py-2",
            if self.sticky_bottom {
                "sticky bottom-0"
            } else {
                ""
            },
            self.class.as_str(),
        ])
    }
    #[must_use]
    /// Returns textarea style for the current component configuration.
    pub fn build_textarea_style(&self) -> String {
        if self.min_height.is_empty() {
            "max-height: 200px; overflow-y: auto;".to_string()
        } else {
            format!(
                "height: auto; min-height: {}; max-height: 200px; overflow-y: auto;",
                self.min_height
            )
        }
    }
    #[must_use]
    /// Returns name for the current component configuration.
    pub const fn get_name(&self) -> &str {
        if self.name.is_empty() {
            "message"
        } else {
            self.name.as_str()
        }
    }
    #[must_use]
    /// Returns data model for the current component configuration.
    pub const fn get_data_model(&self) -> &str {
        if self.data_model.is_empty() {
            "message"
        } else {
            self.data_model.as_str()
        }
    }
    #[must_use]
    /// Returns loading signal used to connect this instance's client-side bindings.
    pub const fn get_loading_signal(&self) -> &str {
        if self.loading_signal.is_empty() {
            "isLoading"
        } else {
            self.loading_signal.as_str()
        }
    }
    #[must_use]
    /// Returns placeholder for the current component configuration.
    pub fn get_placeholder(&self) -> String {
        if self.placeholder.is_empty() {
            "Type a message...".to_string()
        } else {
            self.placeholder.clone()
        }
    }
    #[must_use]
    /// Returns submit button text for the current component configuration.
    pub fn get_submit_button_text(&self) -> String {
        if self.submit_button_text.is_empty() {
            "Send".to_string()
        } else {
            self.submit_button_text.clone()
        }
    }
    #[must_use]
    /// Returns stop button text for the current component configuration.
    pub fn get_stop_button_text(&self) -> String {
        if self.stop_button_text.is_empty() {
            "Stop".to_string()
        } else {
            self.stop_button_text.clone()
        }
    }
    #[must_use]
    /// Returns rows for the current component configuration.
    pub const fn get_rows(&self) -> i32 {
        if self.rows <= 0 { 1 } else { self.rows }
    }
    #[must_use]
    /// Returns csrf field name for the current component configuration.
    pub const fn get_csrf_field_name(&self) -> &str {
        if self.csrf_field_name.is_empty() {
            "_csrf"
        } else {
            self.csrf_field_name.as_str()
        }
    }
    #[must_use]
    /// Builds datastar textarea attrs from component configuration and supplied attribute values.
    pub fn build_datastar_textarea_attrs(&self) -> BTreeMap<String, String> {
        let mut attrs =
            BTreeMap::from([("data-bind".to_string(), self.get_data_model().to_string())]);
        if self.show_loading_state {
            attrs.insert(
                "data-attr:disabled".to_string(),
                format!("${}", self.get_loading_signal()),
            );
        }
        attrs
    }
}

#[must_use]
/// Computes auto resize js for the component's markup or client-side bindings.
pub const fn autoResizeJS() -> &'static str {
    "evt.target.style.height = 'auto'; evt.target.style.height = Math.min(evt.target.scrollHeight, 200) + 'px'"
}

#[must_use]
/// Computes char count input js for the component's markup or client-side bindings.
pub fn charCountInputJS(char_count_id: &str, max_length: i32) -> String {
    format!(
        "; var cc = document.getElementById('{char_count_id}'); if(cc) cc.textContent = evt.target.value.length + ' / {max_length}'"
    )
}

#[must_use]
/// Computes reset textarea js for the component's markup or client-side bindings.
pub fn resetTextareaJS(name: &str) -> String {
    format!("; var ta = evt.target.elements.{name}; if(ta) {{ ta.style.height = 'auto'; }}")
}

#[must_use]
/// Computes char count id for the component's markup or client-side bindings.
pub fn charCountID(props: &ChatInputProps) -> String {
    format!("char-count-{}", props.get_name())
}

#[must_use]
/// Computes build auto resize and char count attrs for the component's markup or client-side bindings.
pub fn buildAutoResizeAndCharCountAttrs(props: &ChatInputProps) -> BTreeMap<String, String> {
    let mut js = autoResizeJS().to_string();
    if props.show_char_count && props.max_length > 0 {
        js.push_str(&charCountInputJS(&charCountID(props), props.max_length));
    }
    BTreeMap::from([("data-on:input".to_string(), js)])
}

#[must_use]
/// Computes simple chat input container class for the component's markup or client-side bindings.
pub fn simpleChatInputContainerClass(props: &ChatInputProps) -> String {
    if props.class.is_empty() {
        "w-full".to_string()
    } else {
        props.class.clone()
    }
}

#[must_use]
/// Computes build submit handler for the component's markup or client-side bindings.
pub fn buildSubmitHandler(props: &ChatInputProps) -> String {
    let loading_signal = props.get_loading_signal();
    let data_model = props.get_data_model();
    let name = props.get_name();
    let mut base = format!(
        "evt.preventDefault(); var inputVal = evt.target.elements.{name}.value.trim(); if(!inputVal) return;"
    );
    // String formatting with only native string/integer arguments cannot return fmt::Error.
    let _ = write!(
        base,
        " ${loading_signal} = true; if(window.forceScrollToBottom) window.forceScrollToBottom();"
    );
    if !props.form_action.is_empty() && !props.csrf_token.is_empty() {
        let _ = write!(
            base,
            " @post('{}', {{contentType: 'form', headers: {{'X-CSRF-Token': '{}'}}}});",
            props.form_action, props.csrf_token
        );
    }
    let _ = write!(
        base,
        " evt.target.elements.{name}.value = ''; ${data_model} = ''"
    );
    base.push_str(&resetTextareaJS(name));
    if props.show_char_count && props.max_length > 0 {
        let _ = write!(
            base,
            "; var cc = document.getElementById('{}'); if(cc) cc.textContent = '0 / {}'",
            charCountID(props),
            props.max_length
        );
    }
    if !props.on_submit_extra.is_empty() {
        base.push_str("; ");
        base.push_str(&props.on_submit_extra);
    }
    base
}

/// Computes arrow up icon for the component's markup or client-side bindings.
fn arrow_up_icon() -> Markup {
    html! {
        svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" {
            path d="m5 12 7-7 7 7" {}
            path d="M12 19V5" {}
        }
    }
}

/// Resolves the `data-on:input` expression for auto-resize and optional character counting without `BTreeMap` allocation.
fn auto_resize_input_js(props: &ChatInputProps) -> std::borrow::Cow<'static, str> {
    if props.show_char_count && props.max_length > 0 {
        std::borrow::Cow::Owned(format!(
            "{}; var cc = document.getElementById('char-count-{}'); if(cc) cc.textContent = evt.target.value.length + ' / {}'",
            autoResizeJS(),
            props.get_name(),
            props.max_length
        ))
    } else {
        std::borrow::Cow::Borrowed(autoResizeJS())
    }
}

/// Computes submit icon button for the component's markup or client-side bindings.
fn submit_icon_button(props: &ChatInputProps, loading_signal: Option<&str>) -> Markup {
    let label = if props.submit_button_text.is_empty() {
        "Send"
    } else {
        props.submit_button_text.as_str()
    };
    let button_classes = ButtonProps::default()
        .with_variant(shared::VARIANT_PRIMARY)
        .with_size(shared::SIZE_XS)
        .with_class("absolute right-2.5 bottom-2.5 w-8 h-8 rounded-full aspect-square p-0")
        .build_classes();
    html! {
        button
            type="submit"
            class=(button_classes)
            aria-label=(label)
            data-show=[loading_signal.map(|signal| shared::prefixed("!$", signal))]
        {
            (arrow_up_icon())
        }
    }
}

/// Computes stop icon button for the component's markup or client-side bindings.
fn stop_icon_button(props: &ChatInputProps) -> Markup {
    let label = if props.stop_button_text.is_empty() {
        "Stop"
    } else {
        props.stop_button_text.as_str()
    };
    let button_classes = ButtonProps::default()
        .with_variant(shared::VARIANT_DESTRUCTIVE)
        .with_size(shared::SIZE_XS)
        .with_loading(true)
        .with_class("absolute right-2.5 bottom-2.5 w-8 h-8 rounded-full aspect-square p-0")
        .build_classes();
    let signal = props.get_loading_signal();
    html! {
        button
            type="button"
            class=(button_classes)
            disabled
            aria-label=(label)
            aria-busy="true"
            data-show=(maud::display(format_args!("${signal}")))
            data-on:click=(maud::display(format_args!("${signal} = false")))
            style="display:none"
        {
            (loadingSpinner())
        }
    }
}

/// Renders chat input markup with an extra trailing class appended without cloning `props`.
pub(crate) fn render_chat_input_with_extra_class(
    props: &ChatInputProps,
    extra_class: &str,
) -> Markup {
    let form_attrs = &props.attributes;
    let textarea_attrs = &props.textarea_attributes;
    let container_classes = [
        "flex-shrink-0 bg-background border-t border-border px-3 py-2",
        if props.sticky_bottom {
            "sticky bottom-0"
        } else {
            ""
        },
        props.class.as_str(),
        extra_class,
    ];
    let textarea_classes = [
        "w-full focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-1 placeholder:text-muted-foreground disabled:cursor-not-allowed disabled:opacity-50 transition-all duration-150 text-sm rounded-[var(--radius)] resize-none border border-input bg-input p-3 pr-12",
        props.textarea_class.as_str(),
    ];
    let placeholder = if props.placeholder.is_empty() {
        "Type a message..."
    } else {
        props.placeholder.as_str()
    };
    let on_input = auto_resize_input_js(props);
    let loading_signal = props.get_loading_signal();
    html! {
        div class=(shared::render_classes(&container_classes)) {
            form
                method="POST"
                class="w-full"
                id=[if props.form_id.is_empty() { None } else { Some(props.form_id.as_str()) }]
                data-chat-form="true"
                data-on:submit=(buildSubmitHandler(props))
                data-testid=[shared::attr_value(form_attrs, "data-testid")]
            {
                @if !props.csrf_token.is_empty() {
                    input type="hidden" name=(props.get_csrf_field_name()) value=(&props.csrf_token);
                }
                div class="relative" {
                    textarea
                        name=(props.get_name())
                        placeholder=(placeholder)
                        aria-label=(placeholder)
                        rows=(props.get_rows())
                        class=(shared::render_classes(&textarea_classes))
                        style=(props.build_textarea_style())
                        required[props.submission.required]
                        maxlength=[if props.max_length > 0 { Some(props.max_length) } else { None }]
                        data-on:keydown=[if props.submission.disable_enter_submit { None } else { Some("if(evt.key === 'Enter' && !evt.shiftKey) { evt.preventDefault(); if(evt.target.value.trim()) evt.target.form.requestSubmit(); }") }]
                        data-on:input=(on_input.as_ref())
                        data-bind=(props.get_data_model())
                        data-attr:disabled=[props.show_loading_state.then(|| shared::prefixed("$", loading_signal))]
                        id=[shared::attr_value(textarea_attrs, "id")]
                        data-testid=[shared::attr_value(textarea_attrs, "data-testid")]
                    {
                        (&props.value)
                    }
                    @if props.show_loading_state {
                        (submit_icon_button(props, Some(loading_signal)))
                        (stop_icon_button(props))
                    } @else {
                        (submit_icon_button(props, None))
                    }
                }
            }
            @if !props.keyboard_hint.is_empty() || (props.show_char_count && props.max_length > 0) {
                div class="flex justify-between items-center mt-1.5 px-1" {
                    @if !props.keyboard_hint.is_empty() && !props.submission.disable_enter_submit {
                        p class="text-[11px] text-muted-foreground" aria-hidden="true" {
                            (&props.keyboard_hint)
                        }
                    } @else {
                        span {}
                    }
                    @if props.show_char_count && props.max_length > 0 {
                        p id=(maud::display(format_args!("char-count-{}", props.get_name()))) class="text-[11px] text-muted-foreground" {
                            "0 / " (props.max_length)
                        }
                    }
                }
            }
        }
    }
}

#[must_use]
/// Renders chat input markup. Emits client-side event bindings for its controls.
pub fn ChatInput(props: &ChatInputProps) -> Markup {
    render_chat_input_with_extra_class(props, "")
}

/// Renders simple chat input markup with an extra trailing class appended without cloning `props`.
pub(crate) fn render_simple_chat_input_with_extra_class(
    props: &ChatInputProps,
    extra_class: &str,
) -> Markup {
    let container_classes = if props.class.is_empty() && extra_class.is_empty() {
        ["w-full", ""]
    } else {
        [props.class.as_str(), extra_class]
    };
    let textarea_classes = [
        "w-full focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-1 placeholder:text-muted-foreground disabled:cursor-not-allowed disabled:opacity-50 transition-all duration-150 text-sm rounded-[var(--radius)] resize-none border border-input bg-input py-2.5 px-3",
        props.textarea_class.as_str(),
    ];
    let placeholder = if props.placeholder.is_empty() {
        "Type a message..."
    } else {
        props.placeholder.as_str()
    };
    let submit_text = if props.submit_button_text.is_empty() {
        "Send"
    } else {
        props.submit_button_text.as_str()
    };
    let on_input = auto_resize_input_js(props);
    let loading_signal = props.get_loading_signal();
    html! {
        div class=(shared::render_classes(&container_classes)) {
            div class="space-y-3" {
                div class="relative w-full" {
                    textarea
                        name=(props.get_name())
                        placeholder=(placeholder)
                        rows=(props.get_rows())
                        class=(shared::render_classes(&textarea_classes))
                        style=(props.build_textarea_style())
                        required[props.submission.required]
                        data-on:input=(on_input.as_ref())
                        data-bind=(props.get_data_model())
                        data-attr:disabled=[props.show_loading_state.then(|| shared::prefixed("$", loading_signal))]
                    {
                        (&props.value)
                    }
                }
                (Button(&ButtonProps::default()
                    .with_type("button")
                    .with_variant(shared::VARIANT_PRIMARY)
                    .with_size(shared::SIZE_MD)
                    .with_full_width(true)
                    .with_class("flex items-center justify-center gap-2"),
                    html! { (submit_text) }))
            }
        }
    }
}

#[must_use]
/// Renders simple chat input markup. Emits client-side event bindings for its controls.
pub fn SimpleChatInput(props: &ChatInputProps) -> Markup {
    render_simple_chat_input_with_extra_class(props, "")
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies helpers cover defaults builders datastar and submit handler.
    fn helpers_cover_defaults_builders_datastar_and_submit_handler() {
        let props = ChatInputProps::default();
        assert_eq!(props.get_name(), "message");
        assert_eq!(props.get_data_model(), "message");
        assert_eq!(props.get_loading_signal(), "isLoading");
        assert_eq!(props.get_placeholder(), "Type a message...");
        assert_eq!(props.get_submit_button_text(), "Send");
        assert_eq!(props.get_stop_button_text(), "Stop");
        assert_eq!(props.get_rows(), 1);
        assert_eq!(props.get_csrf_field_name(), "_csrf");
        assert_eq!(
            props.build_container_classes(),
            "flex-shrink-0 bg-background border-t border-border px-3 py-2 sticky bottom-0"
        );
        assert_eq!(
            props.build_textarea_style(),
            "max-height: 200px; overflow-y: auto;"
        );
        assert_eq!(
            autoResizeJS(),
            "evt.target.style.height = 'auto'; evt.target.style.height = Math.min(evt.target.scrollHeight, 200) + 'px'"
        );
        assert_eq!(
            charCountInputJS("cc", 100),
            "; var cc = document.getElementById('cc'); if(cc) cc.textContent = evt.target.value.length + ' / 100'"
        );
        assert_eq!(
            resetTextareaJS("body"),
            "; var ta = evt.target.elements.body; if(ta) { ta.style.height = 'auto'; }"
        );
        assert_eq!(charCountID(&props), "char-count-message");

        let datastar = props.build_datastar_textarea_attrs();
        assert_eq!(
            datastar.get("data-bind").map(String::as_str),
            Some("message")
        );
        assert_eq!(
            datastar.get("data-attr:disabled").map(String::as_str),
            Some("$isLoading")
        );

        let built = ChatInputProps::default()
            .with_name("")
            .with_data_model("")
            .with_loading_signal("")
            .with_placeholder("Ask")
            .with_submit_button_text("Post")
            .with_stop_button_text("Cancel")
            .with_rows(0)
            .with_csrf_field_name("")
            .with_sticky_bottom(false)
            .with_size(shared::SIZE_LG)
            .with_class("custom")
            .with_min_height("80px")
            .with_show_loading_state(false);
        assert_eq!(built.get_name(), "message");
        assert_eq!(built.get_data_model(), "message");
        assert_eq!(built.get_loading_signal(), "isLoading");
        assert_eq!(built.get_placeholder(), "Ask");
        assert_eq!(built.get_submit_button_text(), "Post");
        assert_eq!(built.get_stop_button_text(), "Cancel");
        assert_eq!(built.get_rows(), 1);
        assert_eq!(built.get_csrf_field_name(), "_csrf");
        assert_eq!(built.size, shared::SIZE_LG);
        assert_eq!(
            built.build_container_classes(),
            "flex-shrink-0 bg-background border-t border-border px-3 py-2 custom"
        );
        assert_eq!(
            built.build_textarea_style(),
            "height: auto; min-height: 80px; max-height: 200px; overflow-y: auto;"
        );
        assert_eq!(
            built
                .build_datastar_textarea_attrs()
                .get("data-attr:disabled"),
            None
        );
    }

    #[test]
    /// Verifies submit and autoresize helpers cover csrf charcount and extra js.
    fn submit_and_autoresize_helpers_cover_csrf_charcount_and_extra_js() {
        let props = ChatInputProps::default()
            .with_name("body")
            .with_data_model("draft")
            .with_loading_signal("busy")
            .with_form_action("/chat")
            .with_csrf_token("token")
            .with_show_char_count(true)
            .with_max_length(280)
            .with_on_submit_extra("window.afterSubmit()");
        let auto = buildAutoResizeAndCharCountAttrs(&props);
        assert_eq!(
            auto.get("data-on:input").map(String::as_str),
            Some(
                "evt.target.style.height = 'auto'; evt.target.style.height = Math.min(evt.target.scrollHeight, 200) + 'px'; var cc = document.getElementById('char-count-body'); if(cc) cc.textContent = evt.target.value.length + ' / 280'"
            )
        );
        assert_eq!(
            buildSubmitHandler(&props),
            "evt.preventDefault(); var inputVal = evt.target.elements.body.value.trim(); if(!inputVal) return; $busy = true; if(window.forceScrollToBottom) window.forceScrollToBottom(); @post('/chat', {contentType: 'form', headers: {'X-CSRF-Token': 'token'}}); evt.target.elements.body.value = ''; $draft = ''; var ta = evt.target.elements.body; if(ta) { ta.style.height = 'auto'; }; var cc = document.getElementById('char-count-body'); if(cc) cc.textContent = '0 / 280'; window.afterSubmit()"
        );
    }

    #[test]
    /// Verifies chat input renders form textarea datastar buttons hint and count.
    fn chat_input_renders_form_textarea_datastar_buttons_hint_and_count() {
        let rendered = ChatInput(
            &ChatInputProps::default()
                .with_name("body")
                .with_placeholder("<Ask>")
                .with_value("<Hello>")
                .with_form_id("chat-form")
                .with_form_action("/chat")
                .with_csrf_token("csrf")
                .with_submit_button_text("Send it")
                .with_stop_button_text("Stop it")
                .with_data_model("draft")
                .with_loading_signal("busy")
                .with_class("outer")
                .with_textarea_class("textarea")
                .with_textarea_attribute("data-testid", "textarea")
                .with_keyboard_hint("Enter to send")
                .with_max_length(100)
                .with_show_char_count(true)
                .with_attribute("data-testid", "form"),
        )
        .into_string();
        assert!(rendered.starts_with("<div class=\"flex-shrink-0 bg-background border-t border-border px-3 py-2 sticky bottom-0 outer\">"));
        assert!(rendered.contains("<form method=\"POST\" class=\"w-full\" id=\"chat-form\" data-chat-form=\"true\" data-on:submit=\"evt.preventDefault(); var inputVal = evt.target.elements.body.value.trim();"));
        assert!(rendered.contains("data-testid=\"form\""));
        assert!(rendered.contains("<input type=\"hidden\" name=\"_csrf\" value=\"csrf\">"));
        assert!(rendered.contains(
            "name=\"body\" placeholder=\"&lt;Ask&gt;\" aria-label=\"&lt;Ask&gt;\" rows=\"1\""
        ));
        assert!(rendered.contains("required maxlength=\"100\""));
        assert!(rendered.contains("data-on:keydown=\"if(evt.key === 'Enter' &amp;&amp; !evt.shiftKey) { evt.preventDefault(); if(evt.target.value.trim()) evt.target.form.requestSubmit(); }\""));
        assert!(rendered.contains("data-on:input=\"evt.target.style.height = 'auto';"));
        assert!(rendered.contains("document.getElementById('char-count-body')"));
        assert!(rendered.contains("evt.target.value.length + ' / 100'"));
        assert!(
            rendered.contains(
                "data-bind=\"draft\" data-attr:disabled=\"$busy\" data-testid=\"textarea\""
            )
        );
        assert!(rendered.contains("&lt;Hello&gt;</textarea>"));
        assert!(rendered.contains("data-show=\"!$busy\""));
        assert!(rendered.contains("aria-label=\"Send it\""));
        assert!(rendered.contains("data-show=\"$busy\""));
        assert!(rendered.contains("data-on:click=\"$busy = false\""));
        assert!(rendered.contains("aria-label=\"Stop it\""));
        assert!(rendered.contains(
            "<p class=\"text-[11px] text-muted-foreground\" aria-hidden=\"true\">Enter to send</p>"
        ));
        assert!(rendered.contains(
            "<p id=\"char-count-body\" class=\"text-[11px] text-muted-foreground\">0 / 100</p>"
        ));
    }

    #[test]
    /// Verifies chat input renders no loading state and disabled enter variations.
    fn chat_input_renders_no_loading_state_and_disabled_enter_variations() {
        let rendered = ChatInput(
            &ChatInputProps::default()
                .with_show_loading_state(false)
                .with_disable_enter_submit(true)
                .with_required(false)
                .with_max_length(0)
                .with_keyboard_hint("Hidden because disabled"),
        )
        .into_string();
        assert!(!rendered.contains("data-attr:disabled"));
        assert!(!rendered.contains("data-on:keydown"));
        assert!(!rendered.contains("required"));
        assert!(!rendered.contains("maxlength"));
        assert!(!rendered.contains("data-show=\"$isLoading\""));
        assert!(rendered.contains("<span></span>"));
        assert!(rendered.contains("aria-label=\"Send\""));
    }

    #[test]
    /// Verifies simple chat input renders minimal layout and button.
    fn simple_chat_input_renders_minimal_layout_and_button() {
        assert_eq!(
            simpleChatInputContainerClass(&ChatInputProps::default()),
            "w-full"
        );
        assert_eq!(
            simpleChatInputContainerClass(&ChatInputProps::default().with_class("panel")),
            "panel"
        );
        let rendered = SimpleChatInput(
            &ChatInputProps::default()
                .with_name("query")
                .with_placeholder("Ask")
                .with_rows(3)
                .with_value("<draft>")
                .with_submit_button_text("Run")
                .with_class("panel"),
        )
        .into_string();
        assert!(rendered.starts_with(
            "<div class=\"panel\"><div class=\"space-y-3\"><div class=\"relative w-full\">"
        ));
        assert!(rendered.contains("name=\"query\" placeholder=\"Ask\" rows=\"3\""));
        assert!(rendered.contains("data-bind=\"message\" data-attr:disabled=\"$isLoading\""));
        assert!(rendered.contains("&lt;draft&gt;</textarea>"));
        assert!(rendered.contains("w-full"));
        assert!(rendered.contains(">Run</button>"));
    }
}
