//! Resource form controls, validation feedback, and media preview components.

use super::{
    render_contracts::{
        ManagementFormActionProps, ResourceFormRenderOptions, ResourceRenderContext,
    },
    render_helpers::{
        first, non_empty, resource_attributes, resource_field_display_value, resource_field_id,
        resource_field_name, resource_has_visible_fields, resource_select_options, text,
    },
};
use crate::{
    definitions::{
        RESOURCE_FIELD_KIND_COLLECTION, RESOURCE_FIELD_KIND_DATE_TIME,
        RESOURCE_FIELD_KIND_DURATION, RESOURCE_FIELD_KIND_HIDDEN, RESOURCE_FIELD_KIND_LOCALIZED,
        RESOURCE_FIELD_KIND_MEDIA, RESOURCE_FIELD_KIND_SELECT, RESOURCE_FIELD_KIND_TAGS,
        RESOURCE_FIELD_KIND_TEXT_AREA, RESOURCE_FIELD_KIND_TYPED_VALUE, RESOURCE_FIELD_KIND_URL,
    },
    forms::{
        FormStatusVM, ResourceFieldVM, ResourceFormPageVM, ResourceFormSectionVM,
        localized_submit_control_attributes, relation_control,
    },
};
use effect_html::ui_sdk::{
    UiButton, UiCheckbox, UiCheckboxField, UiDatePicker, UiField, UiInput, UiNumberInput,
    UiPasswordInput, UiSelect, UiSelectItem, UiTextarea, UiTimeInput, UiTokenInput,
};
use effect_html::{SharedHtml, html};
use std::collections::BTreeMap;

/// Bit-packed semantic control flags for a rendered resource form field.
#[derive(Clone, Copy)]
struct FieldFlags(u8);

impl FieldFlags {
    const INVALID: u8 = 1 << 0;
    const REQUIRED: u8 = 1 << 1;
    const DISABLED: u8 = 1 << 2;
    const READONLY: u8 = 1 << 3;

    const fn from_field(field: &ResourceFieldVM, readonly: bool) -> Self {
        let mut bits = 0_u8;
        if field.error {
            bits |= Self::INVALID;
        }
        if field.required {
            bits |= Self::REQUIRED;
        }
        if field.disabled {
            bits |= Self::DISABLED;
        }
        if readonly {
            bits |= Self::READONLY;
        }
        Self(bits)
    }

    const fn is_invalid(self) -> bool {
        (self.0 & Self::INVALID) != 0
    }

    const fn is_required(self) -> bool {
        (self.0 & Self::REQUIRED) != 0
    }

    const fn is_disabled(self) -> bool {
        (self.0 & Self::DISABLED) != 0
    }

    const fn is_readonly(self) -> bool {
        (self.0 & Self::READONLY) != 0
    }
}

/// Prepared owned field attributes and state consumed by `@ui-sdk/web` field renderers.
struct FieldRenderInput {
    field_id: String,
    field_name: String,
    label: String,
    value: String,
    display_value: String,
    placeholder: Option<String>,
    description: Option<String>,
    error_message: Option<String>,
    flags: FieldFlags,
    attrs: BTreeMap<String, String>,
}

/// Prepared submit action payload ready to render inside `<ui-button>`.
struct SubmitActionItem {
    name: String,
    value: String,
    label: String,
    variant: &'static str,
    icon: SharedHtml,
    attrs: BTreeMap<String, String>,
}

