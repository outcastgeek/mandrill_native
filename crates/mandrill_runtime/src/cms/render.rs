//! Populated 3-tier `effect_cms::resourcepages` renderers, specialized form widgets
//! (`LocalizedTabs`, `MediaAttachmentManager`, `relation_control`), media workbenches,
//! and Datastar live search/pagination SSE rendering.

use crate::abi::MandrillStatus;
use crate::cms::{CmsPageKind, CmsSubsystemState};
use effect_cms::attachments::{
    MediaAttachmentFormItem, MediaAttachmentManagerProps, MediaSurfaceMounts,
};
use effect_cms::commands::{InputBytes, SubmitActionVM};
use effect_cms::content::sanitize_html as cms_sanitize_html;
use effect_cms::dashboards::{
    ActionVM, DashboardSearchOptions, ResourceDashboardMetricVM, ResourceDashboardPageVM,
    ResourceDashboardSectionVM, new_dashboard_search_vm,
};
use effect_cms::definitions::{
    DashboardActionLocation, RESOURCE_FIELD_KIND_LOCALIZED, RESOURCE_FIELD_KIND_MEDIA,
    RESOURCE_LIST_LAYOUT_FEATURED, RESOURCE_SECTION_KEY_RESULTS, Registry, ResourceAction,
    ResourceFieldKey, ResourceFieldKind, ResourceKind, ResourceSectionKey, ResourceViewMode,
    SharedList,
};
use effect_cms::forms::{
    FormStatusVM, LocalizedFormatOption, LocalizedFormatSelectProps, LocalizedFormatSelectVM,
    LocalizedTab, LocalizedTabsAuthoringOptions, LocalizedTabsProps, LocalizedTextAreaPanelVM,
    RelationFormActionInput, RelationFormInput, RelationFormIssue, RelationFormLabels,
    RelationRowDraft, ResourceFieldVM, ResourceFormPageVM,
    attach_validation_issues_to_form_sections, filter_submit_actions, localized_format_select,
    localized_tabs, localized_text_area_panel, new_localized_tabs_authoring_props,
    prepare_relation_form,
};
use effect_cms::media::presentation::{media_attachment_manager, media_modal_roots};
use effect_cms::queries::{
    RELATION_LOOKUP_CHOICES, RelationLookupInput, RelationLookupMode, RelationLookupOptions,
    RelationLookupRecord, ResourceFilterChipVM, new_relation_lookup_binding,
    new_relation_lookup_record, new_relation_lookup_service, observe_relation_lookup,
    parse_relation_selection,
};
use effect_cms::render_html_to_string;
use effect_cms::rendering::{
    FeaturedSectionSplit, ListFiltersVM, ListPageLinkVM, ListPaginationVM, ListToolbarVM,
    RESOURCE_ITEM_ACTION_KIND_DELETE, RESOURCE_ITEM_ACTION_KIND_EDIT, ResourceDetailPageVM,
    ResourceDetailSectionVM, ResourceFilterOptionVM, ResourceItemActionKind, ResourceItemActionVM,
    ResourceListItemVM, ResourceListPageVM, ResourceListSectionVM, ResourceMetaVM, SEOView,
    resource_split_list_sections,
};
use effect_cms::resourcepages::{
    ResourceFormRenderOptions, ResourcePageLayoutProps, ResourcePageLayoutRenderer,
    ResourcePageShellOptions, managed_resource_dashboard_page, managed_resource_detail_page,
    managed_resource_form_page, managed_resource_list_page, management_form_submit_actions,
    resource_append_sse_url, resource_search_sse_url,
};
use effect_cms::routing::ManagementBreadcrumbVM;
use effect_cms::validation::{CODE_INVALID_REQUEST, ValidationCode, ValidationIssueVM};
use effect::{Cancellation, Exit, effect_sync, effect_try_sync};
use effect_html::{SharedHtml, html};
use effect_server::Request;
use effect_server::native::axum::body::Body;
use serde_json::Value;
use std::collections::{BTreeMap, HashMap};
use std::num::NonZeroUsize;
use std::sync::{Arc, PoisonError};

impl CmsSubsystemState {
    /// Render a canonical `effect_cms::resourcepages` list page (or registered `SharedHtml` override
    /// + optional outer layout) through `effect_html` into UTF-8 HTML.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::ProtocolError`] if HTML rendering fails.
    pub(crate) fn render_list_page(
        &self,
        page: &ResourceListPageVM,
        locale: &str,
        csrf_token: &str,
        csrf_field_name: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let layout = self.current_layout();
        self.with_render_context(locale, |ctx, _req, _tr| {
            let html_node = self
                .lookup_page_override(page.kind.as_str(), CmsPageKind::List)
                .map_or_else(
                    || {
                        let shell = build_shell_options(csrf_token, csrf_field_name, ctx, None);
                        managed_resource_list_page(ctx, page, &shell, layout.as_ref())
                    },
                    |override_body| {
                        apply_optional_layout(
                            &page.title,
                            page.seo_view.clone(),
                            override_body,
                            layout.as_ref(),
                        )
                    },
                );
            render_html_to_string(&html_node).map_err(|_| MandrillStatus::ProtocolError)
        })?
    }

    /// Render a canonical `effect_cms::resourcepages` detail page (or registered `SharedHtml`
    /// override + optional outer layout) through `effect_html` into UTF-8 HTML.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::ProtocolError`] if HTML rendering fails.
    pub(crate) fn render_detail_page(
        &self,
        page: &ResourceDetailPageVM,
        locale: &str,
        csrf_token: &str,
        csrf_field_name: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let layout = self.current_layout();
        self.with_render_context(locale, |ctx, _req, _tr| {
            let html_node = self
                .lookup_page_override(page.kind.as_str(), CmsPageKind::Detail)
                .map_or_else(
                    || {
                        let shell = build_shell_options(csrf_token, csrf_field_name, ctx, None);
                        managed_resource_detail_page(ctx, page, &shell, layout.as_ref())
                    },
                    |override_body| {
                        apply_optional_layout(
                            &page.title,
                            page.seo_view.clone(),
                            override_body,
                            layout.as_ref(),
                        )
                    },
                );
            render_html_to_string(&html_node).map_err(|_| MandrillStatus::ProtocolError)
        })?
    }

    /// Render a canonical `effect_cms::resourcepages` form page (or registered `SharedHtml` override
    /// + optional outer layout) through `effect_html` into UTF-8 HTML — with real `LocalizedTabs`,
    /// `MediaAttachmentManager`, `media_modal_roots`, and `relation_control` wired into `shell`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidConfig`] on missing typed editor/textarea rows or
    /// [`MandrillStatus::ProtocolError`] on HTML render failure.
    pub(crate) fn render_form_page(
        &self,
        page: &ResourceFormPageVM,
        locale: &str,
        csrf_token: &str,
        csrf_field_name: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let layout = self.current_layout();
        self.with_render_context(locale, |ctx, req, tr| {
            let html_node = if let Some(override_body) =
                self.lookup_page_override(page.kind.as_str(), CmsPageKind::Form)
            {
                apply_optional_layout(&page.title, SEOView::none(), override_body, layout.as_ref())
            } else {
                let shell = build_shell_options(
                    csrf_token,
                    csrf_field_name,
                    ctx,
                    Some((req, tr)),
                );
                managed_resource_form_page(ctx, page, &shell, layout.as_ref())
                    .map_err(|_| MandrillStatus::InvalidConfig)?
            };
            render_html_to_string(&html_node).map_err(|_| MandrillStatus::ProtocolError)
        })?
    }

