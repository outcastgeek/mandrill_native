//! `effect_html` and `@ui-sdk/web` rendering for the relation control.
//!
//! The control renders only a valid state: the `<ui-field-set>` / `<fieldset>` and
//! its `<legend>`, the localized help and required marker, the optional search
//! `<ui-field>` / `<ui-input>` and `<ui-button>` action, the related-row editor or
//! `<ui-select>` control with its rejected-selection transport and selected links,
//! the declared operation buttons (with an agent-safe `<ui-alert-dialog>` carrying
//! `data-agent-confirm` for destructive `delete_related` actions), the issue list,
//! the status line, and the pagination links.
//!
//! Zero utility classes or inline styles are emitted; every element exposes
//! semantic `data-cms-part` / `data-tone` / `data-variant` attributes and preserves
//! all identities, ARIA relationships, hidden transport fields, and Datastar
//! attributes from the caller's maps.

use std::collections::BTreeMap;

use effect_html::attrs::bool_attr;
use effect_html::ui_sdk::{UiButton, UiField, UiInput, UiLinkButton, UiSelect, UiSelectItem};
use effect_html::{SharedHtml, html};

use super::super::localized_tabs::{localized_submit_control_attributes, quoted_js_bytes};
use super::{
    RelationFormActionInput, RelationFormState, RelationFormValue, RelationRejectedSelectionDraft,
    relation_form_description_ids,
};