/// Prepared visible media form section with eagerly validated field nodes.
struct MediaFormSectionView {
    key: String,
    title: String,
    description: String,
    layout: &'static str,
    fields: Vec<(&'static str, SharedHtml)>,
}

#[must_use]
/// Render a semantic icon placeholder for a declared submit-action icon alias, or empty when blank.
pub fn management_form_action_icon_component(icon: &str) -> SharedHtml {
    let Some(icon_name) = non_empty(icon) else {
        return SharedHtml::empty();
    };
    let icon_name = icon_name.to_owned();
    SharedHtml::from_node(html! {
        span data-cms-part="action-icon" data-icon=(icon_name) aria-hidden="true" {}
    })
}

#[must_use]
/// Render prepared submit action buttons using their submitted names, values, icons, and variants.
pub fn management_form_submit_actions(
    actions: &[ManagementFormActionProps],
    class: &str,
) -> SharedHtml {
    if actions.is_empty() {
        return SharedHtml::empty();
    }
    let items: Vec<SubmitActionItem> = actions
        .iter()
        .filter(|action| !action.label.is_empty())
        .map(|action| SubmitActionItem {
            name: action.name.clone(),
            value: action.value.clone(),
            label: action.label.clone(),
            variant: action.variant,
            icon: management_form_action_icon_component(&action.icon),
            attrs: localized_submit_control_attributes(BTreeMap::new()),
        })
        .collect();
    if items.is_empty() {
        return SharedHtml::empty();
    }
    let extra_class = non_empty(class).map(str::to_owned);
    SharedHtml::from_node(html! {
        div data-cms-part="form-actions" class=[extra_class] {
            @for item in &items {
                UiButton
                    button-type="submit"
                    name=(item.name.as_str())
                    value=(item.value.as_str())
                    data-cms-part="submit-action"
                    data-variant=(item.variant)
                    ..item.attrs
                {
                    (item.icon)
                    span data-cms-part="action-label" { (item.label) }
                }
            }
        }
    })
}

/// Render all visible and hidden resource form sections.
///
/// # Errors
/// Returns [`super::ResourceRenderError`] when a typed-value field has no prepared editor or a
/// textarea/collection field has neither positive `rows` nor `options.default_textarea_rows`.
pub fn resource_form_sections(
    c: ResourceRenderContext<'_>,
    sections: &[ResourceFormSectionVM],
    options: &ResourceFormRenderOptions<'_>,
) -> Result<SharedHtml, super::ResourceRenderError> {
    let mut rendered = Vec::with_capacity(sections.len());
    for section in sections {
        rendered.push(resource_form_section_view(c, section, options)?);
    }
    Ok(SharedHtml::from_node(html! {
        @for section in &rendered {
            (section)
        }
    }))
}

/// Render one resource form section including its hidden and visible fields.
///
/// # Errors
/// Returns [`super::ResourceRenderError`] when a visible field lacks a prepared editor or textarea row count.
pub fn resource_form_section_view(
    c: ResourceRenderContext<'_>,
    s: &ResourceFormSectionVM,
    o: &ResourceFormRenderOptions<'_>,
) -> Result<SharedHtml, super::ResourceRenderError> {
    let hidden_fields: Vec<(String, String)> = s
        .fields
        .iter()
        .filter(|f| f.kind.as_str() == RESOURCE_FIELD_KIND_HIDDEN)
        .map(|f| (resource_field_name(f), text(&f.value)))
        .collect();
    let has_visible = resource_has_visible_fields(s);
    let mut visible_fields = Vec::new();
    if has_visible {
        for field in &s.fields {
            if field.kind.as_str() != RESOURCE_FIELD_KIND_HIDDEN {
                visible_fields.push(resource_form_field_view(c, field, o)?);
            }
        }
    }
    let key = s.key.as_str().to_owned();
    let title = s.title.clone();
    let description = s.description.clone();
    Ok(SharedHtml::from_node(html! {
        @for (name, value) in &hidden_fields {
            input type="hidden" name=(name) value=(value);
        }
        @if has_visible {
            section data-cms-part="form-section" data-section=(key) {
                @if !title.trim().is_empty() {
                    header data-cms-part="section-header" {
                        h2 data-cms-part="section-title" { (title) }
                        @if !description.trim().is_empty() {
                            p data-cms-part="section-description" { (description) }
                        }
                    }
                }
                div data-cms-part="form-fields" {
                    @for field in &visible_fields {
                        (field)
                    }
                }
            }
        }
    }))
}

/// Render one resource form field according to its declared kind.
///
/// # Errors
/// Returns [`super::ResourceRenderError::MissingTypedEditor`] when a typed-value field has no
/// prepared editor, or [`super::ResourceRenderError::MissingTextareaRows`] when a textarea or
/// collection field has `rows <= 0` and `o.default_textarea_rows` is `None`.
pub fn resource_form_field_view(
    c: ResourceRenderContext<'_>,
    f: &ResourceFieldVM,
    o: &ResourceFormRenderOptions<'_>,
) -> Result<SharedHtml, super::ResourceRenderError> {
    if f.relation.valid() {
        return Ok(render_relation_field(f));
    }
    match f.kind.as_str() {
        RESOURCE_FIELD_KIND_HIDDEN => Ok(render_hidden_field(f)),
        RESOURCE_FIELD_KIND_LOCALIZED => Ok(render_localized_field(f, o)),
        RESOURCE_FIELD_KIND_MEDIA => Ok(render_media_field(f, o)),
        RESOURCE_FIELD_KIND_TYPED_VALUE => render_typed_value_field(f),
        RESOURCE_FIELD_KIND_TEXT_AREA | RESOURCE_FIELD_KIND_COLLECTION => {
            render_textarea_field(f, o)
        }
        RESOURCE_FIELD_KIND_SELECT => Ok(render_select_field(f)),
        RESOURCE_FIELD_KIND_TAGS | "tokens" => Ok(render_token_field(c, f)),
        RESOURCE_FIELD_KIND_DATE_TIME => Ok(render_datetime_field(c, f)),
        "date" => Ok(render_date_field(f)),
        "time" => Ok(render_time_field(f)),
        "password" => Ok(render_password_field(f)),
        "checkbox" | "boolean" => Ok(render_checkbox_field(f)),
        "number" | "integer" | RESOURCE_FIELD_KIND_DURATION => Ok(render_number_field(f)),
        _ => Ok(render_text_input_field(f)),
    }
}

/// Extract normalized field identity, value, description, validation error, and attributes.
fn prepare_field_input(f: &ResourceFieldVM) -> FieldRenderInput {
    let mut attrs = resource_attributes(&f.attrs);
    let readonly = attrs
        .remove("readonly")
        .is_some_and(|v| !v.eq_ignore_ascii_case("false"));
    let help = first(&[&f.help_text, &f.description]);
    let description = (!help.is_empty()).then(|| help.to_owned());
    let error_message =
        (f.error && !f.error_message.trim().is_empty()).then(|| f.error_message.clone());
    FieldRenderInput {
        field_id: resource_field_id(f),
        field_name: resource_field_name(f),
        label: f.label.clone(),
        value: text(&f.value),
        display_value: resource_field_display_value(f),
        placeholder: non_empty(&f.placeholder).map(str::to_owned),
        description,
        error_message,
        flags: FieldFlags::from_field(f, readonly),
        attrs,
    }
}

/// Render a relation editor control together with its optional help text.
fn render_relation_field(f: &ResourceFieldVM) -> SharedHtml {
    let control = relation_control(&f.relation);
    let help = f.help_text.trim().to_owned();
    let help_id = format!("{}-help", resource_field_id(f));
    SharedHtml::from_node(html! {
        (control)
        @if !help.is_empty() {
            p id=(help_id) data-cms-part="field-help" { (help) }
        }
    })
}

/// Render a native hidden input preserving its declared attributes.
fn render_hidden_field(f: &ResourceFieldVM) -> SharedHtml {
    let field_id = resource_field_id(f);
    let field_name = resource_field_name(f);
    let value = text(&f.value);
    let attrs = resource_attributes(&f.attrs);
    SharedHtml::from_node(html! {
        input type="hidden" id=(field_id) name=(field_name) value=(value) ..attrs;
    })
}

/// Render a localized-tabs field widget with its field-level error message.
fn render_localized_field(f: &ResourceFieldVM, o: &ResourceFormRenderOptions<'_>) -> SharedHtml {
    let (Some(tabs), Some(render)) = (&f.localized_tabs, &o.localized_tabs) else {
        return SharedHtml::empty();
    };
    let tabs_html = render(tabs.as_ref());
    let error_html = resource_field_error_message(f);
    SharedHtml::from_node(html! {
        (tabs_html)
        (error_html)
    })
}

/// Render a media attachment manager field with its field-level error message.
fn render_media_field(f: &ResourceFieldVM, o: &ResourceFormRenderOptions<'_>) -> SharedHtml {
    let (Some(manager), Some(render)) = (&f.media_manager, &o.media_attachment_manager) else {
        return SharedHtml::empty();
    };
    let manager_html = render(manager.as_ref());
    let error_html = resource_field_error_message(f);
    SharedHtml::from_node(html! {
        (manager_html)
        (error_html)
    })
}

/// Validate the prepared editor eagerly and wrap it inside `<ui-field>`.
fn render_typed_value_field(f: &ResourceFieldVM) -> Result<SharedHtml, super::ResourceRenderError> {
    let editor = super::prepared_field_editor(f)?;
    let input = prepare_field_input(f);
    Ok(SharedHtml::from_node(html! {
        UiField
            name=(input.field_name.as_str())
            label=(input.label.as_str())
            description=[input.description]
            error=[input.error_message]
            invalid=(input.flags.is_invalid())
            required=(input.flags.is_required())
            disabled=(input.flags.is_disabled())
            data-cms-part="typed-field"
            ..input.attrs
        {
            (editor)
        }
    }))
}

/// Validate positive textarea rows eagerly and render `<ui-field>` + `<ui-textarea>`.
fn render_textarea_field(
    f: &ResourceFieldVM,
    o: &ResourceFormRenderOptions<'_>,
) -> Result<SharedHtml, super::ResourceRenderError> {
    let input = prepare_field_input(f);
    let rows = if f.rows > 0 {
        u32::try_from(f.rows)
            .map_err(|_| super::ResourceRenderError::MissingTextareaRows(input.field_name.clone()))?
    } else if let Some(default_rows) = o.default_textarea_rows {
        default_rows.get()
    } else {
        return Err(super::ResourceRenderError::MissingTextareaRows(
            input.field_name,
        ));
    };
    Ok(SharedHtml::from_node(html! {
        UiField
            name=(input.field_name.as_str())
            label=(input.label.as_str())
            description=[input.description]
            error=[input.error_message]
            invalid=(input.flags.is_invalid())
            required=(input.flags.is_required())
            disabled=(input.flags.is_disabled())
            data-cms-part="textarea-field"
        {
            UiTextarea
                id=(input.field_id.as_str())
                name=(input.field_name.as_str())
                value=(input.value.as_str())
                placeholder=[input.placeholder]
                rows=(rows)
                required=(input.flags.is_required())
                disabled=(input.flags.is_disabled())
                readonly=(input.flags.is_readonly())
                ..input.attrs;
        }
    }))
}

/// Render `<ui-field>` + `<ui-select>` with `<ui-select-item>` children preserving attributes.
fn render_select_field(f: &ResourceFieldVM) -> SharedHtml {
    let input = prepare_field_input(f);
    let options = resource_select_options(&f.options);
    let default_value = options
        .iter()
        .find(|opt| opt.selected)
        .map(|opt| opt.value.clone())
        .or_else(|| non_empty(&input.value).map(str::to_owned));
    SharedHtml::from_node(html! {
        UiField
            name=(input.field_name.as_str())
            label=(input.label.as_str())
            description=[input.description]
            error=[input.error_message]
            invalid=(input.flags.is_invalid())
            required=(input.flags.is_required())
            disabled=(input.flags.is_disabled())
            data-cms-part="select-field"
        {
            UiSelect
                id=(input.field_id.as_str())
                name=(input.field_name.as_str())
                default-value=[default_value]
                placeholder=[input.placeholder]
                label=(input.label.as_str())
                disabled=(input.flags.is_disabled())
                required=(input.flags.is_required())
                ..input.attrs
            {
                @for opt in &options {
                    UiSelectItem value=(opt.value.as_str()) ..opt.attributes {
                        (opt.label)
                    }
                }
            }
        }
    })
}

/// Render `<ui-field>` + `<ui-token-input>` for tags/token list fields.
fn render_token_field(c: ResourceRenderContext<'_>, f: &ResourceFieldVM) -> SharedHtml {
    let input = prepare_field_input(f);
    let default_value = non_empty(&input.value).map(str::to_owned);
    let remove_label = c.t("common.remove");
    SharedHtml::from_node(html! {
        UiField
            name=(input.field_name.as_str())
            label=(input.label.as_str())
            description=[input.description]
            error=[input.error_message]
            invalid=(input.flags.is_invalid())
            required=(input.flags.is_required())
            disabled=(input.flags.is_disabled())
            data-cms-part="tags-field"
        {
            UiTokenInput
                id=(input.field_id.as_str())
                name=(input.field_name.as_str())
                default-value=[default_value]
                placeholder=[input.placeholder]
                remove-label=(remove_label.as_str())
                disabled=(input.flags.is_disabled())
                ..input.attrs;
        }
    })
}

/// Split an ISO-like date-time string into optional date and time components.
fn split_datetime_value(value: &str) -> (Option<String>, Option<String>) {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return (None, None);
    }
    if let Some((date, time)) = trimmed.split_once('T').or_else(|| trimmed.split_once(' ')) {
        let date = non_empty(date).map(str::to_owned);
        let time = non_empty(time).map(str::to_owned);
        (date, time)
    } else {
        (Some(trimmed.to_owned()), None)
    }
}

