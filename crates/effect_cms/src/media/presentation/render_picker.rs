//! Modal media picker rendered with `effect_html` and unstyled `@ui-sdk/web` components.

use super::render::{MediaRenderContext, get_form, hidden, non_empty, post_form};
use super::{
    MediaPickerItemVM, MediaPickerPageVM, MediaPickerPaginationProps, MediaPickerRenderOptions,
    js_string, media_picker_dismiss_action, media_picker_sort_value, media_scroll_lock_action,
    media_scroll_unlock_when_idle_action,
};
use effect_html::ui_sdk::{
    UiButton, UiDialog, UiField, UiInput, UiInputClear, UiInputGroup, UiSelect, UiSelectItem,
    UiSeparator, UiToolbar,
};
use effect_html::{SharedHtml, html};
use std::collections::BTreeMap;

/// Renders the modal picker with filters, selection controls and attachment submission.
///
/// # Errors
/// Returns [`crate::media::MediaError::Overflow`] if `p.items.len()` exceeds `i64::MAX`,
/// or propagates any pagination rendering error.
pub fn media_picker(
    c: MediaRenderContext<'_>,
    p: &MediaPickerPageVM,
    o: &MediaPickerRenderOptions,
) -> Result<SharedHtml, crate::media::MediaError> {
    let dialog_id = format!("{}-dialog", p.root_id);
    let pagination_markup = media_picker_pagination(c, p, o)?;
    let dismiss = format!(
        "{}; {}",
        media_picker_dismiss_action("mediaPickerOpen", &p.root_id),
        media_picker_focus_fallback_action(&p.target_id, &p.role_default)
    );
    let on_open_change = format!("if (evt.detail && evt.detail.value === false) {{ {dismiss} }}");
    let signals = p.signals.clone();
    let scroll_lock = media_scroll_lock_action();
    let title = c.t("media.picker.title");
    let close_label = c.t("component.dialog.close_aria_label");
    let context_label = p.context_label.trim().to_owned();
    let actions_label = c.t("media.picker.new_resource");
    let create_form = media_picker_create_form(c, p, o);
    let filter_form = media_picker_filter_form(c, p, o);
    let attach_form = media_picker_attach_form(c, p, o, pagination_markup, &dismiss);

    Ok(SharedHtml::from_node(html! {
        UiDialog
            id=(dialog_id.as_str())
            title=(title.as_str())
            open[true]
            close-label=(close_label.as_str())
            class="media-ui-overlay media-ui-picker-dialog"
            data-cms-part="media-picker-dialog"
            data-signals=(signals)
            data-on:load=(scroll_lock)
            data-on:openchange=(on_open_change)
        {
            header data-cms-part="media-picker-header" {
                @if !context_label.is_empty() {
                    span data-cms-part="media-picker-context-badge" data-variant="outline" {
                        (context_label)
                    }
                }
                UiToolbar
                    label=(actions_label.as_str())
                    data-cms-part="media-picker-header-actions"
                {
                    (create_form)
                }
            }
            UiSeparator;
            (filter_form)
            UiSeparator;
            (attach_form)
        }
    }))
}

fn media_picker_pagination(
    c: MediaRenderContext<'_>,
    p: &MediaPickerPageVM,
    o: &MediaPickerRenderOptions,
) -> Result<Option<SharedHtml>, crate::media::MediaError> {
    let item_count = i64::try_from(p.items.len())
        .map_err(|_| crate::media::MediaError::Overflow("picker item count"))?;
    o.pagination
        .as_ref()
        .map(|pagination| {
            pagination(MediaPickerPaginationProps {
                form_id: p.filter_form_id.clone(),
                page: p.page,
                page_size: p.page_size,
                total: p.total,
                pages: p.pages,
                item_count,
                previous_label: c.t("common.pagination.previous"),
                next_label: c.t("common.pagination.next"),
                class: String::new(),
            })
        })
        .transpose()
}

fn media_picker_payload_inputs(
    p: &MediaPickerPageVM,
    o: &MediaPickerRenderOptions,
) -> SharedHtml {
    o.attachment_payload_inputs
        .as_ref()
        .map_or_else(SharedHtml::empty, |f| f(&p.current_attachments))
}

