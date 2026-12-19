//! `effect_html` and `@ui-sdk/web` rendering for the localized tabs widget, its alerts and helper panels.
//!
//! Every element and data attribute follows the widget's declared contract:
//! the tabs root (`<ui-tabs>`) and tab list (`<ui-tabs-list>`) carry the declared
//! Datastar defaults and optional caller classes; each tab trigger (`<ui-tabs-tab>`)
//! carries the tab value, click sync action, indicator state attributes, and the
//! tab/panel relationship when a field id exists; each panel (`<ui-tabs-panel>`)
//! stays mounted with pre-upgrade `hidden` state on inactive tabs and renders the
//! panel content, error message, helper stack (authoring panel and media insert
//! helper), and after-helpers.
//!
//! Zero utility classes or inline styles are emitted; consumers style components
//! independently via `@ui-sdk/core/web.css`, `--ui-*` tokens, `[data-slot]`, and
//! semantic `data-cms-part` / `data-state` / `data-tone` attributes.

use std::collections::BTreeMap;

use effect_html::attrs::bool_attr;
use effect_html::ui_sdk::{
    UiButton, UiCheckbox, UiField, UiSelect, UiSelectItem, UiTabs, UiTabsList, UiTabsPanel,
    UiTabsTab, UiTextarea,
};
use effect_html::{SharedHtml, html};
use effect_server::Request;

use crate::localization::TranslateKeyFunc;
use crate::routing::translate;
use crate::validation::VALIDATION_SUMMARY_TITLE_KEY;

use super::authoring::{
    localized_authoring_prepare_run_action_for, localized_authoring_run_action_for,
    localized_authoring_signals_for_widget, localized_authoring_toggle_action_for,
    localized_field_attributes, localized_field_signal_name, localized_form_error_alert_class,
    localized_format_attributes, localized_format_signal_name, localized_tab_field_label,
    localized_tab_indicator_state_expr, localized_tab_indicator_title_expr,
    localized_tab_panel_attributes, localized_tab_required_value,
    localized_tab_trigger_attributes, localized_tabs_default_value, localized_tabs_has_authoring,
    localized_tabs_initial_status, localized_tabs_language, localized_tabs_root_attributes,
    localized_translation_field_format_field_name, localized_translation_field_name_field_name,
    localized_translation_field_value_field_name, localized_translation_scope_field_name,
    localized_translation_source_language_field_name,
    localized_translation_target_language_field_name, localized_transport_disabled_expr_for,
    localized_transport_inactive_expr_for, quoted_js,
};
use super::{
    LOCALIZED_TRANSLATION_WIDGET_KEY_FIELD_NAME, LocalizedFormatOption, LocalizedFormatSelectProps,
    LocalizedMediaToolsProps, LocalizedTab, LocalizedTabsProps, LocalizedTextAreaPanelVM,
    localized_tabs_has_media_tools, media_insert_action,
};

fn presentation_text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