/// Render `<ui-field>` + `<ui-date-picker>` + `<ui-time-input>` with locale and timezone data.
fn render_datetime_field(c: ResourceRenderContext<'_>, f: &ResourceFieldVM) -> SharedHtml {
    let input = prepare_field_input(f);
    let use_24_hour = c.t("component.datetimepicker.use_24_hour") != "false";
    let week_starts_on = resource_week_starts_on(&c.t("component.datetimepicker.week_starts_on"));
    let (date_value, time_value) = split_datetime_value(&input.value);
    let time_id = format!("{}-time", input.field_id);
    let time_name = format!("{}_time", input.field_name);
    let tz_name = first(&[&f.secondary_name, "time_zone"]).to_owned();
    let tz_value = f.secondary_value.clone();
    let has_tz = !f.secondary_name.trim().is_empty() || !f.secondary_value.trim().is_empty();
    SharedHtml::from_node(html! {
        UiField
            name=(input.field_name.as_str())
            label=(input.label.as_str())
            description=[input.description]
            error=[input.error_message]
            invalid=(input.flags.is_invalid())
            required=(input.flags.is_required())
            disabled=(input.flags.is_disabled())
            data-cms-part="datetime-field"
            data-use-24-hour=(use_24_hour)
            data-week-starts-on=(week_starts_on)
        {
            div data-cms-part="datetime-controls" {
                UiDatePicker
                    id=(input.field_id.as_str())
                    name=(input.field_name.as_str())
                    default-value=[date_value]
                    placeholder=[input.placeholder]
                    required=(input.flags.is_required())
                    disabled=(input.flags.is_disabled())
                    ..input.attrs;
                UiTimeInput
                    id=(time_id.as_str())
                    name=(time_name.as_str())
                    default-value=[time_value]
                    disabled=(input.flags.is_disabled());
                @if has_tz {
                    input type="hidden" name=(tz_name) value=(tz_value);
                }
            }
        }
    })
}

