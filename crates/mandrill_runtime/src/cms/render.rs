//! Populated Tier-1/Tier-2 `@ui-sdk/web` rendering standing strictly on
//! `crates/effect_cms::resourcepages` + `crates/effect_cms::forms` + `crates/effect_html::datastar`.
//! Zero hardcoded HTML strings, zero hardcoded English translation tables, zero manual SSE strings.

use super::domain::synthetic_request;
use super::{
    CmsState, JSON_DEPTH, RegisteredResource, j_as_arr, j_as_obj, j_bool, j_i64, j_str, j_str_or,
    json_obj, write_json_value_to_string,
};
use crate::abi::MandrillStatus;
use crate::effect_ops::parse_json_value;
use crate::ffi::BridgeResult;
use crate::html::HtmlState;
use crate::runtime::MandrillRuntimeInner;
use effect::JsonValue;
use effect_cms::commands::{InputBytes, SubmitActionVM};
use effect_cms::content::sanitize_html;
use effect_cms::dashboards::{
    DashboardActionVM, ResourceDashboardMetricVM, ResourceDashboardPageVM,
    ResourceDashboardSectionVM,
};
use effect_cms::definitions::{
    RESOURCE_ACTION_TRANSLATE, ResourceAction, ResourceFieldKey, ResourceFieldKind,
    ResourceKind, ResourceSectionKey, ResourceViewMode, SharedList,
};
use effect_cms::forms::{
    FormStatusVM, LocalizedTab, LocalizedTabsProps, ResourceFieldOptionVM, ResourceFieldVM,
    ResourceFormPageVM, ResourceFormSectionVM, decide_mode, filter_submit_actions, localized_tabs,
};
use effect_cms::localization::TranslateKeyFunc;
use effect_cms::rendering::{
    ListFiltersVM, ListPaginationVM, ListToolbarVM, RESOURCE_ITEM_ACTION_KIND_DELETE,
    RESOURCE_ITEM_ACTION_KIND_EDIT, ResourceDetailPageVM, ResourceDetailSectionVM,
    ResourceFilterOptionVM, ResourceItemActionKind, ResourceItemActionVM, ResourceListItemVM,
    ResourceListPageVM, ResourceListSectionVM, ResourceMetaVM,
};
use effect_cms::resourcepages::{
    ResourceFormRenderOptions, ResourcePageBreadcrumbProps, ResourcePageShellOptions,
    ResourceRenderContext, management_form_submit_actions, resource_dashboard_page_content,
    resource_detail_page_content, resource_form_page_content, resource_list_page_content,
};
use effect_cms::routing::ManagementBreadcrumbVM;
use effect_cms::validation::{ValidationCode, ValidationIssueVM};
use effect_html::datastar::DatastarPatchMode;
use effect_html::{SharedHtml, html};
use effect_server::Request;
use std::collections::BTreeMap;
use std::num::NonZeroU32;
use std::sync::Arc;

fn make_translator(cms: &CmsState, locale: &str) -> TranslateKeyFunc<Request> {
    let loc = locale.trim().to_owned();
    let table: BTreeMap<String, String> = cms.translations.with(|m| {
        let mut merged = m.get("").cloned().unwrap_or_default();
        if let Some((base, _)) = loc.split_once(['-', '_'])
            && let Some(base_map) = m.get(base)
        {
            for (k, v) in base_map {
                let _ = merged.insert(k.clone(), v.clone());
            }
        }
        if let Some(exact) = m.get(&loc) {
            for (k, v) in exact {
                let _ = merged.insert(k.clone(), v.clone());
            }
        }
        merged
    });
    Arc::new(move |_req: &Request, key: &str| {
        table.get(key).cloned().unwrap_or_else(|| key.to_owned())
    })
}

fn render_cms_breadcrumb(props: &ResourcePageBreadcrumbProps<'_>) -> SharedHtml {
    let dash_href = props.dashboard_route.clone();
    let dash_label = props.dashboard_label.clone();
    let current = props.current.clone();
    SharedHtml::from_node(html! {
        nav aria-label="Breadcrumb" data-cms-part="breadcrumb" {
            ol data-cms-part="breadcrumb-list" {
                li data-cms-part="breadcrumb-item" {
                    a href=(dash_href) { (dash_label) }
                }
                li data-cms-part="breadcrumb-item" aria-current="page" {
                    (current)
                }
            }
        }
    })
}