fn non_empty_owned(value: &str) -> Option<String> {
    let trimmed = value.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

struct LocalizedTabView {
    value: String,
    upper_code: String,
    required: bool,
    is_initially_hidden: bool,
    trigger_id: Option<String>,
    trigger_controls: Option<String>,
    trigger_click_expr: String,
    panel_id: Option<String>,
    panel_labelled_by: Option<String>,
    indicator_attrs: BTreeMap<String, String>,
    panel: Option<SharedHtml>,
    error_node: SharedHtml,
    helpers: Option<SharedHtml>,
    after_helpers: Option<SharedHtml>,
}

struct TransportTabView {
    lang: String,
    field_key: String,
    target_disabled: String,
    source_disabled: String,
    field_signal: String,
    format_signal: String,
}

struct LocalizedTabsView {
    root_attributes: BTreeMap<String, String>,
    default_value: String,
    default_value_opt: Option<String>,
    tabs_signals: String,
    aria_label: String,
    caption: String,
    tabs_class: Option<String>,
    list_class: Option<String>,
    panel_card_class: Option<String>,
    panel_content_class: Option<String>,
    tabs: Vec<LocalizedTabView>,
    required_title: Option<String>,
    transport_form: Option<SharedHtml>,
}

/// Render the localized tabs widget.
#[must_use]
pub fn localized_tabs(
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
    props: &LocalizedTabsProps,
) -> SharedHtml {
    let view = build_localized_tabs_view(request, translate_key, props);

    SharedHtml::from_node(html! {
        div data-cms-part="localized-widget" ..view.root_attributes {
            UiTabs
                default-value=[view.default_value_opt]
                orientation="horizontal"
                data-cms-part="localized-tabs"
                class=[view.tabs_class]
                data-default-value=(view.default_value)
                data-signals=(view.tabs_signals)
                data-on:valuechange="$activeTab = evt.detail?.value ?? $activeTab"
            {
                UiTabsList
                    label=(view.aria_label.as_str())
                    data-cms-part="localized-tabs-list"
                    class=[view.list_class]
                {
                    @for tab in &view.tabs {
                        UiTabsTab
                            value=(tab.value.as_str())
                            id=[tab.trigger_id]
                            controls=[tab.trigger_controls]
                            data-cms-part="localized-tab-trigger"
                            data-value=(tab.value)
                            data-on:click=(tab.trigger_click_expr)
                        {
                            span data-cms-part="tab-trigger-label" {
                                span data-cms-part="tab-indicator" ..tab.indicator_attrs {}
                                span data-cms-part="tab-code" { (tab.upper_code) }
                                @if tab.required {
                                    span data-cms-part="tab-required" title=[view.required_title] { "*" }
                                }
                            }
                        }
                    }
                    @if !view.caption.is_empty() {
                        span data-cms-part="tabs-caption" aria-hidden="true" { (view.caption) }
                    }
                }
                div data-cms-part="localized-tabs-panels" class=[view.panel_card_class] {
                    @for tab in &view.tabs {
                        @let panel_bool_attrs = (
                            bool_attr("keep-mounted", true),
                            bool_attr("hidden", tab.is_initially_hidden),
                        );
                        UiTabsPanel
                            value=(tab.value.as_str())
                            id=[tab.panel_id]
                            labelled-by=[tab.panel_labelled_by]
                            data-cms-part="localized-tab-panel"
                            data-value=(tab.value)
                            ..panel_bool_attrs
                        {
                            div data-cms-part="tab-panel-content" class=[view.panel_content_class] {
                                @if let Some(panel) = tab.panel.as_ref() {
                                    (panel)
                                }
                                (tab.error_node)
                                @if let Some(helpers) = tab.helpers.as_ref() {
                                    (helpers)
                                }
                                @if let Some(after_helpers) = tab.after_helpers.as_ref() {
                                    (after_helpers)
                                }
                            }
                        }
                    }
                }
            }
            @if let Some(transport) = view.transport_form.as_ref() {
                (transport)
            }
        }
    })
}

fn build_localized_tabs_view(
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
    props: &LocalizedTabsProps,
) -> LocalizedTabsView {
    let default_value = localized_tabs_default_value(props);
    let aria_label = if props.aria_label.is_empty() {
        translate(translate_key, request, "component.tabs.aria_label")
    } else {
        props.aria_label.clone()
    };
    let has_authoring = localized_tabs_has_authoring(props);
    let has_helper_panels = has_authoring || localized_tabs_has_media_tools(props);
    let (tabs, required_title) = build_localized_tab_views(
        request,
        translate_key,
        props,
        default_value.as_str(),
        has_helper_panels,
    );

    LocalizedTabsView {
        root_attributes: localized_tabs_root_attributes(props),
        default_value_opt: non_empty_owned(default_value.as_str()),
        tabs_signals: format!("{{\"activeTab\":{}}}", quoted_js(default_value.as_str())),
        default_value,
        aria_label,
        caption: props.aria_label.clone(),
        tabs_class: non_empty_owned(props.class.as_str()),
        list_class: non_empty_owned(props.list_class.as_str()),
        panel_card_class: non_empty_owned(props.panel_card_class.as_str()),
        panel_content_class: non_empty_owned(props.panel_content_class.as_str()),
        tabs,
        required_title,
        transport_form: has_authoring.then(|| localized_translation_transport_form(props)),
    }
}

fn build_localized_tab_views(
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
    props: &LocalizedTabsProps,
    default_value: &str,
    has_helper_panels: bool,
) -> (Vec<LocalizedTabView>, Option<String>) {
    let mut required_title: Option<String> = None;
    let mut fallback_error_title: Option<String> = None;
    let mut views = Vec::with_capacity(props.tabs.len());

    for (index, tab) in props.tabs.iter().enumerate() {
        if tab.required && required_title.is_none() {
            required_title = Some(translate(
                translate_key,
                request,
                "localized_tabs.tab_required",
            ));
        }
        let mut trigger_attrs = localized_tab_trigger_attributes(tab);
        let mut panel_attrs = localized_tab_panel_attributes(tab);
        let indicator_attrs = build_tab_indicator_attributes(
            request,
            translate_key,
            props,
            tab,
            &mut fallback_error_title,
        );
        let is_initially_hidden = if default_value.is_empty() {
            index > 0
        } else {
            tab.value != default_value
        };
        let helpers = has_helper_panels
            .then(|| localized_editor_helper_panels(request, translate_key, props, tab));

        views.push(LocalizedTabView {
            value: tab.value.clone(),
            upper_code: tab.value.to_uppercase(),
            required: tab.required,
            is_initially_hidden,
            trigger_id: trigger_attrs.remove("id"),
            trigger_controls: trigger_attrs.remove("aria-controls"),
            trigger_click_expr: format!("$activeTab = {}", quoted_js(tab.value.as_str())),
            panel_id: panel_attrs.remove("id"),
            panel_labelled_by: panel_attrs.remove("aria-labelledby"),
            indicator_attrs,
            panel: tab.panel.clone(),
            error_node: localized_tab_error_message(tab),
            helpers,
            after_helpers: tab.after_helpers.clone(),
        });
    }

    (views, required_title)
}

fn build_tab_indicator_attributes(
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
    props: &LocalizedTabsProps,
    tab: &LocalizedTab,
    fallback_error_title: &mut Option<String>,
) -> BTreeMap<String, String> {
    let mut attrs = BTreeMap::new();
    attrs.insert("data-localized-tab-indicator".to_owned(), "true".to_owned());
    attrs.insert("data-localized-lang".to_owned(), tab.value.clone());
    attrs.insert(
        "data-localized-tab-required".to_owned(),
        localized_tab_required_value(tab.required).to_owned(),
    );

    if tab.error {
        attrs.insert("data-localized-tab-state".to_owned(), "error".to_owned());
        attrs.insert("data-state".to_owned(), "error".to_owned());
        attrs.insert("data-tone".to_owned(), "danger".to_owned());
        let trimmed_error = tab.error_message.trim();
        let title = if trimmed_error.is_empty() {
            fallback_error_title
                .get_or_insert_with(|| {
                    translate(translate_key, request, VALIDATION_SUMMARY_TITLE_KEY)
                        .trim()
                        .to_owned()
                })
                .clone()
        } else {
            trimmed_error.to_owned()
        };
        attrs.insert("title".to_owned(), title);
    } else {
        let initial_state = initial_tab_state(tab);
        let indicator_state = localized_tab_indicator_state_expr(props, tab);
        let indicator_title = localized_tab_indicator_title_expr(props, tab);
        attrs.insert(
            "data-localized-tab-state".to_owned(),
            initial_state.to_owned(),
        );
        attrs.insert("data-state".to_owned(), initial_state.to_owned());
        attrs.insert(
            "data-attr:data-localized-tab-state".to_owned(),
            indicator_state.clone(),
        );
        attrs.insert("data-attr:data-state".to_owned(), indicator_state);
        attrs.insert("data-attr:title".to_owned(), indicator_title);
    }

    attrs
}

const fn initial_tab_state(tab: &LocalizedTab) -> &'static str {
    if tab.error {
        "error"
    } else if tab.required && !tab.has_content {
        "missing"
    } else if tab.has_content {
        "complete"
    } else {
        "empty"
    }
}