/// Render `<ui-field>` + `<ui-date-picker>` for date-only fields.
fn render_date_field(f: &ResourceFieldVM) -> SharedHtml {
    let input = prepare_field_input(f);
    let default_value = non_empty(&input.value).map(str::to_owned);
    SharedHtml::from_node(html! {
        UiField
            name=(input.field_name.as_str())
            label=(input.label.as_str())
            description=[input.description]
            error=[input.error_message]
            invalid=(input.flags.is_invalid())
            required=(input.flags.is_required())
            disabled=(input.flags.is_disabled())
            data-cms-part="date-field"
        {
            UiDatePicker
                id=(input.field_id.as_str())
                name=(input.field_name.as_str())
                default-value=[default_value]
                placeholder=[input.placeholder]
                required=(input.flags.is_required())
                disabled=(input.flags.is_disabled())
                ..input.attrs;
        }
    })
}

/// Render `<ui-field>` + `<ui-time-input>` for time-only fields.
fn render_time_field(f: &ResourceFieldVM) -> SharedHtml {
    let input = prepare_field_input(f);
    let default_value = non_empty(&input.value).map(str::to_owned);
    SharedHtml::from_node(html! {
        UiField
            name=(input.field_name.as_str())
            label=(input.label.as_str())
            description=[input.description]
            error=[input.error_message]
            invalid=(input.flags.is_invalid())
            required=(input.flags.is_required())
            disabled=(input.flags.is_disabled())
            data-cms-part="time-field"
        {
            UiTimeInput
                id=(input.field_id.as_str())
                name=(input.field_name.as_str())
                default-value=[default_value]
                required=(input.flags.is_required())
                disabled=(input.flags.is_disabled())
                ..input.attrs;
        }
    })
}

