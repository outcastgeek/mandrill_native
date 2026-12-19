//! Pure projections from resource page values to component props, attributes, and presentation choices.

use super::render_contracts::{
    ACTION_VARIANT_GHOST, ACTION_VARIANT_OUTLINE, ACTION_VARIANT_PRIMARY,
    ManagementFormActionProps, ResourceFieldOptionRecord, ResourceFormAttributesBuilder,
    SelectOptionDataSyncField,
};
use crate::{
    attachments::MediaAttachmentManagerProps,
    commands::SubmitActionVM,
    dashboards::{DashboardActionVM, ResourceDashboardSectionVM},
    definitions::{
        DashboardActionLocation, RESOURCE_ACTION_ATTACH, RESOURCE_ACTION_CREATE,
        RESOURCE_ACTION_DELETE, RESOURCE_ACTION_DRAFT, RESOURCE_ACTION_PUBLISH,
        RESOURCE_ACTION_TRANSLATE, RESOURCE_ACTION_UPDATE, RESOURCE_FIELD_KEY_CONTENT_ID,
        RESOURCE_FIELD_KEY_DATE_TIME, RESOURCE_FIELD_KEY_TIME_ZONE, RESOURCE_FIELD_KIND_HIDDEN,
        ResourceAction, ResourceSectionKey, SharedList,
    },
    forms::{
        LocalizedTabsProps, ResourceFieldOptionVM, ResourceFieldVM, ResourceFormPageVM,
        ResourceFormSectionVM,
    },
    rendering::{
        ResourceDetailSectionVM, ResourceListItemVM, ResourceListPageVM, ResourceListSectionVM,
        ResourceMetaVM,
    },
    routing::ManagementBreadcrumbVM,
};
use effect_html::SharedHtml;
use std::collections::BTreeMap;

/// Repeated submit controls use this form field to identify the selected action.
pub const FORM_SUBMIT_ACTION_FIELD_NAME: &str = "submit_action";
/// Submitted value used for the draft action.
pub const FORM_SUBMIT_ACTION_VALUE_DRAFT: &str = "save-draft";
/// Submitted value used for the publish action.
pub const FORM_SUBMIT_ACTION_VALUE_PUBLISH: &str = "publish";

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Projected select option value, display label, initial selection state, and filtered attributes.
pub struct ResourceSelectOption {
    /// Submitted option value.
    pub value: String,
    /// Display label rendered inside `<ui-select-item>`.
    pub label: String,
    /// Whether this option is selected by default.
    pub selected: bool,
    /// Validated nonblank attributes preserved on the option element.
    pub attributes: BTreeMap<String, String>,
}

/// Convert input bytes to display text, replacing malformed UTF-8 bytes.
pub(super) fn text(value: impl AsRef<[u8]>) -> String {
    crate::byte_text::encoding_text(value.as_ref())
}

/// Return the first nonblank trimmed candidate, or empty text.
pub(super) fn first<'a>(values: &[&'a str]) -> &'a str {
    values
        .iter()
        .map(|s| s.trim())
        .find(|s| !s.is_empty())
        .map_or("", |s| s)
}

/// Return the trimmed string slice when nonblank, or `None` when empty or whitespace-only.
pub(super) fn non_empty(value: &str) -> Option<&str> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed)
    }
}

#[must_use]
/// Clone attributes whose names are nonblank, preserving retained names and values verbatim.
pub fn resource_attributes(values: &BTreeMap<String, String>) -> BTreeMap<String, String> {
    values
        .iter()
        .filter(|(k, _)| !k.trim().is_empty())
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect()
}

#[must_use]
/// Invoke the optional page attribute builder, returning an empty map when absent.
pub fn resource_form_page_attributes(
    p: &ResourceFormPageVM,
    build: Option<&ResourceFormAttributesBuilder>,
) -> BTreeMap<String, String> {
    build.map_or_default(|f| f(p))
}

#[must_use]
/// Project visible submit actions, hiding create/update controls when publication actions exist.
pub fn resource_form_action_props(actions: &[SubmitActionVM]) -> Vec<ManagementFormActionProps> {
    let publication = actions.iter().any(|a| {
        matches!(
            a.action.as_str(),
            RESOURCE_ACTION_DRAFT | RESOURCE_ACTION_PUBLISH
        )
    });
    actions
        .iter()
        .filter(|a| !resource_form_action_hidden(&a.action, publication))
        .map(|a| ManagementFormActionProps {
            name: FORM_SUBMIT_ACTION_FIELD_NAME.into(),
            value: resource_form_action_value(&a.action),
            label: a.label.clone(),
            icon: resource_form_action_icon(&a.action).into(),
            variant: resource_form_action_variant(&a.action),
        })
        .collect()
}