fn default_shell_options(
    csrf_field_name: String,
    csrf_token: String,
    req: &Request,
    translator: TranslateKeyFunc<Request>,
) -> ResourcePageShellOptions<'_> {
    let has_csrf = !csrf_token.trim().is_empty();
    let tr_tabs = Arc::clone(&translator);
    let tr_media = translator;
    ResourcePageShellOptions {
        breadcrumb: Some(Arc::new(render_cms_breadcrumb)),
        csrf_field_name: if has_csrf {
            if csrf_field_name.trim().is_empty() {
                "_csrf".to_owned()
            } else {
                csrf_field_name
            }
        } else {
            String::new()
        },
        csrf_token,
        form_submit_actions: Some(Arc::new(management_form_submit_actions)),
        form_render_options: ResourceFormRenderOptions {
            localized_tabs: Some(Arc::new(move |props| {
                localized_tabs(req, Some(&tr_tabs), props)
            })),
            media_attachment_manager: Some(Arc::new(move |props| {
                effect_cms::media::presentation::media_attachment_manager(
                    ResourceRenderContext {
                        request: Some(req),
                        translate: Some(&tr_media),
                        translate_args: None,
                    },
                    props,
                )
            })),
            default_textarea_rows: NonZeroU32::new(4),
        },
        ..Default::default()
    }
}

/// Render a canonical page (or Tier-2 `SharedHtml` override when registered).
pub fn render_canonical_page(
    cms: &CmsState,
    kind: &str,
    page_kind: u32,
    title: &str,
    csrf_token: &str,
) -> BridgeResult<String> {
    let rec = cms.lookup_resource(kind)?;
    let idx = super::page_kind_index(page_kind)?;
    if let Some(ov) = rec.page_overrides.get(idx).and_then(Option::as_ref) {
        let heading = if title.trim().is_empty() {
            rec.plural_label.as_str()
        } else {
            title
        };
        return cms.wrap_layout(heading, ov);
    }
    let mut payload = BTreeMap::new();
    if !title.trim().is_empty() {
        let _ = payload.insert("title".to_owned(), JsonValue::String(title.to_owned()));
    }
    if !csrf_token.trim().is_empty() {
        let _ = payload.insert(
            "csrf_token".to_owned(),
            JsonValue::String(csrf_token.to_owned()),
        );
    }
    let json = write_json_value_to_string(&json_obj(payload))?;
    match page_kind {
        0 => render_list_page_with_data(cms, kind, &json),
        1 => render_detail_page_with_data(cms, kind, &json),
        2 => render_form_page_with_state(cms, kind, &json),
        3 => render_dashboard_page_with_data(cms, kind, &json),
        _ => Err((MandrillStatus::InvalidArg, "invalid CMS page_kind")),
    }
}

fn build_list_pagination(
    page: i64,
    page_size: i64,
    total_items: i64,
    res_base: &str,
) -> ListPaginationVM {
    let total_pages = if total_items <= 0 {
        1
    } else {
        (total_items + page_size - 1) / page_size
    };
    ListPaginationVM {
        page,
        page_size,
        total_items,
        total_pages,
        has_prev: page > 1,
        has_next: page < total_pages,
        prev_href: if page > 1 {
            format!("{res_base}?page={}", page - 1)
        } else {
            String::new()
        },
        next_href: if page < total_pages {
            format!("{res_base}?page={}", page + 1)
        } else {
            String::new()
        },
        links: None,
    }
}

fn resolve_display_title(
    cms: &CmsState,
    locale: &str,
    explicit: Option<&str>,
    display_key: &str,
    fallback: &str,
) -> String {
    if let Some(s) = explicit
        && !s.trim().is_empty()
    {
        return s.to_owned();
    }
    if !display_key.trim().is_empty() {
        return cms.translate(locale, display_key.trim());
    }
    fallback.to_owned()
}