/// Render `<ui-field>` + `<ui-password-input>` for password fields.
fn render_password_field(f: &ResourceFieldVM) -> SharedHtml {
    let mut input = prepare_field_input(f);
    let autocomplete = input
        .attrs
        .remove("autocomplete")
        .unwrap_or_else(|| "current-password".to_owned());
    SharedHtml::from_node(html! {
        UiField
            name=(input.field_name.as_str())
            label=(input.label.as_str())
            description=[input.description]
            error=[input.error_message]
            invalid=(input.flags.is_invalid())
            required=(input.flags.is_required())
            disabled=(input.flags.is_disabled())
            data-cms-part="password-field"
        {
            UiPasswordInput
                name=(input.field_name.as_str())
                id=(input.field_id.as_str())
                autocomplete=(autocomplete.as_str())
                placeholder=[input.placeholder]
                required=(input.flags.is_required())
                disabled=(input.flags.is_disabled())
                ..input.attrs;
        }
    })
}

/// Render `<ui-checkbox-field>` or `<ui-field>` + `<ui-checkbox>` for boolean/checkbox fields.
fn render_checkbox_field(f: &ResourceFieldVM) -> SharedHtml {
    let input = prepare_field_input(f);
    let checked = matches!(
        input.value.trim().to_ascii_lowercase().as_str(),
        "true" | "1" | "on" | "yes"
    );
    let checkbox_value = non_empty(&input.value).map(str::to_owned);
    if input.description.is_none() && input.error_message.is_none() && !input.flags.is_invalid() {
        return SharedHtml::from_node(html! {
            UiCheckboxField
                name=(input.field_name.as_str())
                label=(input.label.as_str())
                id=(input.field_id.as_str())
                value=[checkbox_value]
                checked=(checked)
                disabled=(input.flags.is_disabled())
                required=(input.flags.is_required())
                data-cms-part="checkbox-field"
                ..input.attrs;
        });
    }
    SharedHtml::from_node(html! {
        UiField
            name=(input.field_name.as_str())
            label=(input.label.as_str())
            description=[input.description]
            error=[input.error_message]
            invalid=(input.flags.is_invalid())
            required=(input.flags.is_required())
            disabled=(input.flags.is_disabled())
            data-cms-part="checkbox-field"
        {
            UiCheckbox
                id=(input.field_id.as_str())
                name=(input.field_name.as_str())
                value=[checkbox_value]
                checked=(checked)
                disabled=(input.flags.is_disabled())
                required=(input.flags.is_required())
                ..input.attrs;
        }
    })
}