fn localized_editor_helper_panels(
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
    props: &LocalizedTabsProps,
    tab: &LocalizedTab,
) -> SharedHtml {
    let auto_translate = localized_tabs_has_authoring(props)
        .then(|| localized_auto_translate_helper(request, translate_key, props, tab));
    let media_insert = if localized_tabs_has_media_tools(props) {
        props.media_tools.as_deref().map(|media_tools| {
            localized_media_insert_helper(
                media_tools,
                tab,
                localized_tab_field_label(tab).as_str(),
            )
        })
    } else {
        None
    };

    SharedHtml::from_node(html! {
        div data-cms-part="localized-helper-stack" {
            @if let Some(panel) = auto_translate.as_ref() {
                (panel)
            }
            @if let Some(media) = media_insert.as_ref() {
                (media)
            }
        }
    })
}

fn localized_auto_translate_helper(
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
    props: &LocalizedTabsProps,
    tab: &LocalizedTab,
) -> SharedHtml {
    let Some(authoring) = props.authoring.as_deref() else {
        return SharedHtml::empty();
    };
    let signals = localized_authoring_signals_for_widget(authoring.widget_key.as_str());
    let checkbox_id = format!("{}-{}", authoring.checkbox_id, tab.value);
    let checkbox_name = authoring.checkbox_name.clone();
    let checkbox_checked = authoring.checkbox_checked;
    let translation_available = authoring.translation_available;
    let auto_translate_label = authoring.auto_translate_label.clone();
    let auto_translate_help = non_empty_owned(authoring.auto_translate_help.as_str());
    let auto_translate_signal = signals.auto_translate;
    let toggle_action = localized_authoring_toggle_action_for(authoring.widget_key.as_str());
    let status_text_expr = format!("${}", signals.status_text);
    let initial_status = localized_tabs_initial_status(props);
    let run_disabled_expr = format!(
        "${} || !${} ? 'true' : null",
        signals.translating, signals.translation_available
    );
    let prepare_run_action = localized_authoring_prepare_run_action_for(props);
    let run_action = localized_authoring_run_action_for(props);
    let translate_now_label = translate(translate_key, request, "localized_tabs.translate_now");

    SharedHtml::from_node(html! {
        div data-cms-part="localized-helper-panel" data-variant="translate" {
            div data-cms-part="localized-helper-row" {
                div data-cms-part="localized-helper-copy" {
                    UiField
                        name=(checkbox_name.as_str())
                        label=(auto_translate_label.as_str())
                        description=[auto_translate_help]
                        data-cms-part="localized-auto-translate-field"
                    {
                        UiCheckbox
                            id=(checkbox_id.as_str())
                            name=(checkbox_name.as_str())
                            value="true"
                            checked=(checkbox_checked)
                            data-cms-part="localized-auto-translate-checkbox"
                            data-auto-translate-toggle="true"
                            data-bind=(auto_translate_signal)
                            data-on:checkedchange=(toggle_action)
                            data-on:change=(toggle_action);
                    }
                }
                div data-cms-part="localized-helper-actions" {
                    span
                        data-cms-part="localized-helper-status"
                        data-auto-translate-status="true"
                        data-text=(status_text_expr)
                        role="status"
                        aria-live="polite"
                    {
                        (initial_status)
                    }
                    UiButton
                        button-type="button"
                        disabled=(!translation_available)
                        data-cms-part="localized-translate-action"
                        data-variant="outline"
                        data-size="sm"
                        data-auto-translate-run="true"
                        data-attr:disabled=(run_disabled_expr)
                        data-on:click=(prepare_run_action)
                        data-on:click__delay.1ms=(run_action)
                    {
                        (translate_now_label)
                    }
                }
            }
        }
    })
}