fn media_picker_create_form(
    c: MediaRenderContext<'_>,
    p: &MediaPickerPageVM,
    o: &MediaPickerRenderOptions,
) -> SharedHtml {
    let create_hidden = media_picker_hidden_fields(p);
    let create_state = media_picker_state_hidden_fields(p);
    let create_payload = media_picker_payload_inputs(p, o);
    let create_button = media_picker_create_button(c);
    get_form(
        &p.create_url,
        "media-picker-create-form",
        "",
        SharedHtml::from_node(html! {
            (create_hidden)
            (create_state)
            (create_payload)
            (create_button)
        }),
    )
}

fn media_picker_filter_form(
    c: MediaRenderContext<'_>,
    p: &MediaPickerPageVM,
    o: &MediaPickerRenderOptions,
) -> SharedHtml {
    let filter_hidden = media_picker_hidden_fields(p);
    let filter_status = hidden("status", &p.status);
    let filter_payload = media_picker_payload_inputs(p, o);
    let filter_page = hidden("page", "1");
    let error_msg = p.error_msg.trim().to_owned();
    let filter_row = media_picker_filter_controls(c, p);
    let filter_pills = media_picker_filter_pills(c, p);
    get_form(
        &p.filter_action,
        "media-picker-filter-form",
        &p.filter_form_id,
        SharedHtml::from_node(html! {
            (filter_hidden)
            (filter_status)
            (filter_payload)
            (filter_page)
            div data-cms-part="media-picker-filters" {
                @if !error_msg.is_empty() {
                    div role="alert" data-cms-part="media-alert" data-tone="danger" {
                        (error_msg)
                    }
                }
                (filter_row)
                (filter_pills)
            }
        }),
    )
}

fn media_picker_filter_controls(
    c: MediaRenderContext<'_>,
    p: &MediaPickerPageVM,
) -> SharedHtml {
    let search_val = p.search.clone();
    let search_placeholder = c.t("media.picker.search_placeholder");
    let clear_label = c.t("common.clear");
    let sort_label = c.t("media.picker.sort_label");
    let sort_val = media_picker_sort_value(&p.sort);
    let sort_options: Vec<(&'static str, String)> = [
        ("newest", "media.picker.sort_newest"),
        ("oldest", "media.picker.sort_oldest"),
        ("alpha", "media.picker.sort_alpha"),
    ]
    .into_iter()
    .map(|(v, k)| (v, c.t(k)))
    .collect();
    let filter_submit_action = p.filter_submit_action.clone();
    SharedHtml::from_node(html! {
        @let submit_opt = non_empty(&filter_submit_action);
        div data-cms-part="media-picker-filter-row" {
            UiField
                name="search"
                label=(search_placeholder.as_str())
                data-cms-part="media-picker-search-field"
            {
                UiInputGroup data-cms-part="media-search-group" {
                    UiInput
                        input-type="search"
                        name="search"
                        value=(search_val.as_str())
                        placeholder=(search_placeholder.as_str())
                        aria-label=(search_placeholder.as_str());
                    UiInputClear label=(clear_label.as_str());
                }
            }
            UiField
                name="sort"
                label=(sort_label.as_str())
                data-cms-part="media-picker-sort-field"
            {
                UiSelect
                    name="sort"
                    default-value=(sort_val.as_str())
                    label=(sort_label.as_str())
                    data-on:change=[submit_opt]
                    data-on:valuechange=[submit_opt]
                {
                    @for (opt_val, opt_label) in &sort_options {
                        UiSelectItem value=(*opt_val) { (opt_label) }
                    }
                }
            }
        }
    })
}