fn build_list_page_vm(
    cms: &CmsState,
    rec: &RegisteredResource,
    m: &JsonValue,
    locale: &str,
    base: &str,
    res_base: &str,
) -> (String, ResourceListPageVM) {
    let csrf = j_str_or(m, "csrf_token", "");
    let manage_view = j_bool(m, "manage_view").unwrap_or(true);
    let title = resolve_display_title(
        cms,
        locale,
        j_str(m, "title"),
        &rec.definition.display.list_title_key,
        &rec.plural_label,
    );
    let subtitle = j_str_or(m, "subtitle", "");
    let search_val = j_str_or(m, "search", "");
    let active_filters = m.get("active_filters").and_then(j_as_obj);
    let items: Vec<ResourceListItemVM> = m.get("items").and_then(j_as_arr).map_or_default(|arr| {
        arr.iter()
            .filter_map(j_as_obj)
            .map(|row| build_list_item(row, res_base, manage_view, &csrf, cms, locale))
            .collect()
    });
    let total_items = j_i64(m, "total_count")
        .or_else(|| j_i64(m, "total"))
        .unwrap_or_else(|| i64::try_from(items.len()).unwrap_or(i64::MAX));
    let page = j_i64(m, "page").unwrap_or(1).max(1);
    let page_size = j_i64(m, "page_size")
        .unwrap_or_else(|| i64::from(rec.default_page_size))
        .max(1);
    let filter_opts = build_list_filters(rec, active_filters, res_base, cms, locale);
    let pagination = build_list_pagination(page, page_size, total_items, res_base);
    let vm = ResourceListPageVM {
        kind: rec.definition.kind.clone(),
        mode: ResourceViewMode::new(if manage_view { "manage" } else { "list" }),
        title: title.clone(),
        subtitle: subtitle.clone(),
        breadcrumb: ManagementBreadcrumbVM {
            dashboard_route: base.to_owned(),
            dashboard_label: cms.translate(locale, "common.dashboard"),
            current_label: title.clone(),
            current_subtitle: subtitle,
        },
        new_href: format!("{res_base}/new"),
        is_logged_in: manage_view,
        can_create: manage_view,
        manage_view,
        toolbar: ListToolbarVM {
            action: res_base.to_owned(),
            search_key: ResourceFieldKey::new("q"),
            search_value: InputBytes::from(search_val),
            ..Default::default()
        },
        filters: filter_opts.clone(),
        filter_state: ListFiltersVM {
            options: filter_opts,
        },
        pagination,
        sections: vec![ResourceListSectionVM {
            key: ResourceSectionKey::new("results"),
            title: String::new(),
            description: String::new(),
            items,
        }],
        ..Default::default()
    };
    (title, vm)
}

/// Render a populated Tier-1/Tier-2 list page via `effect_cms::resourcepages::resource_list_page_content`.
pub fn render_list_page_with_data(
    cms: &CmsState,
    kind: &str,
    payload_json: &str,
) -> BridgeResult<String> {
    let rec = cms.lookup_resource(kind)?;
    if let Some(ov) = rec.page_overrides.first().and_then(Option::as_ref) {
        return cms.wrap_layout(&rec.plural_label, ov);
    }
    let parsed = parse_json_value(payload_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid list page payload JSON"))?;
    let m = j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "list payload must be object"))?;
    let locale = j_str_or(m, "locale", "");
    let base_path = cms.effective_base_path(j_str(m, "base_path"));
    let base = base_path.trim_end_matches('/');
    let res_base = format!("{base}/{kind}");
    let csrf = j_str_or(m, "csrf_token", "");
    let csrf_field_name = cms.effective_csrf_field_name(j_str(m, "csrf_field_name"));
    let (title, vm) = build_list_page_vm(cms, &rec, m, &locale, base, &res_base);
    let req = synthetic_request(&res_base)?;
    let translator = make_translator(cms, &locale);
    let ctx = ResourceRenderContext {
        request: Some(&req),
        translate: Some(&translator),
        translate_args: None,
    };
    let opts = default_shell_options(csrf_field_name, csrf, &req, Arc::clone(&translator));
    let html = resource_list_page_content(ctx, &vm, &opts);
    cms.wrap_layout(&title, &html)
}

fn build_list_filters(
    rec: &RegisteredResource,
    active_filters: Option<&JsonValue>,
    res_base: &str,
    cms: &CmsState,
    locale: &str,
) -> Vec<ResourceFilterOptionVM> {
    let mut filter_opts = Vec::new();
    for fdef in rec.definition.filters.to_vec() {
        let active_val = active_filters.and_then(|af| j_str(af, fdef.key.as_str()));
        for opt in fdef.options.to_vec() {
            let oval = opt.value.as_str();
            filter_opts.push(ResourceFilterOptionVM {
                key: fdef.key.clone(),
                value: oval.to_owned(),
                active: active_val == Some(oval),
                href: format!("{res_base}?{}={oval}", fdef.param),
                label: cms.translate(locale, &opt.label_key),
            });
        }
    }
    filter_opts
}