#[must_use]
/// Hide translate, attach, and delete controls; hide create/update only in publication mode.
pub fn resource_form_action_hidden(a: &ResourceAction, publication: bool) -> bool {
    match a.as_str() {
        RESOURCE_ACTION_TRANSLATE | RESOURCE_ACTION_ATTACH | RESOURCE_ACTION_DELETE => true,
        RESOURCE_ACTION_CREATE | RESOURCE_ACTION_UPDATE => publication,
        _ => false,
    }
}

#[must_use]
/// Map draft to its submitted spelling and preserve other action identifiers.
pub fn resource_form_action_value(a: &ResourceAction) -> String {
    match a.as_str() {
        RESOURCE_ACTION_DRAFT => FORM_SUBMIT_ACTION_VALUE_DRAFT,
        RESOURCE_ACTION_PUBLISH => FORM_SUBMIT_ACTION_VALUE_PUBLISH,
        other => other,
    }
    .into()
}

#[must_use]
/// Choose a canonical icon for create, update, draft, or publish, otherwise empty text.
pub fn resource_form_action_icon(a: &ResourceAction) -> &'static str {
    match a.as_str() {
        RESOURCE_ACTION_CREATE => "plus",
        RESOURCE_ACTION_UPDATE => "edit",
        RESOURCE_ACTION_DRAFT => "file",
        RESOURCE_ACTION_PUBLISH => "check",
        _ => "",
    }
}

#[must_use]
/// Use primary styling for create/update/publish and outline styling for other actions.
pub fn resource_form_action_variant(a: &ResourceAction) -> &'static str {
    match a.as_str() {
        RESOURCE_ACTION_CREATE | RESOURCE_ACTION_UPDATE | RESOURCE_ACTION_PUBLISH => {
            ACTION_VARIANT_PRIMARY
        }
        _ => ACTION_VARIANT_OUTLINE,
    }
}

#[must_use]
/// Drop blank option values, trim retained values, and use each value when its label is blank.
pub fn resource_field_options_from_records(
    records: &[ResourceFieldOptionRecord],
) -> Vec<ResourceFieldOptionVM> {
    records
        .iter()
        .filter_map(|r| {
            let value = r.value.trim();
            if value.is_empty() {
                None
            } else {
                Some(ResourceFieldOptionVM {
                    value: value.into(),
                    label: first(&[&r.label, value]).into(),
                    attrs: r.attrs.clone(),
                    ..Default::default()
                })
            }
        })
        .collect()
}

#[must_use]
/// Project field options into CMS select options, filtering attributes with blank names.
pub fn resource_select_options(options: &[ResourceFieldOptionVM]) -> Vec<ResourceSelectOption> {
    options
        .iter()
        .map(|o| ResourceSelectOption {
            value: o.value.clone(),
            label: o.label.clone(),
            selected: o.selected,
            attributes: resource_attributes(&o.attrs),
        })
        .collect()
}

#[must_use]
/// Install identical load/change synchronization handlers when at least one target field exists.
pub fn resource_select_data_sync_attrs(
    fields: &[SelectOptionDataSyncField],
) -> BTreeMap<String, String> {
    let action = select_option_data_sync_action(fields);
    if action.trim().is_empty() {
        BTreeMap::new()
    } else {
        [
            ("data-on:load".into(), action.clone()),
            ("data-on:change".into(), action),
        ]
        .into()
    }
}

#[must_use]
/// Build a select handler synchronizing nonblank target IDs with selected values or data attributes.
pub fn select_option_data_sync_action(fields: &[SelectOptionDataSyncField]) -> String {
    let targets: Vec<_> = fields
        .iter()
        .filter(|f| !f.field_id.trim().is_empty())
        .map(|f| {
            format!(
                "['{}','{}',{}]",
                js_string(f.field_id.trim()),
                js_string(f.data_key.trim()),
                f.use_selected_value
            )
        })
        .collect();
    if targets.is_empty() {
        return String::new();
    }
    [
        "const isNativeSelect = el instanceof HTMLSelectElement;",
        "const isUiSelect = el instanceof HTMLElement && el.localName === 'ui-select';",
        "if (!isNativeSelect && !isUiSelect) return;",
        "const form = el.closest('form');",
        "if (!(form instanceof HTMLFormElement)) return;",
        "const selectedValue = String(el.value ?? '').trim();",
        "const selectedOption = isNativeSelect ? (el.selectedOptions.length > 0 ? el.selectedOptions[0] : null) : (selectedValue !== '' ? el.querySelector('ui-select-item[value=\"' + CSS.escape(selectedValue) + '\"]') : null);",
        "const hasSelection = selectedValue !== '';",
        "const syncField = (field, nextValue, lock, shouldWrite) => {",
        "if (!(field instanceof HTMLInputElement)) return;",
        "if (shouldWrite) field.value = nextValue;",
        "field.readOnly = lock;",
        "field.setAttribute('aria-readonly', lock ? 'true' : 'false');",
        "field.toggleAttribute('data-locked', lock);",
        "field.dispatchEvent(new Event('input', { bubbles: true }));",
        "field.dispatchEvent(new Event('change', { bubbles: true }));",
        "};",
        &format!(
            "[{}].forEach(([fieldID, dataKey, useSelectedValue]) => {{",
            targets.join(",")
        ),
        "const field = form.querySelector('#' + CSS.escape(fieldID));",
        "const nextValue = useSelectedValue ? selectedValue : (hasSelection && selectedOption instanceof HTMLElement ? String(selectedOption.dataset[dataKey] || '') : '');",
        "const shouldWrite = hasSelection && (useSelectedValue || dataKey !== '');",
        "syncField(field, nextValue, hasSelection, shouldWrite);",
        "});",
    ]
    .join(" ")
}