fn media_picker_filter_pills(c: MediaRenderContext<'_>, p: &MediaPickerPageVM) -> SharedHtml {
    if p.filter_pills.is_empty() {
        return SharedHtml::empty();
    }
    let filter_form_id = p.filter_form_id.trim().to_owned();
    let filter_toolbar_label = c.t("media.filter.all");
    let filter_pills: Vec<(String, String, bool)> = p
        .filter_pills
        .iter()
        .map(|pill| {
            let active = p.kind.trim().eq_ignore_ascii_case(pill.value.trim());
            (pill.value.clone(), pill.label.clone(), active)
        })
        .collect();
    SharedHtml::from_node(html! {
        @let form_opt = non_empty(&filter_form_id);
        UiToolbar
            label=(filter_toolbar_label.as_str())
            data-cms-part="media-picker-filter-pills"
        {
            @for (pill_val, pill_label, active) in &filter_pills {
                UiButton
                    button-type="submit"
                    name="kind"
                    value=(pill_val.as_str())
                    form=[form_opt]
                    data-cms-part="media-filter-pill"
                    data-variant=(if *active { "primary" } else { "ghost" })
                    data-state=(if *active { "active" } else { "idle" })
                    aria-pressed=(if *active { "true" } else { "false" })
                {
                    (pill_label)
                }
            }
        }
    })
}

fn media_picker_body(
    c: MediaRenderContext<'_>,
    p: &MediaPickerPageVM,
    o: &MediaPickerRenderOptions,
) -> SharedHtml {
    let empty_title = c.t("media.picker.empty_title");
    let empty_description = c.t("media.picker.empty_description");
    let grid_cards: Vec<SharedHtml> = p
        .items
        .iter()
        .map(|item| media_picker_grid_card(p, item, o))
        .collect();
    SharedHtml::from_node(html! {
        div data-cms-part="media-picker-body" {
            @if grid_cards.is_empty() {
                section data-cms-part="media-empty-state" {
                    h3 data-cms-part="media-empty-title" { (empty_title) }
                    p data-cms-part="media-empty-description" { (empty_description) }
                }
            } @else {
                div class="media-ui-picker-grid" data-cms-part="media-picker-grid" {
                    @for card in &grid_cards {
                        (card)
                    }
                }
            }
        }
    })
}

fn media_picker_attach_form(
    c: MediaRenderContext<'_>,
    p: &MediaPickerPageVM,
    o: &MediaPickerRenderOptions,
    pagination_markup: Option<SharedHtml>,
    dismiss: &str,
) -> SharedHtml {
    let attach_hidden = media_picker_hidden_fields(p);
    let attach_state = media_picker_state_hidden_fields(p);
    let attach_page = hidden("page", &p.page.to_string());
    let attach_payload = media_picker_payload_inputs(p, o);
    let body = media_picker_body(c, p, o);
    let cancel_label = c.t("common.cancel");
    let attach_label = c.t("media.picker.attach_selected");
    let attach_form_id = p.attach_form_id.trim().to_owned();
    let footer_dismiss = dismiss.to_owned();
    post_form(
        &p.attach_url,
        "media-picker-attach-form",
        &p.attach_form_id,
        &o.csrf_token,
        &o.csrf_field_name,
        BTreeMap::new(),
        SharedHtml::from_node(html! {
            @let attach_form_opt = non_empty(&attach_form_id);
            (attach_hidden)
            (attach_state)
            (attach_page)
            (attach_payload)
            (body)
            UiSeparator;
            footer data-cms-part="media-picker-footer" {
                @if let Some(pagination) = &pagination_markup {
                    (pagination)
                }
                UiToolbar
                    label=(attach_label.as_str())
                    data-cms-part="media-picker-footer-actions"
                {
                    ui-dialog-close {
                        button
                            type="button"
                            data-cms-part="media-button"
                            data-variant="ghost"
                            data-on:click=(footer_dismiss)
                        {
                            (cancel_label)
                        }
                    }
                    UiButton
                        button-type="submit"
                        form=[attach_form_opt]
                        data-cms-part="media-button"
                        data-variant="primary"
                    {
                        (attach_label)
                    }
                }
            }
        }),
    )
}

#[must_use]
/// Carries the picker mount, target, owner and role through a form submission.
pub fn media_picker_hidden_fields(p: &MediaPickerPageVM) -> SharedHtml {
    let fields: Vec<SharedHtml> = [
        ("root_id", &p.root_id),
        ("create_root_id", &p.create_root_id),
        ("scope", &p.scope),
        ("target", &p.target_id),
        ("owner_form_id", &p.owner_form_id),
        ("owner_content_id", &p.owner_content_id),
        ("role", &p.role_default),
    ]
    .into_iter()
    .map(|(k, v)| hidden(k, v))
    .collect();
    SharedHtml::from_node(html! {
        @for field in &fields {
            (field)
        }
    })
}