fn build_list_item(
    row: &JsonValue,
    res_base: &str,
    manage_view: bool,
    csrf: &str,
    cms: &CmsState,
    locale: &str,
) -> ResourceListItemVM {
    let id = j_str_or(row, "id", "");
    let detail_href = j_str_or(row, "detail_href", &format!("{res_base}/{id}"));
    let updated_at = j_str_or(row, "updated_at", "");
    let mut meta: Vec<ResourceMetaVM> = Vec::new();
    if !updated_at.trim().is_empty() {
        meta.push(ResourceMetaVM {
            label: cms.translate(locale, "common.updated"),
            value: updated_at,
            ..Default::default()
        });
    }
    let row_del_csrf = j_str_or(row, "delete_csrf_token", csrf);
    let actions = if manage_view && !id.is_empty() {
        Some(SharedList::new(vec![
            ResourceItemActionVM {
                kind: ResourceItemActionKind::new(RESOURCE_ITEM_ACTION_KIND_EDIT),
                label: cms.translate(locale, "common.edit"),
                href: format!("{res_base}/{id}/edit"),
                confirm_message: String::new(),
                csrf_token: String::new(),
            },
            ResourceItemActionVM {
                kind: ResourceItemActionKind::new(RESOURCE_ITEM_ACTION_KIND_DELETE),
                label: cms.translate(locale, "common.delete"),
                href: format!("{res_base}/{id}/delete"),
                confirm_message: String::new(),
                csrf_token: row_del_csrf,
            },
        ]))
    } else {
        None
    };
    ResourceListItemVM {
        key: id,
        title: InputBytes::from(j_str_or(row, "title", "")),
        summary: InputBytes::from(j_str_or(row, "summary", "")),
        detail_href,
        status: j_str_or(row, "status", ""),
        meta: (!meta.is_empty()).then(|| SharedList::new(meta)),
        actions,
        ..Default::default()
    }
}

fn build_detail_sections(cms: &CmsState, m: &JsonValue, locale: &str) -> Vec<ResourceDetailSectionVM> {
    let mut sections: Vec<ResourceDetailSectionVM> = Vec::new();
    let fields: Vec<ResourceFieldVM> = m.get("fields").and_then(j_as_arr).map_or_default(|arr| {
        arr.iter()
            .filter_map(j_as_obj)
            .map(|f| {
                let fk = j_str_or(f, "key", "");
                let val = j_str_or(f, "value", "");
                ResourceFieldVM {
                    key: ResourceFieldKey::new(fk.as_str()),
                    kind: ResourceFieldKind::new("text"),
                    name: fk.clone(),
                    label: j_str_or(f, "label", &fk),
                    value: InputBytes::from(val.as_str()),
                    display_value: val,
                    ..Default::default()
                }
            })
            .collect()
    });
    if !fields.is_empty() {
        sections.push(ResourceDetailSectionVM {
            key: ResourceSectionKey::new("overview"),
            title: cms.translate(locale, "common.details"),
            fields,
            ..Default::default()
        });
    }
    let raw_body = j_str_or(m, "body_html", "");
    if !raw_body.trim().is_empty() {
        sections.push(ResourceDetailSectionVM {
            key: ResourceSectionKey::new("content"),
            title: cms.translate(locale, "common.content"),
            body: sanitize_html(&raw_body),
            body_is_html: true,
            ..Default::default()
        });
    }
    sections
}