/// Render the localized tab error message.
#[must_use]
pub fn localized_tab_error_message(tab: &LocalizedTab) -> SharedHtml {
    if !tab.error || tab.error_message.trim().is_empty() {
        return SharedHtml::empty();
    }
    let error_id = format!("{}-error", tab.field_id);
    let message = tab.error_message.clone();
    SharedHtml::from_node(html! {
        p
            id=(error_id)
            role="alert"
            data-cms-part="localized-tab-error"
            data-tone="danger"
        {
            (message)
        }
    })
}

/// Render the live submit error alert.
#[must_use]
pub fn localized_live_submit_error_alert(
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
    class: &str,
) -> SharedHtml {
    let extra_class = non_empty_owned(class);
    let title = translate(translate_key, request, "localized_tabs.form_error_title");
    SharedHtml::from_node(html! {
        div
            role="alert"
            aria-live="assertive"
            data-cms-part="alert"
            data-tone="danger"
            data-localized-submit-error="true"
            class=[extra_class]
            hidden
            data-show="$locSubmitErrorOpen"
            data-attr:hidden="!$locSubmitErrorOpen ? 'true' : null"
        {
            div data-cms-part="alert-body" {
                h3 data-cms-part="alert-title" { (title) }
                p data-cms-part="alert-message" {
                    span data-localized-submit-error-text="true" data-text="$locSubmitErrorText" {}
                }
            }
        }
    })
}