    /// Render a canonical `effect_cms::resourcepages` dashboard page (or registered `SharedHtml`
    /// override + optional outer layout) through `effect_html` into UTF-8 HTML.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::ProtocolError`] if HTML rendering fails.
    pub(crate) fn render_dashboard_page(
        &self,
        page: &ResourceDashboardPageVM,
        locale: &str,
        csrf_token: &str,
        csrf_field_name: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let layout = self.current_layout();
        self.with_render_context(locale, |ctx, _req, _tr| {
            let html_node = self
                .lookup_page_override(page.kind.as_str(), CmsPageKind::Dashboard)
                .map_or_else(
                    || {
                        let shell = build_shell_options(csrf_token, csrf_field_name, ctx, None);
                        managed_resource_dashboard_page(ctx, page, &shell, layout.as_ref())
                    },
                    |override_body| {
                        apply_optional_layout(
                            &page.title,
                            SEOView::none(),
                            override_body,
                            layout.as_ref(),
                        )
                    },
                );
            render_html_to_string(&html_node).map_err(|_| MandrillStatus::ProtocolError)
        })?
    }

    /// Convenience canonical page renderer for a registered resource kind using registered schemas.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] if `resource_kind` is unregistered.
    pub(crate) fn render_registered_canonical_page(
        &self,
        resource_kind: &str,
        page_kind: CmsPageKind,
        title: &str,
        csrf_token: &str,
        csrf_field_name: &str,
    ) -> Result<String, MandrillStatus> {
        let spec = self.get_resource(resource_kind)?;
        let resolved_title = if title.trim().is_empty() {
            spec.plural_label.clone()
        } else {
            title.trim().to_owned()
        };
        let kind = ResourceKind::new(spec.kind);
        match page_kind {
            CmsPageKind::List => {
                let page = ResourceListPageVM {
                    kind,
                    title: resolved_title,
                    manage_view: true,
                    ..ResourceListPageVM::default()
                };
                self.render_list_page(&page, "", csrf_token, csrf_field_name)
            }
            CmsPageKind::Detail => {
                let page = ResourceDetailPageVM {
                    kind,
                    title: resolved_title,
                    manage_view: true,
                    ..ResourceDetailPageVM::default()
                };
                self.render_detail_page(&page, "", csrf_token, csrf_field_name)
            }
            CmsPageKind::Form => {
                let sections = self
                    .form_sections
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .get(kind.as_str())
                    .cloned()
                    .unwrap_or_default();
                let page = ResourceFormPageVM {
                    kind,
                    title: resolved_title,
                    sections,
                    ..ResourceFormPageVM::default()
                };
                self.render_form_page(&page, "", csrf_token, csrf_field_name)
            }
            CmsPageKind::Dashboard => {
                let page = ResourceDashboardPageVM {
                    kind,
                    title: resolved_title,
                    ..ResourceDashboardPageVM::default()
                };
                self.render_dashboard_page(&page, "", csrf_token, csrf_field_name)
            }
        }
    }