fn non_empty_owned(value: &str) -> Option<String> {
    let trimmed = value.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

struct RelationControlView {
    id: String,
    description_ids: Option<String>,
    label: String,
    required: bool,
    required_label: String,
    help: String,
    help_id: String,
    search_controls: Option<(SharedHtml, SharedHtml)>,
    body: SharedHtml,
    actions: Vec<SharedHtml>,
    errors_id: String,
    issues: Vec<String>,
    status_id: String,
    status_text: String,
    pagination: Option<SharedHtml>,
}

struct RelationRowView {
    id: String,
    label: String,
    errors_id: String,
    rendered: Option<SharedHtml>,
    issues: Vec<String>,
    actions: Vec<SharedHtml>,
}

struct RelationSelectOptionView {
    value: String,
    label: String,
}

/// Render the relation control.
#[must_use]
pub fn relation_control(state: &RelationFormState) -> SharedHtml {
    if !state.valid() {
        return SharedHtml::empty();
    }
    let Some(value) = state.value.as_ref() else {
        return SharedHtml::empty();
    };
    let view = build_relation_control_view(state, value);

    SharedHtml::from_node(html! {
        ui-field-set data-cms-part="relation-fieldset" {
            fieldset
                id=(view.id)
                aria-describedby=[view.description_ids]
                data-cms-part="relation-control"
            {
                legend data-cms-part="relation-legend" {
                    (view.label)
                    @if view.required {
                        span data-cms-part="relation-required" { (view.required_label) }
                    }
                }
                @if !view.help.is_empty() {
                    ui-field-description id=(view.help_id) data-cms-part="relation-help" {
                        (view.help)
                    }
                }
                @if let Some((search_input, search_action)) = view.search_controls.as_ref() {
                    div data-cms-part="relation-search-bar" {
                        (search_input)
                        (search_action)
                    }
                }
                (view.body)
                @if !view.actions.is_empty() {
                    div data-cms-part="relation-actions" {
                        @for action in &view.actions {
                            (action)
                        }
                    }
                }
                @if !view.issues.is_empty() {
                    ul
                        id=(view.errors_id)
                        role="alert"
                        data-cms-part="relation-errors"
                        data-tone="danger"
                    {
                        @for message in &view.issues {
                            li data-cms-part="relation-error-item" { (message) }
                        }
                    }
                }
                p id=(view.status_id) role="status" data-cms-part="relation-status" {
                    (view.status_text)
                }
                @if let Some(pagination) = view.pagination.as_ref() {
                    (pagination)
                }
            }
        }
    })
}

fn build_relation_control_view(
    state: &RelationFormState,
    value: &RelationFormValue,
) -> RelationControlView {
    let required = super::relation_form_required(&value.descriptor);
    let is_related_rows = value
        .descriptor
        .definition()
        .map_or_default(|definition| definition.editor.control)
        == "related_rows";
    let body = if is_related_rows {
        relation_rows_control(state)
    } else {
        relation_selection_body(state, value)
    };
    let status_text = if value.options.is_empty() && value.rows.is_empty() {
        value.labels.empty.clone()
    } else {
        value.labels.status.clone()
    };

    RelationControlView {
        id: value.id.clone(),
        description_ids: non_empty_owned(relation_form_description_ids(state).as_str()),
        label: value.labels.label.clone(),
        required,
        required_label: value.labels.required.clone(),
        help: value.labels.help.clone(),
        help_id: format!("{}-help", value.id),
        search_controls: value
            .searchable
            .then(|| (relation_search_input(state), relation_search_action(state))),
        body,
        actions: value
            .actions
            .iter()
            .map(|action| relation_operation_button(action, value.labels.label.as_str()))
            .collect(),
        errors_id: format!("{}-errors", value.id),
        issues: value
            .issues
            .iter()
            .map(|issue| issue.message.clone())
            .collect(),
        status_id: format!("{}-status", value.id),
        status_text,
        pagination: relation_pagination(value),
    }
}

fn relation_selection_body(
    state: &RelationFormState,
    value: &RelationFormValue,
) -> SharedHtml {
    let select_node = relation_select(state);
    let rejected_controls: Vec<SharedHtml> = value
        .rejected_selections
        .iter()
        .map(|draft| relation_rejected_selection(state, draft))
        .collect();
    let selected_links: Vec<(String, String)> = state
        .lookup_selected()
        .into_iter()
        .filter_map(|record| {
            let href = record.href();
            (!href.is_empty()).then(|| (href, record.label()))
        })
        .collect();

    SharedHtml::from_node(html! {
        (select_node)
        @for rejected in &rejected_controls {
            (rejected)
        }
        @if !selected_links.is_empty() {
            div data-cms-part="relation-selected-links" {
                @for (href, record_label) in &selected_links {
                    UiLinkButton
                        href=(href.as_str())
                        data-cms-part="relation-selected-link"
                        data-variant="outline"
                    {
                        (record_label)
                    }
                }
            }
        }
    })
}

fn relation_pagination(value: &RelationFormValue) -> Option<SharedHtml> {
    if value.previous_href.is_empty() && value.next_href.is_empty() {
        return None;
    }
    let pagination_label = value.labels.pagination.clone();
    let previous_href = value.previous_href.clone();
    let previous_label = value.previous_label.clone();
    let previous_attrs =
        relation_navigation_attributes(&value.previous_attributes, &value.id, "previous");
    let next_href = value.next_href.clone();
    let next_label = value.next_label.clone();
    let next_attrs = relation_navigation_attributes(&value.next_attributes, &value.id, "next");

    Some(SharedHtml::from_node(html! {
        nav aria-label=(pagination_label) data-cms-part="relation-pagination" {
            @if !previous_href.is_empty() {
                UiLinkButton
                    href=(previous_href.as_str())
                    data-cms-part="relation-pagination-previous"
                    data-variant="outline"
                    ..previous_attrs
                {
                    (previous_label)
                }
            }
            @if !next_href.is_empty() {
                UiLinkButton
                    href=(next_href.as_str())
                    data-cms-part="relation-pagination-next"
                    data-variant="outline"
                    ..next_attrs
                {
                    (next_label)
                }
            }
        }
    }))
}

fn relation_search_input(state: &RelationFormState) -> SharedHtml {
    let Some(value) = state.value.as_ref() else {
        return SharedHtml::empty();
    };
    let input_name = format!("{}.search", value.name);
    let input_id = format!("{}-search", value.id);
    let input_value = crate::byte_text::encoding_text(state.query().search().as_bytes());
    let search_label = value.labels.search.clone();
    let fallback_label = non_empty_owned(value.labels.label.as_str())
        .or_else(|| non_empty_owned(input_name.as_str()));
    let mut attributes = value.search_attributes.clone();
    attributes.insert(
        "data-on:keydown".to_owned(),
        format!(
            "if (evt.key === 'Enter' && !evt.isComposing) {{ evt.preventDefault(); document.getElementById({})?.click(); }}",
            quoted_js_bytes(format!("{}-search-action", value.id).as_bytes())
        ),
    );

    SharedHtml::from_node(html! {
        div data-cms-part="relation-search-field" {
            @if !search_label.is_empty() {
                UiField
                    name=(input_name.as_str())
                    label=(search_label.as_str())
                    data-cms-part="relation-search-ui-field"
                {
                    UiInput
                        input-type="text"
                        id=(input_id.as_str())
                        name=(input_name.as_str())
                        value=(input_value.as_str())
                        data-cms-part="relation-search-input"
                        ..attributes;
                }
            } @else {
                UiInput
                    input-type="text"
                    id=(input_id.as_str())
                    name=(input_name.as_str())
                    value=(input_value.as_str())
                    aria-label=[fallback_label]
                    data-cms-part="relation-search-input"
                    ..attributes;
            }
        }
    })
}

fn relation_search_action(state: &RelationFormState) -> SharedHtml {
    let Some(value) = state.value.as_ref() else {
        return SharedHtml::empty();
    };
    let mut attributes = value.search_action_attributes.clone();
    attributes.insert("id".to_owned(), format!("{}-search-action", value.id));
    let action_label = value.labels.search_action.clone();

    SharedHtml::from_node(html! {
        UiButton
            button-type="button"
            data-cms-part="relation-search-action"
            data-variant="outline"
            ..attributes
        {
            (action_label)
        }
    })
}

fn relation_select(state: &RelationFormState) -> SharedHtml {
    let Some(value) = state.value.as_ref() else {
        return SharedHtml::empty();
    };
    let definition = value.descriptor.definition().unwrap_or_default();
    let multiple =
        definition.cardinality == "one_to_many" || definition.cardinality == "many_to_many";
    let required = super::relation_form_required(&value.descriptor);
    let invalid_str = if value.issues.is_empty() {
        "false"
    } else {
        "true"
    };
    let select_id = format!("{}-selection", value.id);
    let name = value.name.clone();
    let choose_label = value.labels.choose.clone();
    let placeholder = (!multiple)
        .then(|| non_empty_owned(choose_label.as_str()))
        .flatten();
    let select_label = non_empty_owned(value.labels.label.as_str());
    let description_ids = non_empty_owned(relation_form_description_ids(state).as_str());
    let selected_values: Vec<&str> = value
        .options
        .iter()
        .filter(|option| option.selected)
        .map(|option| option.value.as_str())
        .collect();
    let default_value = if multiple {
        (!selected_values.is_empty()).then(|| selected_values.join(", "))
    } else {
        selected_values
            .first()
            .copied()
            .and_then(non_empty_owned)
    };
    let options: Vec<RelationSelectOptionView> = value
        .options
        .iter()
        .map(|option| RelationSelectOptionView {
            value: option.value.clone(),
            label: option.label.clone(),
        })
        .collect();

    SharedHtml::from_node(html! {
        @let multi_attr = bool_attr("multiple", multiple);
        UiSelect
            id=(select_id.as_str())
            name=(name.as_str())
            default-value=[default_value]
            placeholder=[placeholder]
            label=[select_label]
            required=(required)
            data-cms-part="relation-select"
            aria-describedby=[description_ids]
            aria-invalid=(invalid_str)
            ..multi_attr
        {
            @if !multiple && !required && !choose_label.is_empty() {
                UiSelectItem value="" { (choose_label) }
            }
            @for option in &options {
                UiSelectItem value=(option.value.as_str()) { (option.label) }
            }
        }
    })
}

fn relation_rejected_selection(
    state: &RelationFormState,
    draft: &RelationRejectedSelectionDraft,
) -> SharedHtml {
    let Some(value) = state.value.as_ref() else {
        return SharedHtml::empty();
    };
    let rejected_id = format!("{}-rejected-{}", value.id, draft.key);
    let rejected_keys_name = format!("{}.rejected_keys", value.name);
    let rejected_name = format!("{}.rejected", value.name);
    let draft_key = draft.key.clone();
    let draft_raw = draft.raw.clone();
    let unavailable_label = value.labels.unavailable.clone();
    let remove_button = relation_remove_rejected_button(state, draft.key.as_str());

    SharedHtml::from_node(html! {
        div
            id=(rejected_id)
            role="alert"
            data-cms-part="relation-rejected-selection"
            data-tone="danger"
        {
            input
                type="hidden"
                name=(rejected_keys_name)
                value=(draft_key)
                data-relation-rejected-transport="true";
            input
                type="hidden"
                name=(rejected_name)
                value=(draft_raw)
                data-relation-rejected-transport="true";
            p data-cms-part="relation-rejected-message" data-tone="danger" {
                (unavailable_label)
            }
            code data-cms-part="relation-rejected-value" { (draft_raw) }
            (remove_button)
        }
    })
}

fn relation_remove_rejected_button(state: &RelationFormState, key: &str) -> SharedHtml {
    let Some(value) = state.value.as_ref() else {
        return SharedHtml::empty();
    };
    let mut attributes = BTreeMap::new();
    attributes.insert("name".to_owned(), format!("{}.rejected_remove", value.name));
    attributes.insert("value".to_owned(), key.to_owned());
    attributes.insert("formnovalidate".to_owned(), "true".to_owned());
    let submit_attributes = localized_submit_control_attributes(attributes);
    let remove_label = value.labels.remove_rejected.clone();

    SharedHtml::from_node(html! {
        UiButton
            button-type="submit"
            data-cms-part="relation-remove-rejected"
            data-variant="outline"
            ..submit_attributes
        {
            (remove_label)
        }
    })
}

fn relation_rows_control(state: &RelationFormState) -> SharedHtml {
    let Some(value) = state.value.as_ref() else {
        return SharedHtml::empty();
    };
    let mut rows = Vec::with_capacity(value.rows.len());
    for row in &value.rows {
        let id = row.id();
        let label = row.label();
        let errors_id = format!("{id}-errors");
        let rendered = value.render_row.as_ref().map(|render_row| render_row(row));
        let issues = row
            .issues()
            .into_iter()
            .map(|issue| issue.message)
            .collect();
        let actions = row
            .actions()
            .iter()
            .map(|action| relation_operation_button(action, label.as_str()))
            .collect();
        rows.push(RelationRowView {
            id,
            label,
            errors_id,
            rendered,
            issues,
            actions,
        });
    }

    SharedHtml::from_node(html! {
        div data-cms-part="relation-rows" {
            @for row in &rows {
                ui-field-set data-cms-part="relation-row-fieldset" {
                    fieldset id=(row.id) data-cms-part="relation-row" {
                        legend data-cms-part="relation-row-legend" { (row.label) }
                        @if let Some(rendered) = row.rendered.as_ref() {
                            (rendered)
                        }
                        @if !row.issues.is_empty() {
                            ul
                                id=(row.errors_id)
                                role="alert"
                                data-cms-part="relation-row-errors"
                                data-tone="danger"
                            {
                                @for message in &row.issues {
                                    li data-cms-part="relation-error-item" { (message) }
                                }
                            }
                        }
                        @if !row.actions.is_empty() {
                            div data-cms-part="relation-row-actions" {
                                @for action in &row.actions {
                                    (action)
                                }
                            }
                        }
                    }
                }
            }
        }
    })
}

fn relation_operation_button(action: &RelationFormActionInput, context_label: &str) -> SharedHtml {
    let is_destructive = action.operation == "delete_related";
    let aria_label = format!("{} — {context_label}", action.label);
    let action_label = action.label.clone();
    let mut attributes = BTreeMap::new();
    attributes.insert("name".to_owned(), action.name.clone());
    attributes.insert("value".to_owned(), action.value.clone());
    let submit_attributes = localized_submit_control_attributes(attributes);

    if is_destructive {
        return SharedHtml::from_node(html! {
            ui-alert-dialog data-cms-part="relation-delete-confirm" data-tone="danger" {
                ui-alert-dialog-trigger {
                    button
                        type="button"
                        aria-label=(aria_label)
                        data-cms-part="relation-operation-trigger"
                        data-tone="danger"
                    {
                        (action_label)
                    }
                }
                ui-alert-dialog-backdrop hidden {}
                ui-alert-dialog-content hidden {
                    ui-alert-dialog-title { (aria_label) }
                    ui-alert-dialog-description { (aria_label) }
                    div data-cms-part="alert-dialog-actions" {
                        ui-alert-dialog-close {
                            button type="button" data-cms-part="alert-dialog-cancel" {
                                "Cancel"
                            }
                        }
                        ui-alert-dialog-close value="confirm" {
                            button
                                type="submit"
                                aria-label=(aria_label)
                                data-cms-part="relation-operation-confirm"
                                data-tone="danger"
                                data-agent-confirm=(aria_label)
                                ..submit_attributes
                            {
                                (action_label)
                            }
                        }
                    }
                }
            }
        });
    }

    SharedHtml::from_node(html! {
        UiButton
            button-type="submit"
            aria-label=(aria_label)
            data-cms-part="relation-operation"
            data-variant="outline"
            ..submit_attributes
        {
            (action_label)
        }
    })
}

fn relation_navigation_attributes(
    values: &BTreeMap<String, String>,
    id: &str,
    direction: &str,
) -> BTreeMap<String, String> {
    let mut attributes = values.clone();
    attributes.insert("id".to_owned(), format!("{id}-{direction}"));
    attributes
}