/// Render `<ui-field>` + `<ui-number-input>` for number, integer, and duration fields.
fn render_number_field(f: &ResourceFieldVM) -> SharedHtml {
    let mut input = prepare_field_input(f);
    let min = input.attrs.remove("min");
    let max = input.attrs.remove("max");
    let step = input
        .attrs
        .remove("step")
        .or_else(|| (f.kind.as_str() == "integer").then(|| "1".to_owned()));
    let default_value = non_empty(&input.value).map(str::to_owned);
    let is_duration = f.kind.as_str() == RESOURCE_FIELD_KIND_DURATION;
    let duration_display = if is_duration {
        non_empty(&input.display_value).map(str::to_owned)
    } else {
        None
    };
    let part = if is_duration {
        "duration-field"
    } else {
        "number-field"
    };
    SharedHtml::from_node(html! {
        UiField
            name=(input.field_name.as_str())
            label=(input.label.as_str())
            description=[input.description]
            error=[input.error_message]
            invalid=(input.flags.is_invalid())
            required=(input.flags.is_required())
            disabled=(input.flags.is_disabled())
            data-cms-part=(part)
        {
            UiNumberInput
                id=(input.field_id.as_str())
                name=(input.field_name.as_str())
                default-value=[default_value]
                min=[min]
                max=[max]
                step=[step]
                placeholder=[input.placeholder]
                required=(input.flags.is_required())
                disabled=(input.flags.is_disabled())
                data-display-value=[duration_display]
                ..input.attrs;
        }
    })
}

/// Render `<ui-field>` + `<ui-input>` for text, URL, email, search, and tel fields.
fn render_text_input_field(f: &ResourceFieldVM) -> SharedHtml {
    let mut input = prepare_field_input(f);
    let autocomplete = input.attrs.remove("autocomplete");
    let input_type = match f.kind.as_str() {
        RESOURCE_FIELD_KIND_URL => "url",
        "email" => "email",
        "search" => "search",
        "tel" => "tel",
        _ => "text",
    };
    SharedHtml::from_node(html! {
        UiField
            name=(input.field_name.as_str())
            label=(input.label.as_str())
            description=[input.description]
            error=[input.error_message]
            invalid=(input.flags.is_invalid())
            required=(input.flags.is_required())
            disabled=(input.flags.is_disabled())
            data-cms-part="text-field"
        {
            UiInput
                input-type=(input_type)
                id=(input.field_id.as_str())
                name=(input.field_name.as_str())
                value=(input.value.as_str())
                placeholder=[input.placeholder]
                autocomplete=[autocomplete]
                required=(input.flags.is_required())
                disabled=(input.flags.is_disabled())
                readonly=(input.flags.is_readonly())
                ..input.attrs;
        }
    })
}