#[must_use]
/// Clone localized-tab widget props in section and field order.
pub fn resource_form_localized_tabs(p: &ResourceFormPageVM) -> Vec<LocalizedTabsProps> {
    p.sections
        .iter()
        .flat_map(|s| &s.fields)
        .filter_map(|f| f.localized_tabs.as_ref().map(|v| v.as_ref().clone()))
        .collect()
}

#[must_use]
/// Clone attachment-manager widget props in section and field order.
pub fn resource_form_media_managers(p: &ResourceFormPageVM) -> Vec<MediaAttachmentManagerProps> {
    p.sections
        .iter()
        .flat_map(|s| &s.fields)
        .filter_map(|f| f.media_manager.as_ref().map(|v| v.as_ref().clone()))
        .collect()
}

#[must_use]
/// Report whether any list section contains an item.
pub fn resource_list_has_items(p: &ResourceListPageVM) -> bool {
    p.sections.iter().any(|s| !s.items.is_empty())
}

#[must_use]
/// Borrow items from the first matching list section, or an empty slice.
pub fn resource_list_section_items<'a>(
    sections: &'a [ResourceListSectionVM],
    key: &ResourceSectionKey,
) -> &'a [ResourceListItemVM] {
    sections
        .iter()
        .find(|s| s.key == *key)
        .map_or(&[], |s| s.items.as_slice())
}

#[must_use]
/// Borrow items from the first matching detail section, or an empty slice.
pub fn resource_detail_section_items<'a>(
    sections: &'a [ResourceDetailSectionVM],
    key: &ResourceSectionKey,
) -> &'a [ResourceListItemVM] {
    sections
        .iter()
        .find(|s| s.key == *key)
        .map_or(&[], |s| s.items.as_slice())
}

#[must_use]
/// Clone the indexed metadata value, returning empty text for negative or out-of-range indices.
pub fn resource_meta_value(meta: &[ResourceMetaVM], index: i64) -> String {
    usize::try_from(index)
        .ok()
        .and_then(|i| meta.get(i))
        .map_or_default(|m| m.value.clone())
}

#[must_use]
/// Choose the first nonblank trimmed detail, external, or action destination in that order.
pub fn resource_first_href(item: &ResourceListItemVM) -> String {
    first(&[&item.detail_href, &item.external_href, &item.action_href]).into()
}

#[must_use]
/// Select the semantic layout token for featured, secondary, or standard list sections.
pub fn resource_list_section_layout(key: &ResourceSectionKey) -> &'static str {
    match key.as_str() {
        "featured" => "featured",
        "secondary" => "secondary",
        _ => "grid",
    }
}

#[must_use]
/// Report whether a section contains any field whose kind is not hidden.
pub fn resource_has_visible_fields(section: &ResourceFormSectionVM) -> bool {
    section
        .fields
        .iter()
        .any(|f| f.kind.as_str() != RESOURCE_FIELD_KIND_HIDDEN)
}

#[must_use]
/// Use the explicit trimmed field name, otherwise derive its canonical form name from the key.
pub fn resource_field_name(field: &ResourceFieldVM) -> String {
    if !field.name.trim().is_empty() {
        return field.name.trim().into();
    }
    match field.key.as_str() {
        RESOURCE_FIELD_KEY_CONTENT_ID => "content_id",
        RESOURCE_FIELD_KEY_DATE_TIME => "date_time",
        RESOURCE_FIELD_KEY_TIME_ZONE => "time_zone",
        other => other,
    }
    .into()
}

#[must_use]
/// Use the explicit trimmed input ID, otherwise replace underscores in the derived name with hyphens.
pub fn resource_field_id(f: &ResourceFieldVM) -> String {
    if f.input_id.trim().is_empty() {
        resource_field_name(f).replace('_', "-")
    } else {
        f.input_id.trim().into()
    }
}

#[must_use]
/// Use nonblank trimmed display text, otherwise convert the trimmed raw value to display text.
pub fn resource_field_display_value(f: &ResourceFieldVM) -> String {
    if f.display_value.trim().is_empty() {
        text(f.value.trim())
    } else {
        f.display_value.trim().into()
    }
}