    /// Render a populated Tier-1/Tier-2 list page from a structured JSON data payload (including
    /// real consumer items, pagination, filters, search query, `featured` vs `results` layout
    /// splitting, `manage_view`, and `csrf_token`).
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] or [`MandrillStatus::InvalidArg`] on bad input.
    pub(crate) fn render_list_page_with_data(
        &self,
        resource_kind: &str,
        payload_json: &str,
    ) -> Result<String, MandrillStatus> {
        let spec = self.get_resource(resource_kind)?;
        let def = self.get_definition(resource_kind)?;
        let root: Value =
            serde_json::from_str(payload_json).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some(obj) = root.as_object() else {
            return Err(MandrillStatus::InvalidArg);
        };

        let locale = get_str(obj, "locale");
        let base_path = {
            let bp = get_str(obj, "base_path");
            if bp.is_empty() {
                String::from("/admin/cms")
            } else {
                bp.trim_end_matches('/').to_owned()
            }
        };
        let resource_base = format!("{base_path}/{}", spec.kind);
        let manage_view = obj
            .get("manage_view")
            .and_then(Value::as_bool)
            .unwrap_or(true);
        let can_create = obj
            .get("can_create")
            .and_then(Value::as_bool)
            .unwrap_or(manage_view);
        let title = {
            let t = get_str(obj, "title");
            if t.is_empty() {
                self.translate_key_value(&locale, &def.display.list_title_key)
            } else {
                t
            }
        };
        let subtitle = {
            let st = get_str(obj, "subtitle");
            if st.is_empty() && !def.display.list_subtitle_key.is_empty() {
                self.translate_key_value(&locale, &def.display.list_subtitle_key)
            } else {
                st
            }
        };
        let csrf_token = get_str(obj, "csrf_token");
        let csrf_field_name = {
            let f = get_str(obj, "csrf_field_name");
            if f.is_empty() { String::from("_csrf") } else { f }
        };
        let search = get_str(obj, "search");
        let page_num = obj.get("page").and_then(Value::as_i64).unwrap_or(1).max(1);
        let page_size = obj
            .get("page_size")
            .and_then(Value::as_i64)
            .unwrap_or_else(|| i64::from(spec.default_page_size))
            .max(1);

        let raw_items = obj
            .get("items")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let total_items = obj
            .get("total_count")
            .and_then(Value::as_i64)
            .unwrap_or_else(|| i64::try_from(raw_items.len()).unwrap_or(0));
        let total_pages = if total_items <= 0 {
            0
        } else {
            (total_items + page_size - 1) / page_size
        };

        let items: Vec<ResourceListItemVM> = raw_items
            .iter()
            .filter_map(Value::as_object)
            .map(|row| {
                let id = get_str(row, "id");
                let slug = get_str(row, "slug");
                let row_key = if !id.is_empty() { id.clone() } else { slug.clone() };
                let detail_href = {
                    let h = get_str(row, "detail_href");
                    if h.is_empty() {
                        format!("{resource_base}/{row_key}")
                    } else {
                        h
                    }
                };
                let edit_href = {
                    let h = get_str(row, "edit_href");
                    if h.is_empty() {
                        format!("{resource_base}/{row_key}/edit")
                    } else {
                        h
                    }
                };
                let delete_href = format!("{resource_base}/{row_key}/delete");
                let mut meta_list = Vec::new();
                let updated_at = get_str(row, "updated_at");
                if !updated_at.is_empty() {
                    meta_list.push(ResourceMetaVM {
                        component: None,
                        label: String::from("Updated"),
                        value: updated_at,
                        href: String::new(),
                    });
                }
                if let Some(meta_arr) = row.get("meta").and_then(Value::as_array) {
                    for m in meta_arr.iter().filter_map(Value::as_object) {
                        meta_list.push(ResourceMetaVM {
                            component: None,
                            label: get_str(m, "label"),
                            value: get_str(m, "value"),
                            href: get_str(m, "href"),
                        });
                    }
                }
                let actions = if manage_view {
                    Some(SharedList::new(vec![
                        ResourceItemActionVM {
                            kind: ResourceItemActionKind::new(RESOURCE_ITEM_ACTION_KIND_EDIT),
                            label: self.translate_key_value(&locale, "common.edit"),
                            href: edit_href,
                            confirm_message: String::new(),
                        },
                        ResourceItemActionVM {
                            kind: ResourceItemActionKind::new(RESOURCE_ITEM_ACTION_KIND_DELETE),
                            label: self.translate_key_value(&locale, "common.delete"),
                            href: delete_href,
                            confirm_message: format!("Delete {}?", get_str(row, "title")),
                        },
                    ]))
                } else {
                    None
                };
                ResourceListItemVM {
                    key: row_key,
                    title: InputBytes::from(get_str(row, "title")),
                    summary: InputBytes::from(get_str(row, "summary")),
                    detail_href,
                    external_href: get_str(row, "external_href"),
                    status: get_str(row, "status"),
                    image_url: InputBytes::from(get_str(row, "image_url")),
                    meta: (!meta_list.is_empty()).then(|| SharedList::new(meta_list)),
                    actions,
                    action_label: String::new(),
                    action_href: String::new(),
                    children: None,
                }
            })
            .collect();

        let sections = if def.list.layout.as_str() == RESOURCE_LIST_LAYOUT_FEATURED {
            resource_split_list_sections(
                &items,
                Some(FeaturedSectionSplit {
                    featured_count: NonZeroUsize::new(1).ok_or(MandrillStatus::InternalDefect)?,
                    secondary_count: 2,
                }),
            )
        } else {
            vec![ResourceListSectionVM {
                key: ResourceSectionKey::new(RESOURCE_SECTION_KEY_RESULTS),
                title: String::new(),
                description: String::new(),
                items,
            }]
        };

        let mut active_filters: HashMap<String, String> = HashMap::new();
        if let Some(fobj) = obj.get("active_filters").and_then(Value::as_object) {
            for (k, v) in fobj {
                if let Some(s) = v.as_str()
                    && !s.trim().is_empty()
                {
                    active_filters.insert(k.clone(), s.trim().to_owned());
                }
            }
        }
        let mut filter_options = Vec::new();
        let mut active_chips = Vec::new();
        for fdef in def.filters.to_vec() {
            let active_val = active_filters.get(fdef.key.as_str());
            for opt in fdef.options.to_vec() {
                let is_active = active_val.is_some_and(|v| v == opt.value.as_str());
                let href = if is_active {
                    resource_base.clone()
                } else {
                    format!("{resource_base}?{}={}", fdef.param, opt.value.as_str())
                };
                let label = if opt.label_key.is_empty() {
                    opt.value.as_str().to_owned()
                } else {
                    self.translate_key_value(&locale, &opt.label_key)
                };
                filter_options.push(ResourceFilterOptionVM {
                    key: fdef.key.clone(),
                    value: opt.value.as_str().to_owned(),
                    active: is_active,
                    href: href.clone(),
                    label: label.clone(),
                });
                if is_active {
                    active_chips.push(ResourceFilterChipVM {
                        key: fdef.key.clone(),
                        value: InputBytes::from(opt.value.as_str()),
                        label: label.clone(),
                        href: href.clone(),
                        remove_href: resource_base.clone(),
                        active: true,
                        aria_label: format!("Remove filter {label}"),
                    });
                }
            }
        }

        let links: Vec<ListPageLinkVM> = (1..=total_pages)
            .map(|p| ListPageLinkVM {
                page: p,
                href: format!("{resource_base}?page={p}"),
                current: p == page_num,
            })
            .collect();
        let pagination = ListPaginationVM {
            page: page_num,
            page_size,
            total_items,
            total_pages,
            has_prev: page_num > 1,
            has_next: page_num < total_pages,
            prev_href: if page_num > 1 {
                format!("{resource_base}?page={}", page_num - 1)
            } else {
                String::new()
            },
            next_href: if page_num < total_pages {
                format!("{resource_base}?page={}", page_num + 1)
            } else {
                String::new()
            },
            links: (!links.is_empty()).then(|| SharedList::new(links)),
        };

        let page_vm = ResourceListPageVM {
            kind: ResourceKind::new(spec.kind.clone()),
            mode: ResourceViewMode::new(if manage_view { "manage" } else { "public" }),
            title: title.clone(),
            subtitle: subtitle.clone(),
            breadcrumb: ManagementBreadcrumbVM {
                dashboard_route: base_path,
                dashboard_label: self.translate_key_value(&locale, "common.dashboard"),
                current_label: title,
                current_subtitle: subtitle,
            },
            new_href: if can_create {
                format!("{resource_base}/new")
            } else {
                String::new()
            },
            is_logged_in: manage_view,
            can_create,
            manage_view,
            filters: filter_options.clone(),
            active_filter_chips: active_chips,
            toolbar: ListToolbarVM {
                action: resource_base,
                search_key: ResourceFieldKey::new("search"),
                search_value: InputBytes::from(search),
                sort_key: ResourceFieldKey::new("sort"),
                sort_value: InputBytes::from(get_str(obj, "sort")),
            },
            filter_state: ListFiltersVM {
                options: filter_options,
            },
            pagination,
            sections,
            ..ResourceListPageVM::default()
        };
        self.render_list_page(&page_vm, &locale, &csrf_token, &csrf_field_name)
    }

    /// Render a populated Tier-1/Tier-2 detail page from a structured JSON data payload.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] or [`MandrillStatus::InvalidArg`] on bad input.
    pub(crate) fn render_detail_page_with_data(
        &self,
        resource_kind: &str,
        payload_json: &str,
    ) -> Result<String, MandrillStatus> {
        let spec = self.get_resource(resource_kind)?;
        let def = self.get_definition(resource_kind)?;
        let root: Value =
            serde_json::from_str(payload_json).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some(obj) = root.as_object() else {
            return Err(MandrillStatus::InvalidArg);
        };

        let locale = get_str(obj, "locale");
        let base_path = {
            let bp = get_str(obj, "base_path");
            if bp.is_empty() {
                String::from("/admin/cms")
            } else {
                bp.trim_end_matches('/').to_owned()
            }
        };
        let resource_base = format!("{base_path}/{}", spec.kind);
        let id = get_str(obj, "id");
        let title = {
            let t = get_str(obj, "title");
            if t.is_empty() { spec.singular_label.clone() } else { t }
        };
        let manage_view = obj
            .get("manage_view")
            .and_then(Value::as_bool)
            .unwrap_or(true);
        let can_edit = obj
            .get("can_edit")
            .and_then(Value::as_bool)
            .unwrap_or(manage_view);
        let csrf_token = get_str(obj, "csrf_token");
        let csrf_field_name = {
            let f = get_str(obj, "csrf_field_name");
            if f.is_empty() { String::from("_csrf") } else { f }
        };

        let mut field_lookup: HashMap<String, (String, String)> = HashMap::new();
        let mut ordered_fields: Vec<ResourceFieldVM> = Vec::new();
        if let Some(farr) = obj.get("fields").and_then(Value::as_array) {
            for fv in farr.iter().filter_map(Value::as_object) {
                let k = get_str(fv, "key");
                let lbl = get_str(fv, "label");
                let val = get_str(fv, "value");
                field_lookup.insert(k.clone(), (lbl.clone(), val.clone()));
                ordered_fields.push(ResourceFieldVM {
                    key: ResourceFieldKey::new(k.clone()),
                    kind: ResourceFieldKind::new("text"),
                    name: k,
                    label: lbl,
                    value: InputBytes::from(val.clone()),
                    display_value: val,
                    ..ResourceFieldVM::default()
                });
            }
        }

        let mut sections: Vec<ResourceDetailSectionVM> = Vec::new();
        if !def.detail.sections.is_empty() {
            for sec_def in def.detail.sections.to_vec() {
                let mut sec_fields = Vec::new();
                for fd in sec_def.fields.to_vec() {
                    if let Some((lbl, val)) = field_lookup.get(fd.key.as_str()) {
                        let resolved_label = if !fd.label_key.is_empty() {
                            self.translate_key_value(&locale, &fd.label_key)
                        } else {
                            lbl.clone()
                        };
                        sec_fields.push(ResourceFieldVM {
                            key: fd.key.clone(),
                            kind: ResourceFieldKind::new("text"),
                            name: fd.name.clone(),
                            label: resolved_label,
                            value: InputBytes::from(val.clone()),
                            display_value: val.clone(),
                            ..ResourceFieldVM::default()
                        });
                    }
                }
                sections.push(ResourceDetailSectionVM {
                    key: sec_def.key.clone(),
                    title: self.translate_key_value(&locale, &sec_def.title_key),
                    description: self.translate_key_value(&locale, &sec_def.description_key),
                    body: String::new(),
                    body_is_html: false,
                    fields: sec_fields,
                    items: Vec::new(),
                });
            }
        } else if !ordered_fields.is_empty() {
            sections.push(ResourceDetailSectionVM {
                key: ResourceSectionKey::new("details"),
                title: self.translate_key_value(&locale, &def.display.detail_title_key),
                description: String::new(),
                body: String::new(),
                body_is_html: false,
                fields: ordered_fields,
                items: Vec::new(),
            });
        }

        let body_html = get_str(obj, "body_html");
        if !body_html.is_empty() {
            sections.push(ResourceDetailSectionVM {
                key: ResourceSectionKey::new("content"),
                title: String::from("Content"),
                description: String::new(),
                body: cms_sanitize_html(&body_html),
                body_is_html: true,
                fields: Vec::new(),
                items: Vec::new(),
            });
        }

        let page_vm = ResourceDetailPageVM {
            kind: ResourceKind::new(spec.kind.clone()),
            mode: ResourceViewMode::new(if manage_view { "manage" } else { "public" }),
            title: title.clone(),
            breadcrumb: ManagementBreadcrumbVM {
                dashboard_route: base_path,
                dashboard_label: self.translate_key_value(&locale, "common.dashboard"),
                current_label: title.clone(),
                current_subtitle: spec.plural_label,
            },
            back_href: resource_base.clone(),
            edit_href: if can_edit && !id.is_empty() {
                format!("{resource_base}/{id}/edit")
            } else {
                String::new()
            },
            delete_action: if can_edit && !id.is_empty() {
                format!("{resource_base}/{id}/delete")
            } else {
                String::new()
            },
            delete_confirm: format!("Delete {title}?"),
            can_edit,
            is_logged_in: manage_view,
            manage_view,
            sections,
            ..ResourceDetailPageVM::default()
        };
        self.render_detail_page(&page_vm, &locale, &csrf_token, &csrf_field_name)
    }

    /// Render a populated Tier-1/Tier-2 form page with live values, validation issues,
    /// mode-filtered submit actions, `LocalizedTabs` (`:widget :localized`),
    /// `MediaAttachmentManager` (`:widget :media`), `relation_control` (declared relations),
    /// and automatic two-column media workbench when `kind == "media"`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`], [`MandrillStatus::InvalidArg`], or
    /// [`MandrillStatus::InvalidConfig`] on invalid payload or missing editor/rows.
    pub(crate) fn render_form_page_with_state(
        &self,
        resource_kind: &str,
        payload_json: &str,
    ) -> Result<String, MandrillStatus> {
        let spec = self.get_resource(resource_kind)?;
        let def = self.get_definition(resource_kind)?;
        let root: Value =
            serde_json::from_str(payload_json).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some(obj) = root.as_object() else {
            return Err(MandrillStatus::InvalidArg);
        };

        let locale = get_str(obj, "locale");
        let mode_str = {
            let m = get_str(obj, "mode");
            if m.is_empty() { String::from("new") } else { m }
        };
        let mode = ResourceViewMode::new(mode_str.clone());
        let base_path = {
            let bp = get_str(obj, "base_path");
            if bp.is_empty() {
                String::from("/admin/cms")
            } else {
                bp.trim_end_matches('/').to_owned()
            }
        };
        let resource_base = format!("{base_path}/{}", spec.kind);
        let record_id = get_str(obj, "record_id");
        let action_href = {
            let a = get_str(obj, "action_href");
            if !a.is_empty() {
                a
            } else if mode_str == "edit" && !record_id.is_empty() {
                format!("{resource_base}/{record_id}")
            } else {
                resource_base.clone()
            }
        };
        let cancel_href = {
            let c = get_str(obj, "cancel_href");
            if c.is_empty() { resource_base.clone() } else { c }
        };
        let title = {
            let t = get_str(obj, "title");
            if !t.is_empty() {
                t
            } else if mode_str == "edit" {
                self.translate_key_value(&locale, &def.display.edit_title_key)
            } else {
                self.translate_key_value(&locale, &def.display.new_title_key)
            }
        };
        let csrf_token = get_str(obj, "csrf_token");
        let csrf_field_name = {
            let f = get_str(obj, "csrf_field_name");
            if f.is_empty() { String::from("_csrf") } else { f }
        };

        let mut sections = self
            .form_sections
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&spec.kind)
            .cloned()
            .unwrap_or_default();

        // Bind submitted / loaded field values
        let values_map = obj.get("values").and_then(Value::as_object);
        let secondary_map = obj.get("secondary_values").and_then(Value::as_object);
        let localized_map = obj.get("localized_values").and_then(Value::as_object);
        let attachments_map = obj.get("attachments").and_then(Value::as_object);
        let relations_map = obj.get("relations").and_then(Value::as_object);
        let locales_list: Vec<String> = obj
            .get("locales")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(Value::as_str)
                    .map(|s| s.trim().to_owned())
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .unwrap_or_else(|| {
                if locale.is_empty() {
                    vec![String::from("en-US")]
                } else {
                    vec![locale.clone()]
                }
            });
        let authoring_stream_url = get_str(obj, "authoring_stream_url");

        for section in &mut sections {
            for field in &mut section.fields {
                if let Some(vmap) = values_map
                    && let Some(raw_val) = vmap
                        .get(&field.name)
                        .or_else(|| vmap.get(field.key.as_str()))
                        .and_then(Value::as_str)
                {
                    field.value = InputBytes::from(raw_val);
                    for opt in &mut field.options {
                        opt.selected = opt.value == raw_val;
                    }
                }
                if let Some(smap) = secondary_map
                    && !field.secondary_name.is_empty()
                    && let Some(raw_sval) = smap.get(&field.secondary_name).and_then(Value::as_str)
                {
                    field.secondary_value = raw_sval.trim().to_owned();
                }

                // Wire real LocalizedTabsProps for `:widget :localized`
                if field.kind.as_str() == RESOURCE_FIELD_KIND_LOCALIZED {
                    field.localized_tabs = Some(Arc::new(build_localized_tabs_props(
                        field,
                        &locales_list,
                        localized_map,
                        &authoring_stream_url,
                    )?));
                }

                // Wire real MediaAttachmentManagerProps for `:widget :media`
                if field.kind.as_str() == RESOURCE_FIELD_KIND_MEDIA {
                    field.media_manager = Some(Arc::new(build_media_manager_props(
                        &spec.kind,
                        &record_id,
                        &resource_base,
                        field,
                        attachments_map,
                    )));
                }

                // Wire real RelationFormState via `prepare_relation_form` when field matches a relation
                if let Some(rmap) = relations_map
                    && let Some(rel_payload) = rmap
                        .get(field.key.as_str())
                        .or_else(|| rmap.get(&field.name))
                        .and_then(Value::as_object)
                    && let Ok(desc) = self.get_relation_descriptor(&spec.kind, field.key.as_str())
                    && let Ok(rel_state) =
                        self.build_relation_form_state(&spec.kind, field, &desc, rel_payload)
                {
                    field.relation = rel_state;
                }
            }
        }

        // Attach validation issues via `effect_cms::forms::attach_validation_issues_to_form_sections`
        let issues: Vec<ValidationIssueVM> = obj
            .get("issues")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(Value::as_object)
                    .map(|iv| {
                        let fld = get_str(iv, "field");
                        ValidationIssueVM {
                            code: get_str(iv, "code"),
                            path: {
                                let p = get_str(iv, "path");
                                if p.is_empty() { fld.clone() } else { p }
                            },
                            field: fld.clone(),
                            field_id: get_str(iv, "field_id"),
                            field_key: {
                                let fk = get_str(iv, "field_key");
                                if fk.is_empty() { fld.clone() } else { fk }
                            },
                            field_name: {
                                let fnm = get_str(iv, "field_name");
                                if fnm.is_empty() { fld } else { fnm }
                            },
                            message: get_str(iv, "message"),
                        }
                    })
                    .collect()
            })
            .unwrap_or_default();
        if !issues.is_empty() {
            sections = attach_validation_issues_to_form_sections(sections, &issues);
        }

        // Resolve mode-filtered submit actions via `effect_cms::forms::filter_submit_actions`
        let declared_actions: Vec<SubmitActionVM> = if def.actions.is_empty() {
            vec![
                SubmitActionVM {
                    action: ResourceAction::new("create"),
                    label: self.translate_key_value(&locale, "common.create"),
                },
                SubmitActionVM {
                    action: ResourceAction::new("update"),
                    label: self.translate_key_value(&locale, "common.update"),
                },
            ]
        } else {
            def.actions
                .to_vec()
                .into_iter()
                .map(|a| {
                    let lbl = self.translate_key_value(&locale, &format!("common.{}", a.as_str()));
                    SubmitActionVM {
                        action: a,
                        label: lbl,
                    }
                })
                .collect()
        };
        let filtered_actions = filter_submit_actions(declared_actions, &mode);

        let status = if issues.is_empty() {
            FormStatusVM {
                message: get_str(obj, "status_message"),
                ..FormStatusVM::default()
            }
        } else {
            FormStatusVM {
                code: ValidationCode::new(CODE_INVALID_REQUEST),
                message: {
                    let m = get_str(obj, "status_message");
                    if m.is_empty() {
                        String::from("Please fix the highlighted validation errors.")
                    } else {
                        m
                    }
                },
                issues,
                submit_disabled: false,
                requires_rehydrate: true,
            }
        };

        let page_vm = ResourceFormPageVM {
            kind: ResourceKind::new(spec.kind.clone()),
            mode,
            title: title.clone(),
            breadcrumb: ManagementBreadcrumbVM {
                dashboard_route: base_path,
                dashboard_label: self.translate_key_value(&locale, "common.dashboard"),
                current_label: title,
                current_subtitle: spec.plural_label,
            },
            form_id: InputBytes::from(format!("cms-form-{}", spec.kind)),
            action_href,
            cancel_href,
            actions: filtered_actions,
            widgets: def.widgets.to_vec(),
            status,
            sections,
            ..ResourceFormPageVM::default()
        };

        self.render_form_page(&page_vm, &locale, &csrf_token, &csrf_field_name)
    }

    /// Render a populated Tier-1/Tier-2 dashboard page from a structured JSON data payload.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on malformed JSON.
    pub(crate) fn render_dashboard_page_with_data(
        &self,
        resource_kind: &str,
        payload_json: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let root: Value =
            serde_json::from_str(payload_json).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some(obj) = root.as_object() else {
            return Err(MandrillStatus::InvalidArg);
        };

        let locale = get_str(obj, "locale");
        let kind_trimmed = resource_kind.trim();
        let title = {
            let t = get_str(obj, "title");
            if !t.is_empty() {
                t
            } else if let Ok(spec) = self.get_resource(kind_trimmed) {
                spec.plural_label
            } else {
                String::from("CMS Dashboard")
            }
        };
        let subtitle = get_str(obj, "subtitle");
        let base_path = {
            let bp = get_str(obj, "base_path");
            if bp.is_empty() { String::from("/admin/cms") } else { bp }
        };
        let csrf_token = get_str(obj, "csrf_token");
        let csrf_field_name = {
            let f = get_str(obj, "csrf_field_name");
            if f.is_empty() { String::from("_csrf") } else { f }
        };

        let actions: Vec<ActionVM> = obj
            .get("actions")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(Value::as_object)
                    .map(|a| ActionVM {
                        label: get_str(a, "label"),
                        href: get_str(a, "href"),
                        icon: get_str(a, "icon"),
                        location: DashboardActionLocation::new(get_str(a, "location")),
                    })
                    .collect()
            })
            .unwrap_or_default();

        let sections: Vec<ResourceDashboardSectionVM> = obj
            .get("sections")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(Value::as_object)
                    .map(|s| {
                        let metrics: Vec<ResourceDashboardMetricVM> = s
                            .get("metrics")
                            .and_then(Value::as_array)
                            .map(|marr| {
                                marr.iter()
                                    .filter_map(Value::as_object)
                                    .map(|m| ResourceDashboardMetricVM {
                                        key: get_str(m, "key"),
                                        label: get_str(m, "label"),
                                        value: get_str(m, "value"),
                                        description: get_str(m, "description"),
                                    })
                                    .collect()
                            })
                            .unwrap_or_default();
                        let sec_actions: Vec<ActionVM> = s
                            .get("actions")
                            .and_then(Value::as_array)
                            .map(|aarr| {
                                aarr.iter()
                                    .filter_map(Value::as_object)
                                    .map(|a| ActionVM {
                                        label: get_str(a, "label"),
                                        href: get_str(a, "href"),
                                        icon: get_str(a, "icon"),
                                        location: DashboardActionLocation::new(get_str(a, "location")),
                                    })
                                    .collect()
                            })
                            .unwrap_or_default();
                        let items: Vec<ResourceListItemVM> = s
                            .get("items")
                            .and_then(Value::as_array)
                            .map(|iarr| {
                                iarr.iter()
                                    .filter_map(Value::as_object)
                                    .map(|row| ResourceListItemVM {
                                        key: get_str(row, "id"),
                                        title: InputBytes::from(get_str(row, "title")),
                                        summary: InputBytes::from(get_str(row, "summary")),
                                        detail_href: get_str(row, "detail_href"),
                                        status: get_str(row, "status"),
                                        ..ResourceListItemVM::default()
                                    })
                                    .collect()
                            })
                            .unwrap_or_default();
                        ResourceDashboardSectionVM {
                            key: ResourceSectionKey::new(get_str(s, "key")),
                            title: get_str(s, "title"),
                            description: get_str(s, "description"),
                            metrics: (!metrics.is_empty()).then(|| SharedList::new(metrics)),
                            pagination: ListPaginationVM::default(),
                            items: (!items.is_empty()).then(|| SharedList::new(items)),
                            actions: (!sec_actions.is_empty()).then(|| SharedList::new(sec_actions)),
                        }
                    })
                    .collect()
            })
            .unwrap_or_default();

        let search_action = get_str(obj, "search_action");
        let search = new_dashboard_search_vm(&DashboardSearchOptions {
            enabled: true,
            action: if search_action.is_empty() {
                base_path.clone()
            } else {
                search_action
            },
            value: InputBytes::from(get_str(obj, "search_query")),
            name: String::from("q"),
            placeholder: self.translate_key_value(&locale, "common.search"),
            aria_label: self.translate_key_value(&locale, "common.search"),
            shortcut_label: String::from("/"),
            ..DashboardSearchOptions::default()
        });

        let page_vm = ResourceDashboardPageVM {
            kind: ResourceKind::new(if kind_trimmed.is_empty() {
                "dashboard"
            } else {
                kind_trimmed
            }),
            mode: ResourceViewMode::new("dashboard"),
            title: title.clone(),
            subtitle: subtitle.clone(),
            breadcrumb: ManagementBreadcrumbVM {
                dashboard_route: base_path,
                dashboard_label: self.translate_key_value(&locale, "common.dashboard"),
                current_label: title,
                current_subtitle: subtitle,
            },
            actions: (!actions.is_empty()).then(|| SharedList::new(actions)),
            search,
            sections: (!sections.is_empty()).then(|| SharedList::new(sections)),
            ..ResourceDashboardPageVM::default()
        };
        self.render_dashboard_page(&page_vm, &locale, &csrf_token, &csrf_field_name)
    }

    /// Render a Datastar v1 SSE live search/pagination replacement payload (`datastar-patch-elements`
    /// + `datastar-patch-signals`) using `effect_cms::resourcepages::search_sse` URL rules.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] if `selector` is blank.
    pub(crate) fn render_search_sse(
        &self,
        selector: &str,
        fragment_html: &str,
        url_signal: &str,
        next_url: &str,
        replace_mode: bool,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let sel = selector.trim();
        if sel.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let target_url = if replace_mode {
            resource_search_sse_url(next_url)
        } else {
            resource_append_sse_url(next_url)
        };
        let mode = if replace_mode { "inner" } else { "append" };
        let mut out = String::new();
        out.push_str("event: datastar-patch-elements\n");
        out.push_str("data: selector ");
        out.push_str(sel);
        out.push('\n');
        out.push_str("data: mode ");
        out.push_str(mode);
        out.push('\n');
        for line in fragment_html.lines() {
            out.push_str("data: elements ");
            out.push_str(line);
            out.push('\n');
        }
        out.push('\n');
        if !url_signal.trim().is_empty() {
            let sig_json = serde_json::json!({ url_signal.trim(): target_url }).to_string();
            out.push_str("event: datastar-patch-signals\n");
            out.push_str("data: signals ");
            out.push_str(&sig_json);
            out.push_str("\n\n");
        }
        Ok(out)
    }
}