#[must_use]
/// Render an assertive validation alert containing the summary message and nonblank issue messages.
pub fn resource_validation_summary(c: ResourceRenderContext<'_>, s: &FormStatusVM) -> SharedHtml {
    let title = c.t(crate::validation::VALIDATION_SUMMARY_TITLE_KEY);
    let message = s.message.clone();
    let issues: Vec<String> = s
        .issues
        .iter()
        .filter(|issue| !issue.message.trim().is_empty())
        .map(|issue| issue.message.clone())
        .collect();
    SharedHtml::from_node(html! {
        div data-cms-part="validation-summary" data-tone="destructive" role="alert" aria-live="assertive" {
            p data-cms-part="validation-summary-title" { (title) }
            @if !message.trim().is_empty() {
                p data-cms-part="validation-summary-message" { (message) }
            }
            @if !issues.is_empty() {
                ul data-cms-part="validation-summary-list" {
                    @for issue in &issues {
                        li { (issue) }
                    }
                }
            }
        }
    })
}

#[must_use]
/// Render an alert only when the field is erroneous and its error message is nonblank.
pub fn resource_field_error_message(f: &ResourceFieldVM) -> SharedHtml {
    if !f.error || f.error_message.trim().is_empty() {
        return SharedHtml::empty();
    }
    let message = f.error_message.clone();
    SharedHtml::from_node(html! {
        p data-cms-part="field-error" data-tone="destructive" role="alert" {
            (message)
        }
    })
}

/// Render media resource form sections with semantic layout metadata for identity and metadata fields.
///
/// # Errors
/// Returns [`super::ResourceRenderError`] when a rendered media field lacks a required editor or textarea rows.
pub fn media_resource_form_sections(
    c: ResourceRenderContext<'_>,
    sections: &[ResourceFormSectionVM],
    o: &ResourceFormRenderOptions<'_>,
) -> Result<SharedHtml, super::ResourceRenderError> {
    let mut hidden_fields = Vec::new();
    let mut visible_sections = Vec::new();
    for s in sections {
        for f in &s.fields {
            if f.kind.as_str() == RESOURCE_FIELD_KIND_HIDDEN {
                hidden_fields.push((resource_field_name(f), text(&f.value)));
            }
        }
        if resource_has_visible_fields(s) {
            let mut fields = Vec::new();
            for f in &s.fields {
                if f.kind.as_str() != RESOURCE_FIELD_KIND_HIDDEN {
                    fields.push((
                        media_resource_form_field_span(f),
                        resource_form_field_view(c, f, o)?,
                    ));
                }
            }
            visible_sections.push(MediaFormSectionView {
                key: s.key.as_str().to_owned(),
                title: s.title.clone(),
                description: s.description.clone(),
                layout: media_resource_form_section_layout(s),
                fields,
            });
        }
    }
    Ok(SharedHtml::from_node(html! {
        @for (name, value) in &hidden_fields {
            input type="hidden" name=(name) value=(value);
        }
        @for section in &visible_sections {
            section
                data-cms-part="media-form-section"
                data-section=(section.key)
                data-layout=(section.layout)
            {
                @if !section.title.trim().is_empty() {
                    header data-cms-part="section-header" {
                        h2 data-cms-part="section-title" { (section.title) }
                        @if !section.description.trim().is_empty() {
                            p data-cms-part="section-description" { (section.description) }
                        }
                    }
                }
                div data-cms-part="media-form-fields" data-layout=(section.layout) {
                    @for (span, field) in &section.fields {
                        div data-cms-part="media-form-field" data-span=(*span) {
                            (field)
                        }
                    }
                }
            }
        }
    }))
}

#[must_use]
/// Select semantic two-column layout for identity/metadata sections and stacked layout otherwise.
pub fn media_resource_form_section_layout(s: &ResourceFormSectionVM) -> &'static str {
    match s.key.as_str() {
        "identity" | "metadata" => "two-column",
        _ => "stack",
    }
}

#[must_use]
/// Select full-width span for wide media URL/text fields and default span otherwise.
pub fn media_resource_form_field_span(f: &ResourceFieldVM) -> &'static str {
    match resource_field_name(f).trim() {
        "url" | "title" | "description" | "alt" | "thumbnail_url" => "full",
        _ => "default",
    }
}