/// Render a populated Tier-1/Tier-2 detail page via `effect_cms::resourcepages::resource_detail_page_content`.
pub fn render_detail_page_with_data(
    cms: &CmsState,
    kind: &str,
    payload_json: &str,
) -> BridgeResult<String> {
    let rec = cms.lookup_resource(kind)?;
    if let Some(ov) = rec.page_overrides.get(1).and_then(Option::as_ref) {
        return cms.wrap_layout(&rec.singular_label, ov);
    }
    let parsed = parse_json_value(payload_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid detail page payload JSON"))?;
    let m = j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "detail payload must be object"))?;
    let locale = j_str_or(m, "locale", "");
    let base_path = cms.effective_base_path(j_str(m, "base_path"));
    let base = base_path.trim_end_matches('/');
    let res_base = format!("{base}/{kind}");
    let id = j_str_or(m, "id", "");
    let title = resolve_display_title(
        cms,
        &locale,
        j_str(m, "title"),
        &rec.definition.display.detail_title_key,
        &rec.singular_label,
    );
    let csrf = j_str_or(m, "csrf_token", "");
    let csrf_field_name = cms.effective_csrf_field_name(j_str(m, "csrf_field_name"));
    let manage_view = j_bool(m, "manage_view").unwrap_or(true);
    let sections = build_detail_sections(cms, m, &locale);

    let vm = ResourceDetailPageVM {
        kind: rec.definition.kind,
        mode: ResourceViewMode::new("detail"),
        title: title.clone(),
        breadcrumb: ManagementBreadcrumbVM {
            dashboard_route: base.to_owned(),
            dashboard_label: cms.translate(&locale, "common.dashboard"),
            current_label: title.clone(),
            current_subtitle: rec.plural_label,
        },
        back_href: res_base.clone(),
        edit_href: if id.is_empty() {
            String::new()
        } else {
            format!("{res_base}/{id}/edit")
        },
        delete_action: if id.is_empty() {
            String::new()
        } else {
            format!("{res_base}/{id}/delete")
        },
        can_edit: manage_view,
        is_logged_in: manage_view,
        manage_view,
        sections,
        ..Default::default()
    };

    let req = synthetic_request(&res_base)?;
    let translator = make_translator(cms, &locale);
    let ctx = ResourceRenderContext {
        request: Some(&req),
        translate: Some(&translator),
        translate_args: None,
    };
    let opts = default_shell_options(csrf_field_name, csrf, &req, Arc::clone(&translator));
    let html = resource_detail_page_content(ctx, &vm, &opts);
    cms.wrap_layout(&title, &html)
}

fn build_form_page_vm(
    cms: &CmsState,
    rec: &RegisteredResource,
    m: &JsonValue,
    locale: &str,
    base: &str,
    res_base: &str,
) -> (String, ResourceFormPageVM) {
    let mode_str = j_str_or(m, "mode", "new");
    let record_id = j_str_or(m, "record_id", "");
    let (display_key, fallback_title) = if mode_str == "edit" {
        (
            rec.definition.display.edit_title_key.as_str(),
            format!("Edit {}", rec.singular_label),
        )
    } else {
        (
            rec.definition.display.new_title_key.as_str(),
            format!("New {}", rec.singular_label),
        )
    };
    let title = resolve_display_title(cms, locale, j_str(m, "title"), display_key, &fallback_title);
    let default_action = if mode_str == "edit" && !record_id.is_empty() {
        format!("{res_base}/{record_id}")
    } else {
        res_base.to_owned()
    };
    let action_href = j_str_or(m, "action_href", &default_action);
    let cancel_href = j_str_or(m, "cancel_href", res_base);
    let values_map = m.get("values").and_then(j_as_obj);
    let localized_map = m.get("localized_values").and_then(j_as_obj);
    let locales: Vec<String> = m.get("locales").and_then(j_as_arr).map_or_default(|arr| {
        arr.iter()
            .filter_map(|v| v.as_str().map(ToOwned::to_owned))
            .collect()
    });
    let issues = parse_validation_issues(m);
    let sections = build_form_sections(rec, values_map, localized_map, &locales, &issues);
    let decision = decide_mode(&ResourceViewMode::new(&mode_str));
    let submit_actions = resolve_form_submit_actions(cms, rec, &decision.mode, locale);
    let vm = ResourceFormPageVM {
        kind: rec.definition.kind.clone(),
        mode: decision.mode,
        title: title.clone(),
        breadcrumb: ManagementBreadcrumbVM {
            dashboard_route: base.to_owned(),
            dashboard_label: cms.translate(locale, "common.dashboard"),
            current_label: title.clone(),
            current_subtitle: rec.plural_label.clone(),
        },
        action_href,
        cancel_href,
        actions: submit_actions,
        widgets: rec.definition.widgets.to_vec(),
        status: FormStatusVM {
            code: if issues.is_empty() {
                ValidationCode::new("valid")
            } else {
                ValidationCode::new("invalid")
            },
            message: j_str_or(m, "status_message", ""),
            issues,
            ..Default::default()
        },
        sections,
        ..Default::default()
    };
    (title, vm)
}