/// Build `ResourcePageShellOptions` with CSRF binding, canonical submit actions, AND real
/// `LocalizedTabs`, `MediaAttachmentManager`, and `media_modal_roots` renderers.
fn build_shell_options<'a>(
    csrf_token: &str,
    csrf_field_name: &str,
    ctx: effect_cms::resourcepages::ResourceRenderContext<'a>,
    req_tr: Option<(&'a effect_server::Request, &'a effect_cms::localization::TranslateKeyFunc<effect_server::Request>)>,
) -> ResourcePageShellOptions<'a> {
    let localized_tabs_renderer = req_tr.map(|(req, tr)| {
        Arc::new(move |props: &LocalizedTabsProps| localized_tabs(req, Some(tr), props))
            as effect_cms::resourcepages::LocalizedTabsRenderer<'a>
    });
    let media_manager_renderer: effect_cms::resourcepages::MediaAttachmentManagerRenderer<'a> =
        Arc::new(move |props: &MediaAttachmentManagerProps| media_attachment_manager(ctx, props));

    ResourcePageShellOptions {
        csrf_token: csrf_token.to_owned(),
        csrf_field_name: csrf_field_name.to_owned(),
        form_submit_actions: Some(Arc::new(management_form_submit_actions)),
        media_modal_roots: Some(Arc::new(media_modal_roots)),
        form_render_options: ResourceFormRenderOptions {
            localized_tabs: localized_tabs_renderer,
            media_attachment_manager: Some(media_manager_renderer),
            default_textarea_rows: None,
        },
        ..ResourcePageShellOptions::default()
    }
}