#[must_use]
/// Find the first field matching the trimmed name case-insensitively and convert its trimmed bytes to display text.
pub fn media_resource_field_value(p: &ResourceFormPageVM, name: &str) -> String {
    if name.trim().is_empty() {
        return String::new();
    }
    p.sections
        .iter()
        .flat_map(|s| &s.fields)
        .find(|f| {
            resource_field_name(f)
                .trim()
                .eq_ignore_ascii_case(name.trim())
        })
        .map_or_default(|f| text(f.value.trim()))
}

#[must_use]
/// Normalize the current media kind field for preview selection.
pub fn media_resource_preview_kind(p: &ResourceFormPageVM) -> String {
    crate::media::assets::normalize_media_kind(media_resource_field_value(p, "kind"))
}

#[must_use]
/// Prefer the thumbnail URL, otherwise use the asset URL only for image media.
pub fn media_resource_preview_url(p: &ResourceFormPageVM) -> String {
    let thumb = media_resource_field_value(p, "thumbnail_url");
    if !thumb.trim().is_empty() {
        thumb.trim().into()
    } else if media_resource_preview_kind(p) == "image" {
        media_resource_field_value(p, "url").trim().into()
    } else {
        String::new()
    }
}

#[must_use]
/// Render one preview metadata term/value pair, initially hiding it when its value is blank.
pub fn media_resource_preview_meta(name: &str, label: &str, value: &str) -> SharedHtml {
    let name = name.to_owned();
    let label = label.to_owned();
    let value = value.to_owned();
    let is_hidden = value.trim().is_empty();
    SharedHtml::from_node(html! {
        div data-cms-part="media-preview-meta" data-media-preview-meta=(name) hidden[is_hidden] {
            dt data-cms-part="meta-label" { (label) }
            dd data-cms-part="meta-value" { (value) }
        }
    })
}

#[must_use]
/// Render the current media preview, fallback icons, alternative text, and live metadata targets.
pub fn media_resource_preview_panel(
    c: ResourceRenderContext<'_>,
    p: &ResourceFormPageVM,
) -> SharedHtml {
    let preview = media_resource_preview_url(p);
    let alt = media_resource_field_value(p, "alt");
    let title = media_resource_field_value(p, "title");
    let fallback = c.t("media.preview.alt_fallback");
    let resolved_alt = first(&[&alt, &title, &fallback]).to_owned();
    let kind = media_resource_preview_kind(p);
    let panel_title = c.t("media.inline_create.live_preview");
    let panel_description = c.t("media.inline_create.preview_meta_hint");
    let image_icon = super::render_dashboard::media_dashboard_preview_icon("image");
    let document_icon = super::render_dashboard::media_dashboard_preview_icon("document");
    let meta_items: Vec<SharedHtml> = [
        ("kind", "media.form.kind_label"),
        ("source_kind", "media.form.source_kind_label"),
        ("status", "media.form.status_label"),
        ("url", "media.form.url_label"),
    ]
    .into_iter()
    .map(|(name, key)| {
        media_resource_preview_meta(name, &c.t(key), &media_resource_field_value(p, name))
    })
    .collect();
    SharedHtml::from_node(html! {
        section data-cms-part="media-preview-panel" {
            header data-cms-part="panel-header" {
                h2 data-cms-part="panel-title" { (panel_title) }
                @if !panel_description.trim().is_empty() {
                    p data-cms-part="panel-description" { (panel_description) }
                }
            }
            figure
                data-cms-part="media-preview-frame"
                data-media-preview-frame
                data-alt-fallback=(fallback)
            {
                @if !preview.is_empty() {
                    img src=(preview) alt=(resolved_alt);
                }
                span data-media-preview-fallback hidden[!preview.is_empty()] aria-hidden="true" {
                    span data-media-preview-icon="image" hidden[kind != "image"] {
                        (image_icon)
                    }
                    span data-media-preview-icon="file" hidden[kind == "image"] {
                        (document_icon)
                    }
                }
            }
            dl data-cms-part="media-preview-meta-list" {
                @for meta in &meta_items {
                    (meta)
                }
            }
        }
    })
}

/// Map English weekday spellings or abbreviations to a Sunday-based index, defaulting to Sunday.
fn resource_week_starts_on(value: &str) -> usize {
    match value.trim().to_lowercase().as_str() {
        "monday" | "mon" => 1,
        "tuesday" | "tue" => 2,
        "wednesday" | "wed" => 3,
        "thursday" | "thu" => 4,
        "friday" | "fri" => 5,
        "saturday" | "sat" => 6,
        _ => 0,
    }
}