/// Render a populated Tier-1/Tier-2 form page via `effect_cms::resourcepages::resource_form_page_content`.
pub fn render_form_page_with_state(
    cms: &CmsState,
    kind: &str,
    payload_json: &str,
) -> BridgeResult<String> {
    let rec = cms.lookup_resource(kind)?;
    if let Some(ov) = rec.page_overrides.get(2).and_then(Option::as_ref) {
        return cms.wrap_layout(&rec.singular_label, ov);
    }
    let parsed = parse_json_value(payload_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid form page payload JSON"))?;
    let m = j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "form payload must be object"))?;
    let locale = j_str_or(m, "locale", "");
    let base_path = cms.effective_base_path(j_str(m, "base_path"));
    let base = base_path.trim_end_matches('/');
    let res_base = format!("{base}/{kind}");
    let csrf = j_str_or(m, "csrf_token", "");
    let csrf_field_name = cms.effective_csrf_field_name(j_str(m, "csrf_field_name"));
    let (title, vm) = build_form_page_vm(cms, &rec, m, &locale, base, &res_base);
    let req = synthetic_request(&res_base)?;
    let translator = make_translator(cms, &locale);
    let ctx = ResourceRenderContext {
        request: Some(&req),
        translate: Some(&translator),
        translate_args: None,
    };
    let opts = default_shell_options(csrf_field_name, csrf, &req, Arc::clone(&translator));
    let html = resource_form_page_content(ctx, &vm, &opts)
        .map_err(|_| (MandrillStatus::InvalidConfig, "CMS form page render failed"))?;
    cms.wrap_layout(&title, &html)
}

fn parse_validation_issues(m: &JsonValue) -> Vec<ValidationIssueVM> {
    m.get("issues").and_then(j_as_arr).map_or_default(|arr| {
        arr.iter()
            .filter_map(j_as_obj)
            .map(|im| {
                let fld = j_str_or(im, "field", "");
                ValidationIssueVM {
                    path: fld.clone(),
                    field: fld.clone(),
                    field_key: fld.clone(),
                    field_name: fld.clone(),
                    field_id: fld,
                    code: j_str_or(im, "code", "invalid"),
                    message: j_str_or(im, "message", ""),
                }
            })
            .collect()
    })
}

fn resolve_form_submit_actions(
    cms: &CmsState,
    rec: &RegisteredResource,
    mode: &ResourceViewMode,
    locale: &str,
) -> Vec<SubmitActionVM> {
    let mut all_actions: Vec<ResourceAction> = rec.definition.actions.to_vec();
    let has_loc = !rec.definition.widgets.is_empty()
        || rec
            .definition
            .form
            .sections
            .to_vec()
            .iter()
            .any(|s| s.fields.to_vec().iter().any(|f| f.kind.as_str() == "localized"));
    if has_loc && !all_actions.iter().any(|a| a.as_str() == RESOURCE_ACTION_TRANSLATE) {
        all_actions.push(ResourceAction::new(RESOURCE_ACTION_TRANSLATE));
    }
    let all_vms: Vec<SubmitActionVM> = all_actions
        .into_iter()
        .map(|act| {
            let key = format!("common.{}", act.as_str());
            SubmitActionVM {
                action: act,
                label: cms.translate(locale, &key),
            }
        })
        .collect();
    filter_submit_actions(all_vms, mode)
}

fn build_localized_tabs_for_field(
    fd: &effect_cms::definitions::ResourceFormFieldDefinition,
    localized_map: Option<&JsonValue>,
    locales: &[String],
) -> Option<Arc<LocalizedTabsProps>> {
    if fd.kind.as_str() != "localized" {
        return None;
    }
    let tabs_locales = if locales.is_empty() {
        vec!["en".to_owned()]
    } else {
        locales.to_vec()
    };
    let loc_field_vals = localized_map
        .and_then(|lm| lm.get(fd.key.as_str()).or_else(|| lm.get(&fd.name)))
        .and_then(j_as_obj);
    let tabs: Vec<LocalizedTab> = tabs_locales
        .iter()
        .map(|loc| {
            let entry = loc_field_vals.and_then(|m| m.get(loc)).and_then(j_as_obj);
            let lv = entry.map_or_else(String::new, |e| j_str_or(e, "value", ""));
            let lf = entry.map_or_else(
                || "markdown".to_owned(),
                |e| j_str_or(e, "format", "markdown"),
            );
            LocalizedTab {
                value: loc.clone(),
                label: loc.clone(),
                required: fd.required,
                has_content: !lv.trim().is_empty(),
                field_key: format!("{}_{}", fd.name, loc),
                field_value: InputBytes::from(lv),
                format_value: InputBytes::from(lf),
                field_id: format!("{}-{loc}", fd.input_id),
                field_label: format!("{} ({loc})", fd.label_key),
                ..Default::default()
            }
        })
        .collect();
    let default_tab = tabs
        .first()
        .map_or_else(|| "en".to_owned(), |t| t.value.clone());
    Some(Arc::new(LocalizedTabsProps {
        default_value: default_tab,
        aria_label: fd.label_key.clone(),
        tabs,
        ..Default::default()
    }))
}