/// Apply optional outer layout around a `SharedHtml` page override.
fn apply_optional_layout(
    title: &str,
    seo: SEOView,
    body: SharedHtml,
    layout: Option<&ResourcePageLayoutRenderer>,
) -> SharedHtml {
    let props = ResourcePageLayoutProps {
        request: None,
        title: title.to_owned(),
        seo,
    };
    layout
        .and_then(|render| render(&props, body.clone()))
        .unwrap_or(body)
}

/// Build live `LocalizedTabsProps` for a `:widget :localized` field (including per-locale textareas,
/// `markdown`/`org`/`edn` format selector, and Datastar authoring signals when `stream_url` is set).
fn build_localized_tabs_props(
    field: &ResourceFieldVM,
    locales: &[String],
    localized_map: Option<&serde_json::Map<String, Value>>,
    authoring_stream_url: &str,
) -> Result<LocalizedTabsProps, MandrillStatus> {
    let field_entries = localized_map
        .and_then(|m| m.get(field.key.as_str()).or_else(|| m.get(&field.name)))
        .and_then(Value::as_object);
    let default_tab = locales.first().cloned().unwrap_or_else(|| String::from("en-US"));
    let widget_key = format!("localized-{}", field.name);
    let authoring = if authoring_stream_url.trim().is_empty() {
        None
    } else {
        let cancel = Cancellation::try_new().map_err(|_| MandrillStatus::InternalDefect)?;
        let req = Request::from_native(http::Request::new(Body::empty()), cancel)
            .map_err(|_| MandrillStatus::InternalDefect)?;
        Some(Arc::new(new_localized_tabs_authoring_props(
            &req,
            &LocalizedTabsAuthoringOptions {
                scope: field.name.clone(),
                widget_key: widget_key.clone(),
                stream_url: authoring_stream_url.trim().to_owned(),
                checkbox_name: format!("auto_translate_{}", field.name),
                checkbox_checked: false,
                translation_available: true,
                ..LocalizedTabsAuthoringOptions::default()
            },
        )))
    };

    let rows = if field.rows > 0 { field.rows } else { 6 };
    let tabs: Vec<LocalizedTab> = locales
        .iter()
        .enumerate()
        .map(|(idx, lang)| {
            let (val, fmt) = field_entries
                .and_then(|fe| fe.get(lang))
                .map_or_else(
                    || (String::new(), String::from("markdown")),
                    |entry| {
                        if let Some(s) = entry.as_str() {
                            (s.to_owned(), String::from("markdown"))
                        } else if let Some(eo) = entry.as_object() {
                            let f = get_str(eo, "format");
                            (
                                get_str(eo, "value"),
                                if f.is_empty() { String::from("markdown") } else { f },
                            )
                        } else {
                            (String::new(), String::from("markdown"))
                        }
                    },
                );
            let input_name = format!("{}_{}", field.name, lang.replace('-', "_"));
            let input_id = format!("{}-{}", field.input_id, lang);
            let format_name = format!("{}_format_{}", field.name, lang.replace('-', "_"));
            let format_id = format!("{}-format-{}", field.input_id, lang);
            let fmt_select = localized_format_select(&LocalizedFormatSelectProps {
                input: LocalizedFormatSelectVM {
                    lang: lang.clone(),
                    name: format_name,
                    id: format_id,
                    value: InputBytes::from(fmt.clone()),
                    required: false,
                    widget_key: widget_key.clone(),
                    field_key: format!("{}_format", field.key.as_str()),
                },
                options: vec![
                    LocalizedFormatOption {
                        value: String::from("markdown"),
                        label: String::from("Markdown"),
                        disabled: false,
                    },
                    LocalizedFormatOption {
                        value: String::from("org"),
                        label: String::from("Org-mode"),
                        disabled: false,
                    },
                    LocalizedFormatOption {
                        value: String::from("edn"),
                        label: String::from("EDN"),
                        disabled: false,
                    },
                ],
                label: String::from("Format"),
                help_text: String::new(),
            });
            let textarea = localized_text_area_panel(&LocalizedTextAreaPanelVM {
                lang: lang.clone(),
                id: input_id.clone(),
                name: input_name,
                label: format!("{} ({})", field.label, lang),
                value: InputBytes::from(val.clone()),
                placeholder: field.placeholder.clone(),
                rows,
                required: field.required && idx == 0,
                widget_key: widget_key.clone(),
                field_key: field.key.as_str().to_owned(),
            });
            let panel = SharedHtml::from_node(html! {
                div data-cms-part="localized-tab-body" {
                    (fmt_select)
                    (textarea)
                }
            });
            LocalizedTab {
                value: lang.clone(),
                label: lang.clone(),
                required: field.required && idx == 0,
                has_content: !val.trim().is_empty(),
                error: field.error,
                error_message: field.error_message.clone(),
                errors: field.errors.clone(),
                field_key: field.key.as_str().to_owned(),
                field_value: InputBytes::from(val),
                format_value: InputBytes::from(fmt),
                field_id: input_id,
                field_label: format!("{} ({})", field.label, lang),
                panel: Some(panel),
                after_helpers: None,
            }
        })
        .collect();

    Ok(LocalizedTabsProps {
        default_value: default_tab,
        aria_label: field.label.clone(),
        default_badge_text: String::from("Default"),
        authoring,
        tabs,
        ..LocalizedTabsProps::default()
    })
}