#[must_use]
/// Use a positive configured row count, otherwise preserve the supplied fallback.
pub const fn resource_field_rows(f: &ResourceFieldVM, fallback: i64) -> i64 {
    if f.rows > 0 { f.rows } else { fallback }
}

#[must_use]
/// Choose the first nonblank trimmed explicit title or current breadcrumb label.
pub fn resource_page_title(title: &str, breadcrumb: &ManagementBreadcrumbVM) -> String {
    first(&[title, &breadcrumb.current_label]).into()
}

#[must_use]
/// Build an agent-safe confirmation attribute (`data-agent-confirm`) only when the prompt is nonblank.
pub fn resource_delete_button_attrs(confirm: &str) -> BTreeMap<String, String> {
    non_empty(confirm).map_or_else(BTreeMap::new, |prompt| {
        [("data-agent-confirm".into(), prompt.into())].into()
    })
}

#[must_use]
/// Render supplied [`SharedHtml`] via exact-fit regional buffers and trim outer whitespace; absence or failure yields empty text.
pub fn render_component_html(component: Option<&SharedHtml>) -> String {
    component.map_or_default(|node| {
        crate::html_render::render_html_to_string(node)
            .map_or_default(|rendered| rendered.trim().to_owned())
    })
}

/// Render indexed values in order and retain only callbacks producing [`SharedHtml`].
pub fn resource_components<T>(
    values: &[T],
    render: impl Fn(usize, &T) -> Option<SharedHtml>,
) -> Vec<SharedHtml> {
    values
        .iter()
        .enumerate()
        .filter_map(|(i, v)| render(i, v))
        .collect()
}

/// Map values in order, omitting entries declined by the builder.
pub fn resource_map_values<T, U>(values: &[T], build: impl Fn(&T) -> Option<U>) -> Vec<U> {
    values.iter().filter_map(build).collect()
}

/// Trim tags, skip blank values, and map the retained values in order.
pub fn resource_tag_values<T>(tags: &[String], build: impl Fn(&str) -> T) -> Vec<T> {
    tags.iter()
        .map(|v| v.trim())
        .filter(|v| !v.is_empty())
        .map(build)
        .collect()
}

#[must_use]
/// Report whether metrics, items, or actions contain at least one entry.
pub fn resource_dashboard_section_has_content(s: &ResourceDashboardSectionVM) -> bool {
    s.metrics.as_ref().is_some_and(|v| !v.is_empty())
        || s.items.as_ref().is_some_and(|v| !v.is_empty())
        || s.actions.as_ref().is_some_and(|v| !v.is_empty())
}

#[must_use]
/// Clone actions matching the requested placement with nonblank labels and destinations.
pub fn resource_dashboard_actions(
    actions: &[DashboardActionVM],
    location: &DashboardActionLocation,
) -> Vec<DashboardActionVM> {
    actions
        .iter()
        .filter(|a| {
            a.location == *location && !a.label.trim().is_empty() && !a.href.trim().is_empty()
        })
        .cloned()
        .collect()
}

#[must_use]
/// Use primary styling for the first action, outline for the second, and ghost thereafter.
pub const fn resource_dashboard_action_variant(index: usize) -> &'static str {
    match index {
        0 => ACTION_VARIANT_PRIMARY,
        1 => ACTION_VARIANT_OUTLINE,
        _ => ACTION_VARIANT_GHOST,
    }
}

#[must_use]
/// Select the semantic nesting state for positive or root nesting depths.
pub const fn resource_nested_item_depth_state(depth: i64) -> &'static str {
    if depth > 0 { "nested" } else { "root" }
}

#[must_use]
/// Escape backslashes, single quotes, and newlines for generated single-quoted JavaScript, removing carriage returns.
pub fn js_string(value: &str) -> String {
    if !value.contains(['\\', '\'', '\n', '\r']) {
        return value.to_owned();
    }
    let exact_len = value.chars().fold(0_usize, |acc, ch| {
        let delta = match ch {
            '\\' | '\'' | '\n' => 2,
            '\r' => 0,
            other => other.len_utf8(),
        };
        acc.saturating_add(delta)
    });
    let mut out = String::with_capacity(exact_len);
    for ch in value.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '\'' => out.push_str("\\'"),
            '\n' => out.push_str("\\n"),
            '\r' => {}
            other => out.push(other),
        }
    }
    out
}

/// Borrow a supplied shared list as a slice, passing an empty slice when absent.
pub(super) fn with_shared<T, R>(
    values: Option<&SharedList<T>>,
    reader: impl FnOnce(&[T]) -> R,
) -> R {
    match values {
        Some(values) => values.with(reader),
        None => reader(&[]),
    }
}