/// Render the live submit blocked alert.
#[must_use]
pub fn localized_live_submit_blocked_alert(
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
    class: &str,
) -> SharedHtml {
    let extra_class = non_empty_owned(class);
    let title = translate(translate_key, request, "localized_tabs.form_blocked_title");
    let blocked_text_expr = "(() => { const root = el.closest('[data-localized-authoring=\"true\"]'); const form = el.closest('form'); if (!(root instanceof HTMLElement) || !(form instanceof HTMLFormElement)) return ''; const widgets = Array.from(form.querySelectorAll('[data-localized-widget=\"true\"]')); const translating = widgets.some((widget) => widget instanceof HTMLElement && String(widget.dataset.localizedTranslating || '') === 'true'); return translating ? String(root.dataset.submitTranslatingText || '') : String(root.dataset.submitBlockedText || ''); })()";
    SharedHtml::from_node(html! {
        div
            role="status"
            aria-live="polite"
            data-cms-part="alert"
            data-tone="warning"
            data-localized-submit-blocked-alert="true"
            class=[extra_class]
            hidden
            data-show="$locSubmitBlocked && !$locSubmitErrorOpen"
            data-attr:hidden="!($locSubmitBlocked && !$locSubmitErrorOpen) ? 'true' : null"
        {
            div data-cms-part="alert-body" {
                h3 data-cms-part="alert-title" { (title) }
                p data-cms-part="alert-message" {
                    span data-localized-submit-blocked-text="true" data-text=(blocked_text_expr) {}
                }
            }
        }
    })
}

/// Render both live submit alerts.
#[must_use]
pub fn localized_live_submit_alerts(
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
    class: &str,
) -> SharedHtml {
    let blocked = localized_live_submit_blocked_alert(request, translate_key, class);
    let error = localized_live_submit_error_alert(request, translate_key, class);
    SharedHtml::from_node(html! {
        (blocked)
        (error)
    })
}

/// Render the localized form error alert.
#[must_use]
pub fn localized_form_error_alert(
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
    message: &str,
) -> SharedHtml {
    let alert_class = non_empty_owned(localized_form_error_alert_class().as_str());
    let title = translate(translate_key, request, "localized_tabs.form_error_title");
    let message = message.to_owned();
    SharedHtml::from_node(html! {
        div
            role="alert"
            aria-live="assertive"
            data-cms-part="alert"
            data-tone="danger"
            data-localized-form-error="true"
            class=[alert_class]
        {
            div data-cms-part="alert-body" {
                h2 data-cms-part="alert-title" { (title) }
                p data-cms-part="alert-message" { (message) }
            }
        }
    })
}