fn build_single_form_field(
    rec: &RegisteredResource,
    fd: effect_cms::definitions::ResourceFormFieldDefinition,
    values_map: Option<&JsonValue>,
    localized_map: Option<&JsonValue>,
    locales: &[String],
    issues: &[ValidationIssueVM],
) -> ResourceFieldVM {
    let extras = rec.form_defaults.get(&fd.name);
    let default_val = extras.map_or("", |e| e.default_value.as_str());
    let val_str = values_map
        .and_then(|vm| j_str(vm, &fd.name).or_else(|| j_str(vm, fd.key.as_str())))
        .unwrap_or(default_val);
    let sec_val = extras.map_or("", |e| e.secondary_value.as_str());
    let options: Vec<ResourceFieldOptionVM> = extras.map_or_default(|e| {
        e.options
            .iter()
            .map(|(ov, ol)| ResourceFieldOptionVM {
                value: ov.clone(),
                label: ol.clone(),
                selected: ov == val_str,
                attrs: BTreeMap::new(),
            })
            .collect()
    });
    let field_issues: Vec<ValidationIssueVM> = issues
        .iter()
        .filter(|iss| {
            iss.field == fd.name || iss.field_key == fd.key.as_str() || iss.path == fd.name
        })
        .cloned()
        .collect();
    let err_msg = field_issues
        .first()
        .map_or_else(String::new, |i| i.message.clone());
    let prepared_editor = rec
        .typed_editors
        .get(fd.key.as_str())
        .or_else(|| rec.typed_editors.get(&fd.name))
        .cloned();
    let loc_tabs = build_localized_tabs_for_field(&fd, localized_map, locales);
    ResourceFieldVM {
        prepared_editor,
        key: fd.key,
        kind: fd.kind,
        name: fd.name,
        input_id: fd.input_id,
        label: fd.label_key,
        value: InputBytes::from(val_str),
        display_value: val_str.to_owned(),
        placeholder: fd.placeholder_key,
        help_text: fd.help_text_key,
        description: fd.description_key,
        required: fd.required,
        rows: fd.rows,
        secondary_name: fd.secondary_name,
        secondary_id: fd.secondary_id,
        secondary_value: sec_val.to_owned(),
        options,
        localized_tabs: loc_tabs,
        error: !field_issues.is_empty(),
        error_message: err_msg,
        errors: field_issues,
        ..Default::default()
    }
}

fn build_form_sections(
    rec: &RegisteredResource,
    values_map: Option<&JsonValue>,
    localized_map: Option<&JsonValue>,
    locales: &[String],
    issues: &[ValidationIssueVM],
) -> Vec<ResourceFormSectionVM> {
    rec.definition
        .form
        .sections
        .to_vec()
        .into_iter()
        .map(|sec| {
            let fields = sec
                .fields
                .to_vec()
                .into_iter()
                .map(|fd| {
                    build_single_form_field(rec, fd, values_map, localized_map, locales, issues)
                })
                .collect();
            ResourceFormSectionVM {
                key: sec.key,
                title: sec.title_key,
                description: sec.description_key,
                fields,
            }
        })
        .collect()
}

fn build_dashboard_sections(m: &JsonValue) -> Vec<ResourceDashboardSectionVM> {
    m.get("sections").and_then(j_as_arr).map_or_default(|arr| {
        arr.iter()
            .filter_map(j_as_obj)
            .map(|s| {
                let metrics: Vec<ResourceDashboardMetricVM> =
                    s.get("metrics").and_then(j_as_arr).map_or_default(|ma| {
                        ma.iter()
                            .filter_map(j_as_obj)
                            .map(|mt| ResourceDashboardMetricVM {
                                key: j_str_or(mt, "key", ""),
                                label: j_str_or(mt, "label", ""),
                                value: j_str_or(mt, "value", ""),
                                description: j_str_or(mt, "description", ""),
                            })
                            .collect()
                    });
                let actions: Vec<DashboardActionVM> =
                    s.get("actions").and_then(j_as_arr).map_or_default(|aa| {
                        aa.iter()
                            .filter_map(j_as_obj)
                            .map(|a| DashboardActionVM {
                                label: j_str_or(a, "label", ""),
                                href: j_str_or(a, "href", ""),
                                icon: j_str_or(a, "icon", ""),
                                ..Default::default()
                            })
                            .collect()
                    });
                ResourceDashboardSectionVM {
                    key: ResourceSectionKey::new(j_str_or(s, "key", "metrics")),
                    title: j_str_or(s, "title", ""),
                    description: j_str_or(s, "description", ""),
                    metrics: (!metrics.is_empty()).then(|| SharedList::new(metrics)),
                    actions: (!actions.is_empty()).then(|| SharedList::new(actions)),
                    ..Default::default()
                }
            })
            .collect()
    })
}