#[must_use]
/// Carries the current search, kind, status and sort selections through a form submission.
pub fn media_picker_state_hidden_fields(p: &MediaPickerPageVM) -> SharedHtml {
    let sort = media_picker_sort_value(&p.sort);
    let fields = [
        hidden("search", &p.search),
        hidden("kind", &p.kind),
        hidden("status", &p.status),
        hidden("sort", &sort),
    ];
    SharedHtml::from_node(html! {
        @for field in &fields {
            (field)
        }
    })
}

fn media_picker_grid_card(
    p: &MediaPickerPageVM,
    item: &MediaPickerItemVM,
    o: &MediaPickerRenderOptions,
) -> SharedHtml {
    let choice_id = format!("{}-choice-{}", p.root_id, item.id);
    let card_class = item.card_class.trim().to_owned();
    let selected_attr = item.selected_attr.clone();
    let selection_type = item.selection_type.clone();
    let selection_name = item.selection_name.clone();
    let item_id = item.id.clone();
    let attach_form_id = p.attach_form_id.trim().to_owned();
    let checked = item.checked;
    let disabled = item.disabled;
    let state = if checked {
        "selected"
    } else if disabled {
        "disabled"
    } else {
        "idle"
    };
    let custom_card = o.item_card.as_ref().map(|card| card(item.clone()));
    let title = item.title.trim().to_owned();
    let meta = item.meta.trim().to_owned();
    SharedHtml::from_node(html! {
        @let class_opt = non_empty(&card_class);
        @let form_opt = non_empty(&attach_form_id);
        label
            id=(choice_id)
            class=[class_opt]
            data-cms-part="media-picker-card"
            data-state=(state)
            data-media-selected=(selected_attr)
            data-media-card="true"
        {
            input
                data-cms-part="media-picker-choice-input"
                type=(selection_type)
                name=(selection_name)
                value=(item_id)
                form=[form_opt]
                checked[checked]
                disabled[disabled];
            @if let Some(card) = &custom_card {
                (card)
            } @else {
                div data-cms-part="media-picker-card-copy" {
                    p data-cms-part="media-picker-card-title" { (title) }
                    p data-cms-part="media-picker-card-meta" { (meta) }
                }
            }
        }
    })
}

#[must_use]
/// Queues focus on the matching attachment section when closing the picker leaves focus on the document body.
pub fn media_picker_focus_fallback_action(section_id: &str, role: &str) -> String {
    format!(
        "queueMicrotask(() => {{ if (document.activeElement === document.body) {{ document.getElementById('{}')?.querySelector('[aria-controls=\"{}-body\"]')?.focus(); }} }})",
        js_string(section_id),
        if role.trim() == "hero" {
            "hero"
        } else {
            "additional"
        }
    )
}

#[must_use]
/// Renders a one-shot hook that restores focus to the picker or its originating attachment section.
pub fn media_picker_return_focus(section_id: &str, role: &str) -> SharedHtml {
    let action = format!(
        "queueMicrotask(() => {{ const target = document.querySelector('.media-ui-picker-dialog [data-media-picker-create]') || document.getElementById('{}')?.querySelector('[aria-controls=\"{}-body\"]'); target?.focus(); el.remove(); }}); {}",
        js_string(section_id),
        if role.trim() == "hero" {
            "hero"
        } else {
            "additional"
        },
        media_scroll_unlock_when_idle_action()
    );
    SharedHtml::from_node(html! { span hidden data-effect=(action) {} })
}

/// Picker-specific focus target backed by `@ui-sdk/web` `<ui-button>`.
fn media_picker_create_button(c: MediaRenderContext<'_>) -> SharedHtml {
    let label = c.t("media.picker.new_resource");
    SharedHtml::from_node(html! {
        UiButton
            button-type="submit"
            data-cms-part="media-button"
            data-variant="outline"
            data-media-picker-create="true"
        {
            (label)
        }
    })
}