/// Build live `MediaAttachmentManagerProps` for a `:widget :media` field.
fn build_media_manager_props(
    resource_kind: &str,
    record_id: &str,
    resource_base: &str,
    field: &ResourceFieldVM,
    attachments_map: Option<&serde_json::Map<String, Value>>,
) -> MediaAttachmentManagerProps {
    let items: Vec<MediaAttachmentFormItem> = attachments_map
        .and_then(|m| m.get(field.key.as_str()).or_else(|| m.get(&field.name)))
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .enumerate()
                .filter_map(|(idx, v)| {
                    v.as_object().map(|o| MediaAttachmentFormItem {
                        key: InputBytes::from(get_str(o, "asset_id")),
                        position: o
                            .get("position")
                            .and_then(Value::as_i64)
                            .unwrap_or_else(|| i64::try_from(idx).unwrap_or(0)),
                        asset_id: InputBytes::from(get_str(o, "asset_id")),
                        kind: {
                            let k = get_str(o, "kind");
                            if k.is_empty() { String::from("image") } else { k }
                        },
                        role: InputBytes::from({
                            let r = get_str(o, "role");
                            if r.is_empty() { String::from("gallery") } else { r }
                        }),
                        status: get_str(o, "status"),
                        title: InputBytes::from(get_str(o, "title")),
                        description: InputBytes::from(get_str(o, "description")),
                        provider: InputBytes::from(get_str(o, "provider")),
                        url: InputBytes::from(get_str(o, "url")),
                        thumbnail_url: InputBytes::from(get_str(o, "thumbnail_url")),
                        resolved_url: InputBytes::from(get_str(o, "url")),
                        resolved_thumbnail: InputBytes::from(get_str(o, "thumbnail_url")),
                        alt: InputBytes::from(get_str(o, "alt")),
                        title_override: InputBytes::from(get_str(o, "title_override")),
                        caption: InputBytes::from(get_str(o, "caption")),
                        alt_override: InputBytes::from(get_str(o, "alt_override")),
                        shortcode: InputBytes::from(get_str(o, "shortcode")),
                        edit_url: get_str(o, "edit_url"),
                    })
                })
                .collect()
        })
        .unwrap_or_default();

    MediaAttachmentManagerProps {
        scope: InputBytes::from(resource_kind),
        owner_content_id: InputBytes::from(record_id),
        mounts: MediaSurfaceMounts {
            section_id: InputBytes::from(format!("media-section-{}", field.name)),
            owner_form_id: InputBytes::from(format!("cms-form-{resource_kind}")),
            picker_root_id: InputBytes::from(format!("media-picker-{}", field.name)),
            create_root_id: InputBytes::from(format!("media-create-{}", field.name)),
            shortcode_root_id: InputBytes::from(format!("media-shortcode-{}", field.name)),
            shortcode_dialog_id: InputBytes::from(format!("media-shortcode-dialog-{}", field.name)),
        },
        picker_url: format!("{resource_base}/media/picker"),
        create_url: format!("{resource_base}/media/inline-create"),
        mutation_url: format!("{resource_base}/media/attachments"),
        attachments: items,
    }
}