/// Render a populated Tier-1/Tier-2 dashboard page via `effect_cms::resourcepages::resource_dashboard_page_content`.
pub fn render_dashboard_page_with_data(
    cms: &CmsState,
    kind: &str,
    payload_json: &str,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    let reg_rec = cms.lookup_resource(kind).ok();
    if let Some(rec) = reg_rec.as_ref()
        && let Some(ov) = rec.page_overrides.get(3).and_then(Option::as_ref)
    {
        return cms.wrap_layout(&rec.plural_label, ov);
    }
    let parsed = parse_json_value(payload_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid dashboard payload JSON"))?;
    let m = j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "dashboard payload must be object"))?;
    let locale = j_str_or(m, "locale", "");
    let base_path = cms.effective_base_path(j_str(m, "base_path"));
    let default_dash = cms.effective_dashboard_title(None);
    let dash_title_key = reg_rec
        .as_ref()
        .map_or("", |r| r.definition.display.dashboard_title_key.as_str());
    let title = resolve_display_title(cms, &locale, j_str(m, "title"), dash_title_key, &default_dash);
    let dash_desc_key = reg_rec
        .as_ref()
        .map_or("", |r| r.definition.display.dashboard_subtitle_key.as_str());
    let subtitle = resolve_display_title(cms, &locale, j_str(m, "subtitle"), dash_desc_key, "");
    let csrf = j_str_or(m, "csrf_token", "");
    let csrf_field_name = cms.effective_csrf_field_name(j_str(m, "csrf_field_name"));
    let sections = build_dashboard_sections(m);

    let vm = ResourceDashboardPageVM {
        kind: ResourceKind::new(kind),
        mode: ResourceViewMode::new("dashboard"),
        title: title.clone(),
        subtitle,
        sections: (!sections.is_empty()).then(|| SharedList::new(sections)),
        ..Default::default()
    };

    let req = synthetic_request(&base_path)?;
    let translator = make_translator(cms, &locale);
    let ctx = ResourceRenderContext {
        request: Some(&req),
        translate: Some(&translator),
        translate_args: None,
    };
    let opts = default_shell_options(csrf_field_name, csrf, &req, Arc::clone(&translator));
    let html = resource_dashboard_page_content(ctx, &vm, &opts);
    cms.wrap_layout(&title, &html)
}

/// Render a Datastar v1 SSE live search/pagination patch strictly via `effect_html::datastar`.
pub fn render_search_sse(
    rt: &MandrillRuntimeInner,
    selector: &str,
    fragment_html: &str,
    url_signal: &str,
    next_url: &str,
    replace_mode: bool,
) -> BridgeResult<String> {
    rt.cms.require_enabled()?;
    if selector.trim().is_empty() {
        return Err((MandrillStatus::InvalidArg, "selector must not be empty"));
    }
    let mode = if replace_mode {
        DatastarPatchMode::Outer
    } else {
        DatastarPatchMode::Append
    };
    let mut out = HtmlState::datastar_patch_elements_raw(rt, Some(selector), mode, fragment_html)?;
    if !url_signal.trim().is_empty() {
        let mut sig = BTreeMap::new();
        let _ = sig.insert(
            url_signal.trim().to_owned(),
            JsonValue::String(next_url.to_owned()),
        );
        let sig_json = write_json_value_to_string(&json_obj(sig))?;
        let sig_frame = HtmlState::datastar_patch_signals(rt, sig_json.as_bytes())?;
        out.extend_from_slice(&sig_frame);
    }
    String::from_utf8(out)
        .map_err(|_| (MandrillStatus::InternalDefect, "datastar SSE output non-UTF-8"))
}