/// Render one localized text-area panel.
#[must_use]
pub fn localized_text_area_panel(input: &LocalizedTextAreaPanelVM) -> SharedHtml {
    let name = input.name.clone();
    let id_opt = non_empty_owned(input.id.as_str());
    let name_opt = non_empty_owned(input.name.as_str());
    let label = input.label.clone();
    let placeholder_opt = non_empty_owned(input.placeholder.as_str());
    let value = presentation_text(input.value.as_bytes());
    let required = input.required;
    let rows = u32::try_from(input.rows).ok().filter(|&count| count > 0);
    let field_attributes = localized_field_attributes(
        input.widget_key.as_str(),
        input.lang.as_str(),
        input.field_key.as_str(),
        None,
    );

    SharedHtml::from_node(html! {
        div data-cms-part="localized-textarea-panel" {
            @if !label.is_empty() {
                UiField
                    name=(name.as_str())
                    label=(label.as_str())
                    required=(required)
                    data-cms-part="localized-editor-field"
                {
                    UiTextarea
                        id=[id_opt]
                        name=[name_opt]
                        value=(value.as_str())
                        placeholder=[placeholder_opt]
                        rows=(rows)
                        required=(required)
                        data-cms-part="localized-editor-textarea"
                        data-content-editor="true"
                        data-content-editor-format="markdown"
                        ..field_attributes;
                }
            } @else {
                UiTextarea
                    id=[id_opt]
                    name=[name_opt]
                    value=(value.as_str())
                    placeholder=[placeholder_opt]
                    rows=(rows)
                    required=(required)
                    aria-label=[name_opt]
                    data-cms-part="localized-editor-textarea"
                    data-content-editor="true"
                    data-content-editor-format="markdown"
                    ..field_attributes;
            }
        }
    })
}

/// Render the content-format select.
#[must_use]
pub fn localized_format_select(props: &LocalizedFormatSelectProps) -> SharedHtml {
    let name = props.input.name.clone();
    let id_opt = non_empty_owned(props.input.id.as_str());
    let name_opt = non_empty_owned(props.input.name.as_str());
    let selected_value = non_empty_owned(presentation_text(props.input.value.as_bytes()).as_str());
    let required = props.input.required;
    let label = props.label.clone();
    let help_text = non_empty_owned(props.help_text.as_str());
    let options: Vec<LocalizedFormatOption> = props.options.clone();
    let format_attributes = localized_format_attributes(
        props.input.widget_key.as_str(),
        props.input.lang.as_str(),
        props.input.field_key.as_str(),
        None,
    );

    SharedHtml::from_node(html! {
        div data-cms-part="localized-format-panel" {
            @if !label.is_empty() {
                UiField
                    name=(name.as_str())
                    label=(label.as_str())
                    description=[help_text]
                    required=(required)
                    data-cms-part="localized-format-field"
                {
                    UiSelect
                        id=[id_opt]
                        name=[name_opt]
                        default-value=[selected_value]
                        required=(required)
                        data-cms-part="localized-format-select"
                        ..format_attributes
                    {
                        @for option in &options {
                            UiSelectItem
                                value=(option.value.as_str())
                                disabled=(option.disabled)
                            {
                                (option.label)
                            }
                        }
                    }
                }
            } @else {
                UiSelect
                    id=[id_opt]
                    name=[name_opt]
                    default-value=[selected_value]
                    label=[name_opt]
                    required=(required)
                    data-cms-part="localized-format-select"
                    ..format_attributes
                {
                    @for option in &options {
                        UiSelectItem
                            value=(option.value.as_str())
                            disabled=(option.disabled)
                        {
                            (option.label)
                        }
                    }
                }
                @if let Some(help) = help_text.as_ref() {
                    p data-cms-part="localized-format-help" { (help) }
                }
            }
        }
    })
}