impl CmsSubsystemState {
    /// Build validated `RelationFormState` via `effect_cms::queries::RelationLookupService` +
    /// `effect_cms::forms::prepare_relation_form`.
    fn build_relation_form_state(
        &self,
        resource_kind: &str,
        field: &ResourceFieldVM,
        desc: &effect_cms::definitions::ResourceRelationDescriptor,
        rel_obj: &serde_json::Map<String, Value>,
    ) -> Result<effect_cms::forms::RelationFormState, MandrillStatus> {
        let mut records: Vec<RelationLookupRecord> = Vec::new();
        if let Some(opts) = rel_obj.get("options").and_then(Value::as_array) {
            for o in opts.iter().filter_map(Value::as_object) {
                let token = get_str(o, "selection");
                if let Ok(sel) = parse_relation_selection(desc, &token)
                    && let Ok(rec) =
                        new_relation_lookup_record(sel, get_str(o, "label"), get_str(o, "href"))
                {
                    records.push(rec);
                }
            }
        }
        let mut selected_records: Vec<RelationLookupRecord> = Vec::new();
        let mut selected_sels = Vec::new();
        let mut row_drafts: Vec<RelationRowDraft> = Vec::new();
        if let Some(sel_arr) = rel_obj.get("selected").and_then(Value::as_array) {
            for (idx, s) in sel_arr.iter().filter_map(Value::as_object).enumerate() {
                let token = get_str(s, "selection");
                if let Ok(sel) = parse_relation_selection(desc, &token) {
                    let lbl = get_str(s, "label");
                    let href = get_str(s, "href");
                    if let Ok(rec) = new_relation_lookup_record(sel.clone(), lbl, href) {
                        selected_records.push(rec);
                    }
                    selected_sels.push(sel.clone());
                    row_drafts.push(RelationRowDraft {
                        rejected_selections: Vec::new(),
                        key: idx.to_string(),
                        selection: sel,
                        operation: get_str(s, "operation"),
                        values: BTreeMap::new(),
                        actions: Vec::new(),
                    });
                }
            }
        }

        let relation_name = desc
            .definition()
            .map(|d| d.name.clone())
            .unwrap_or_else(|| field.key.as_str().to_owned());
        let total = i64::try_from(records.len()).unwrap_or(0);
        let records_clone = records.clone();
        let selected_clone = selected_records.clone();
        let binding = new_relation_lookup_binding::<String, ()>(
            ResourceKind::new(resource_kind),
            relation_name.clone(),
            Arc::new(|_| effect_sync! { body: || () }),
            Arc::new(move |query| {
                let query = query.clone();
                let page_rows = records_clone.clone();
                let sel_rows = selected_clone.clone();
                effect_try_sync! {
                    body: move || {
                        observe_relation_lookup(
                            &query,
                            page_rows.clone(),
                            sel_rows.clone(),
                            Vec::new(),
                            total,
                            query.revision(),
                        )
                        .map_err(|err| err.message().to_owned())
                    },
                }
            }),
        )
        .map_err(|_| MandrillStatus::InvalidConfig)?;

        let registry: Arc<dyn Registry + Send + Sync> = Arc::new(self.definition_registry()?);
        let service = new_relation_lookup_service(
            registry,
            binding,
            RelationLookupOptions {
                default_page_size: i64::try_from(records.len().max(1)).unwrap_or(1),
                ..RelationLookupOptions::default()
            },
        )
        .map_err(|_| MandrillStatus::InvalidConfig)?;

        let cancel = Cancellation::try_new().map_err(|_| MandrillStatus::InternalDefect)?;
        let req = Request::from_native(http::Request::new(Body::empty()), cancel)
            .map_err(|_| MandrillStatus::InternalDefect)?;
        let lookup_eff = service.lookup(RelationLookupInput {
            request: Some(req),
            source: ResourceKind::new(resource_kind),
            relation: relation_name,
            mode: RelationLookupMode::new(RELATION_LOOKUP_CHOICES),
            selected: selected_sels,
            ..RelationLookupInput::default()
        });
        let lookup_fut = core::pin::pin!(lookup_eff.run(Arc::new(())));
        let waker = core::task::Waker::noop();
        let mut poll_cx = core::task::Context::from_waker(waker);
        let lookup = match core::future::Future::poll(lookup_fut, &mut poll_cx) {
            core::task::Poll::Ready(Exit::Success(outcome)) => outcome,
            _ => return Err(MandrillStatus::InvalidConfig),
        };

        let issues: Vec<RelationFormIssue> = rel_obj
            .get("issues")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(Value::as_object)
                    .map(|i| RelationFormIssue {
                        row: i
                            .get("row")
                            .and_then(Value::as_i64)
                            .map(|n| n.to_string())
                            .unwrap_or_else(|| get_str(i, "row")),
                        field: ResourceFieldKey::new(get_str(i, "field")),
                        message: get_str(i, "message"),
                    })
                    .collect()
            })
            .unwrap_or_default();

        let actions: Vec<RelationFormActionInput> = Vec::new();
        prepare_relation_form(RelationFormInput::<String> {
            rejected_selections: Vec::new(),
            encode_selection: None,
            descriptor: desc.clone(),
            lookup,
            id: field.input_id.clone(),
            name: field.name.clone(),
            labels: RelationFormLabels {
                label: field.label.clone(),
                help: field.help_text.clone(),
                search: String::from("Search"),
                search_action: String::from("Filter"),
                empty: String::from("None selected"),
                unavailable: String::from("Unavailable"),
                required: String::from("Required"),
                choose: String::from("Select..."),
                ..RelationFormLabels::default()
            },
            rows: row_drafts,
            issues,
            actions,
            search_attributes: BTreeMap::new(),
            search_action_attributes: BTreeMap::new(),
            previous_attributes: BTreeMap::new(),
            next_attributes: BTreeMap::new(),
            searchable: rel_obj
                .get("searchable")
                .and_then(Value::as_bool)
                .unwrap_or(true),
            previous_href: String::new(),
            next_href: String::new(),
            previous_label: String::new(),
            next_label: String::new(),
            render_row: None,
        })
        .map_err(|_| MandrillStatus::InvalidConfig)
    }
}

fn get_str(obj: &serde_json::Map<String, Value>, key: &str) -> String {
    obj.get(key)
        .and_then(Value::as_str)
        .map(|s| s.trim().to_owned())
        .unwrap_or_default()
}