/// Render the media insert helper for a tab.
#[must_use]
pub fn localized_media_insert_helper(
    media: &LocalizedMediaToolsProps,
    _tab: &LocalizedTab,
    label: &str,
) -> SharedHtml {
    if media.open_url.is_empty() {
        return SharedHtml::empty();
    }
    let click_action = media_insert_action(media);
    let label = label.to_owned();
    SharedHtml::from_node(html! {
        UiButton
            button-type="button"
            data-cms-part="localized-media-insert"
            data-variant="outline"
            data-size="sm"
            data-on:click=(click_action)
        {
            (label)
        }
    })
}

fn localized_translation_transport_form(props: &LocalizedTabsProps) -> SharedHtml {
    let Some(authoring) = props.authoring.as_deref() else {
        return SharedHtml::empty();
    };
    let signals = localized_authoring_signals_for_widget(authoring.widget_key.as_str());
    let disabled_expr = localized_transport_disabled_expr_for(authoring.widget_key.as_str());
    let inactive_expr = localized_transport_inactive_expr_for(authoring.widget_key.as_str());
    let scope = authoring.scope.clone();
    let widget_key = signals.widget_key;
    let source_language_signal = signals.source_language;
    let tabs = build_transport_tab_views(
        props,
        inactive_expr.as_str(),
        source_language_signal.as_str(),
    );

    SharedHtml::from_node(html! {
        div
            hidden
            aria-hidden="true"
            data-cms-part="localized-translation-transport"
            data-localized-translation-transport="true"
        {
            input
                type="hidden"
                name=(localized_translation_scope_field_name())
                value=(scope)
                data-attr:disabled=(disabled_expr);
            input
                type="hidden"
                name=(LOCALIZED_TRANSLATION_WIDGET_KEY_FIELD_NAME)
                value=(widget_key)
                data-attr:disabled=(disabled_expr);
            input
                type="hidden"
                name=(localized_translation_source_language_field_name())
                data-bind=(source_language_signal)
                data-attr:disabled=(disabled_expr);
            @for tab in &tabs {
                input
                    type="hidden"
                    name=(localized_translation_target_language_field_name())
                    value=(tab.lang)
                    data-attr:disabled=(tab.target_disabled);
                input
                    type="hidden"
                    name=(localized_translation_field_name_field_name())
                    value=(tab.field_key)
                    data-attr:disabled=(tab.source_disabled);
                input
                    type="hidden"
                    name=(localized_translation_field_value_field_name())
                    data-bind=(tab.field_signal)
                    data-attr:disabled=(tab.source_disabled);
                input
                    type="hidden"
                    name=(localized_translation_field_format_field_name())
                    data-bind=(tab.format_signal)
                    data-attr:disabled=(tab.source_disabled);
            }
        }
    })
}

fn build_transport_tab_views(
    props: &LocalizedTabsProps,
    inactive_expr: &str,
    source_language_signal: &str,
) -> Vec<TransportTabView> {
    let mut tabs = Vec::with_capacity(props.tabs.len());
    for tab in &props.tabs {
        let field_key = tab.field_key.trim();
        if field_key.is_empty() {
            continue;
        }
        let lang = localized_tabs_language(props, tab.value.as_str());
        let quoted_lang = quoted_js(lang.as_str());
        tabs.push(TransportTabView {
            target_disabled: format!(
                "{inactive_expr} || ${source_language_signal} === {quoted_lang} ? 'true' : null"
            ),
            source_disabled: format!(
                "{inactive_expr} || ${source_language_signal} !== {quoted_lang} ? 'true' : null"
            ),
            field_signal: localized_field_signal_name(
                tab.value.as_str(),
                tab.field_key.as_str(),
                props.normalize_language.as_deref(),
            ),
            format_signal: localized_format_signal_name(
                tab.value.as_str(),
                tab.field_key.as_str(),
                props.normalize_language.as_deref(),
            ),
            lang,
            field_key: field_key.to_owned(),
        });
    }
    tabs
}
