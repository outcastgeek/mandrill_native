//! Resource schema ingestion for `crates/effect_cms::definitions` and `forms`.
//!
//! Maps binary C-ABI [`MandrillCmsFormFieldSpec`] records and structured `contentmgmt2`
//! resource definitions (list layout, detail sections, dashboard sections/actions, filters,
//! actions, localized widgets, management route mode, SEO/sitemap policy, and checked
//! `ResourceRelationDescriptor` definitions) directly onto `crates/effect_cms`.

use crate::abi::{MandrillCmsFormFieldSpec, MandrillStatus};
use crate::cms::CmsSubsystemState;
use crate::html::HtmlEngineState;
use effect_cms::commands::InputBytes;
use effect_cms::definitions::{
    DashboardActionLocation, LocalizedWidgetVM, RESOURCE_FIELD_KIND_COLLECTION,
    RESOURCE_FIELD_KIND_TEXT_AREA, ResourceAction, ResourceDashboardActionDefinition,
    ResourceDashboardActionFilterDefinition, ResourceDashboardDefinition,
    ResourceDashboardSectionDefinition, ResourceDetailDefinition,
    ResourceDetailFieldDefinition, ResourceDetailSectionDefinition, ResourceFieldKey,
    ResourceFieldKind, ResourceFilterDefinition, ResourceFilterKey, ResourceFilterMode,
    ResourceFilterOptionDefinition, ResourceFilterValue, ResourceKind, ResourceListDefinition,
    ResourceListItemDefinition, ResourceListItemMetaDefinition, ResourceListLayout,
    ResourceListSectionDefinition, ResourceManagementRouteMode, ResourceRelationDefinition,
    ResourceRelationDescriptor, ResourceRelationEditorDefinition, ResourceRelationKeyDefinition,
    ResourceRelationTargetDefinition, ResourceRouteSlot, ResourceSectionKey, SEOPageType,
    SharedList, SitemapChangeFrequency, new_resource_relation_descriptor,
    normalize_resource_definition,
};
use effect_cms::forms::{ResourceFieldOptionVM, ResourceFieldVM, ResourceFormSectionVM};
use effect_html::SharedHtml;
use native_interop::BorrowedSlice;
use serde_json::Value;
use std::collections::{BTreeMap, HashMap};
use std::sync::PoisonError;

impl CmsSubsystemState {
    /// Register or replace the declared form sections and per-field widgets for a registered resource.
    pub(crate) fn set_resource_form_schema(
        &self,
        resource_kind: &str,
        sections: Vec<ResourceFormSectionVM>,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let kind = resource_kind.trim();
        if self.get_resource(kind).is_err() {
            return MandrillStatus::NotFound;
        }
        self.form_sections
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(kind.to_owned(), sections);
        MandrillStatus::Ok
    }

    /// Attach or replace a prepared `SharedHtml` custom editor on a registered form field
    /// (typically a `typed_value` field) identified by `(resource_kind, field_key)`.
    pub(crate) fn set_field_typed_editor(
        &self,
        resource_kind: &str,
        field_key: &str,
        editor: SharedHtml,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let kind = resource_kind.trim();
        let target = field_key.trim();
        if kind.is_empty() || target.is_empty() {
            return MandrillStatus::InvalidArg;
        }
        let mut guard = self
            .form_sections
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let Some(sections) = guard.get_mut(kind) else {
            return MandrillStatus::NotFound;
        };
        for section in sections.iter_mut() {
            for field in &mut section.fields {
                if field.key.as_str() == target || field.name == target {
                    field.prepared_editor = Some(editor);
                    return MandrillStatus::Ok;
                }
            }
        }
        MandrillStatus::NotFound
    }

    /// Configure the full `contentmgmt2` [`ResourceDefinition`] (list, detail, dashboard, filters,
    /// actions, widgets, route mode, display keys, SEO, sitemap, and validated relations) from a
    /// structured JSON document encoded by Coalton's typed `JsonWriter`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] if `resource_kind` is unregistered, or
    /// [`MandrillStatus::InvalidArg`]/[`MandrillStatus::InvalidConfig`] on schema or relation
    /// validation failure (returning the exact refusal detail string).
    pub(crate) fn configure_resource_model_json(
        &self,
        resource_kind: &str,
        model_json: &str,
    ) -> Result<Vec<String>, (MandrillStatus, String)> {
        self.check_active()
            .map_err(|st| (st, String::from("CMS subsystem is inactive")))?;
        let kind = resource_kind.trim();
        if self.get_resource(kind).is_err() {
            return Err((
                MandrillStatus::NotFound,
                format!("CMS resource kind `{kind}` is not registered"),
            ));
        }
        let root: Value = serde_json::from_str(model_json).map_err(|e| {
            (
                MandrillStatus::InvalidArg,
                format!("invalid resource model JSON: {e}"),
            )
        })?;
        let Some(obj) = root.as_object() else {
            return Err((
                MandrillStatus::InvalidArg,
                String::from("resource model JSON must be an object"),
            ));
        };

        let mut def = self
            .get_definition(kind)
            .map_err(|st| (st, format!("unknown CMS resource `{kind}`")))?;

        if let Some(mode) = obj.get("management_route_mode").and_then(Value::as_str) {
            def.management_route_mode = ResourceManagementRouteMode::new(mode.trim());
        }

        if let Some(disp) = obj.get("display").and_then(Value::as_object) {
            set_opt_str(disp, "dashboard_title_key", &mut def.display.dashboard_title_key);
            set_opt_str(disp, "dashboard_subtitle_key", &mut def.display.dashboard_subtitle_key);
            set_opt_str(disp, "list_title_key", &mut def.display.list_title_key);
            set_opt_str(disp, "list_subtitle_key", &mut def.display.list_subtitle_key);
            set_opt_str(disp, "new_title_key", &mut def.display.new_title_key);
            set_opt_str(disp, "edit_title_key", &mut def.display.edit_title_key);
            set_opt_str(disp, "detail_title_key", &mut def.display.detail_title_key);
        }

        if let Some(seo) = obj.get("seo").and_then(Value::as_object) {
            if let Some(pt) = seo.get("page_type").and_then(Value::as_str) {
                def.seo.page_type = SEOPageType::new(pt.trim());
            }
            set_opt_str(seo, "list_title_key", &mut def.seo.list_title_key);
            set_opt_str(seo, "list_description_key", &mut def.seo.list_description_key);
            if let Some(v) = seo.get("indexable_list").and_then(Value::as_bool) {
                def.seo.indexable_list = v;
            }
            if let Some(v) = seo.get("indexable_filtered_list").and_then(Value::as_bool) {
                def.seo.indexable_filtered_list = v;
            }
            if let Some(v) = seo.get("indexable_detail").and_then(Value::as_bool) {
                def.seo.indexable_detail = v;
            }
        }

        if let Some(sm) = obj.get("sitemap").and_then(Value::as_object) {
            if let Some(v) = sm.get("enabled").and_then(Value::as_bool) {
                def.sitemap.enabled = v;
            }
            set_opt_str(sm, "route_name", &mut def.sitemap.route_name);
            if let Some(cf) = sm.get("change_frequency").and_then(Value::as_str) {
                def.sitemap.change_frequency = SitemapChangeFrequency::new(cf.trim());
            }
            if let Some(prio) = sm.get("priority").and_then(Value::as_f64) {
                if !prio.is_finite() || !(0.0..=1.0).contains(&prio) {
                    return Err((
                        MandrillStatus::InvalidConfig,
                        String::from("sitemap priority must be within 0.0..=1.0"),
                    ));
                }
                def.sitemap.priority = prio;
            }
        }

        if let Some(actions) = obj.get("actions").and_then(Value::as_array) {
            let parsed: Vec<ResourceAction> = actions
                .iter()
                .filter_map(Value::as_str)
                .map(|s| ResourceAction::new(s.trim()))
                .filter(|a| !a.as_str().is_empty())
                .collect();
            def.actions = SharedList::new(parsed);
        }

        if let Some(widgets) = obj.get("widgets").and_then(Value::as_array) {
            let parsed: Vec<LocalizedWidgetVM> = widgets
                .iter()
                .filter_map(Value::as_object)
                .map(|w| LocalizedWidgetVM {
                    widget_key: get_str(w, "widget_key"),
                    scope: get_str(w, "scope"),
                })
                .filter(|w| !w.widget_key.is_empty())
                .collect();
            def.widgets = SharedList::new(parsed);
        }

        if let Some(filters) = obj.get("filters").and_then(Value::as_array) {
            let parsed: Vec<ResourceFilterDefinition> = filters
                .iter()
                .filter_map(Value::as_object)
                .map(parse_filter_def)
                .collect();
            def.filters = SharedList::new(parsed);
        }

        if let Some(list_obj) = obj.get("list").and_then(Value::as_object) {
            def.list = parse_list_def(list_obj);
        }

        if let Some(detail_obj) = obj.get("detail").and_then(Value::as_object) {
            def.detail = parse_detail_def(detail_obj);
        }

        if let Some(dash_obj) = obj.get("dashboard").and_then(Value::as_object) {
            let (dash_def, dash_actions) = parse_dashboard_def(dash_obj);
            def.dashboard = dash_def;
            if let Some(acts) = dash_actions {
                def.dashboard_actions = SharedList::new(acts);
            }
        }

        let mut validated_relations: Vec<(String, ResourceRelationDescriptor)> = Vec::new();
        if let Some(rels) = obj.get("relations").and_then(Value::as_array) {
            let mut parsed_defs = Vec::with_capacity(rels.len());
            for rel_val in rels {
                let Some(rel_obj) = rel_val.as_object() else {
                    return Err((
                        MandrillStatus::InvalidArg,
                        String::from("each relation entry must be an object"),
                    ));
                };
                let rel_def = parse_relation_def(rel_obj);
                let rel_name = rel_def.name.trim().to_owned();
                let desc = new_resource_relation_descriptor(
                    ResourceKind::new(kind),
                    rel_def.clone(),
                )
                .map_err(|err| (MandrillStatus::InvalidConfig, err.message().to_owned()))?;
                validated_relations.push((rel_name, desc));
                parsed_defs.push(rel_def);
            }
            def.relations = parsed_defs;
        }

        let normalized = normalize_resource_definition(def);
        self.definitions
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(kind.to_owned(), normalized);

        let mut rel_names = Vec::with_capacity(validated_relations.len());
        if !validated_relations.is_empty() {
            let mut rel_guard = self
                .relation_descriptors
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            rel_guard.retain(|(src, _), _| src != kind);
            for (name, desc) in validated_relations {
                rel_names.push(name.clone());
                rel_guard.insert((kind.to_owned(), name), desc);
            }
        }
        Ok(rel_names)
    }

    /// Look up a validated [`ResourceRelationDescriptor`] by `(resource_kind, relation_name)`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] if the relation was not registered.
    pub(crate) fn get_relation_descriptor(
        &self,
        resource_kind: &str,
        relation_name: &str,
    ) -> Result<ResourceRelationDescriptor, MandrillStatus> {
        self.check_active()?;
        self.relation_descriptors
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&(
                resource_kind.trim().to_owned(),
                relation_name.trim().to_owned(),
            ))
            .cloned()
            .ok_or(MandrillStatus::NotFound)
    }
}

/// Parse a C-ABI slice of [`MandrillCmsFormFieldSpec`] entries into ordered
/// `effect_cms::forms::ResourceFormSectionVM` definitions.
///
/// # Safety
/// Every embedded `BorrowedSlice<u8>` and `options_ptr[..options_len]` must remain valid for the
/// duration of this call.
///
/// # Errors
/// Returns [`MandrillStatus::InvalidArg`] on invalid UTF-8 or empty required keys/kinds,
/// [`MandrillStatus::InvalidConfig`] when a `textarea`/`collection` field omits positive `rows`,
/// or [`MandrillStatus::SubsystemDisabled`]/[`MandrillStatus::NotFound`] when `editor_sink_id`
/// cannot be frozen from `HtmlEngineState`.
pub(crate) unsafe fn parse_form_sections_abi(
    raw_fields: &[MandrillCmsFormFieldSpec],
    html: Option<&HtmlEngineState>,
) -> Result<Vec<ResourceFormSectionVM>, MandrillStatus> {
    let mut sections: Vec<ResourceFormSectionVM> = Vec::new();
    let mut section_indices: HashMap<String, usize> = HashMap::new();

    for raw in raw_fields {
        let section_key = unsafe { read_borrowed_utf8(&raw.section_key)? }
            .trim()
            .to_owned();
        let section_title = unsafe { read_borrowed_utf8(&raw.section_title)? }
            .trim()
            .to_owned();
        let section_desc = unsafe { read_borrowed_utf8(&raw.section_description)? }
            .trim()
            .to_owned();
        let key = unsafe { read_borrowed_utf8(&raw.key)? }.trim().to_owned();
        let field_kind = unsafe { read_borrowed_utf8(&raw.field_kind)? }
            .trim()
            .to_owned();
        let name_raw = unsafe { read_borrowed_utf8(&raw.name)? }.trim().to_owned();
        let input_id_raw = unsafe { read_borrowed_utf8(&raw.input_id)? }
            .trim()
            .to_owned();
        let label = unsafe { read_borrowed_utf8(&raw.label)? }.trim().to_owned();
        let placeholder = unsafe { read_borrowed_utf8(&raw.placeholder)? }
            .trim()
            .to_owned();
        let help_text = unsafe { read_borrowed_utf8(&raw.help_text)? }
            .trim()
            .to_owned();
        let description = unsafe { read_borrowed_utf8(&raw.description)? }
            .trim()
            .to_owned();
        let secondary_name = unsafe { read_borrowed_utf8(&raw.secondary_name)? }
            .trim()
            .to_owned();
        let secondary_id = unsafe { read_borrowed_utf8(&raw.secondary_id)? }
            .trim()
            .to_owned();
        let default_value = unsafe { read_borrowed_utf8(&raw.default_value)? }.to_owned();
        let secondary_value = unsafe { read_borrowed_utf8(&raw.secondary_value)? }
            .trim()
            .to_owned();

        if key.is_empty() || field_kind.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        if matches!(
            field_kind.as_str(),
            RESOURCE_FIELD_KIND_TEXT_AREA | RESOURCE_FIELD_KIND_COLLECTION
        ) && raw.rows <= 0
        {
            return Err(MandrillStatus::InvalidConfig);
        }

        let mut options = Vec::new();
        if raw.options_len > 0 {
            if raw.options_ptr.is_null() {
                return Err(MandrillStatus::InvalidArg);
            }
            // SAFETY: caller guarantees `options_ptr` holds `options_len` valid pairs.
            let opt_slice =
                unsafe { core::slice::from_raw_parts(raw.options_ptr, raw.options_len) };
            options.reserve(opt_slice.len());
            for pair in opt_slice {
                let opt_val = unsafe { read_borrowed_utf8(&pair.name)? }.to_owned();
                let opt_label = unsafe { read_borrowed_utf8(&pair.value)? }.to_owned();
                let selected = !default_value.is_empty() && opt_val == default_value;
                options.push(ResourceFieldOptionVM {
                    value: opt_val,
                    label: opt_label,
                    selected,
                    attrs: BTreeMap::new(),
                });
            }
        }

        let prepared_editor = if raw.editor_sink_id > 0 {
            let Some(html_state) = html else {
                return Err(MandrillStatus::SubsystemDisabled);
            };
            html_state.sink_close_pending_open_tag(raw.editor_sink_id)?;
            let shared_id = html_state.sink_freeze_shared(raw.editor_sink_id)?;
            let Some(shared) = html_state.shared_html_get(shared_id) else {
                return Err(MandrillStatus::NotFound);
            };
            let _ = html_state.shared_html_release(shared_id);
            let _ = html_state.sink_release(raw.editor_sink_id);
            Some(shared)
        } else {
            None
        };

        let resolved_name = if name_raw.is_empty() {
            key.clone()
        } else {
            name_raw
        };
        let resolved_input_id = if input_id_raw.is_empty() {
            format!("field-{resolved_name}")
        } else {
            input_id_raw
        };
        let resolved_label = if label.is_empty() {
            resolved_name.clone()
        } else {
            label
        };

        let field_vm = ResourceFieldVM {
            prepared_editor,
            key: ResourceFieldKey::new(key),
            kind: ResourceFieldKind::new(field_kind),
            name: resolved_name,
            input_id: resolved_input_id,
            label: resolved_label,
            value: InputBytes::from(default_value),
            placeholder,
            help_text,
            description,
            required: raw.required != 0,
            rows: raw.rows,
            secondary_name,
            secondary_id,
            secondary_value,
            options,
            ..ResourceFieldVM::default()
        };

        let sec_key = if section_key.is_empty() {
            String::from("default")
        } else {
            section_key
        };
        if let Some(&idx) = section_indices.get(&sec_key) {
            if let Some(sec) = sections.get_mut(idx) {
                sec.fields.push(field_vm);
            }
        } else {
            let idx = sections.len();
            section_indices.insert(sec_key.clone(), idx);
            sections.push(ResourceFormSectionVM {
                key: ResourceSectionKey::new(sec_key),
                title: section_title,
                description: section_desc,
                fields: vec![field_vm],
            });
        }
    }

    Ok(sections)
}

/// Borrow a [`BorrowedSlice<u8>`] as a validated UTF-8 `&str`.
///
/// # Safety
/// The slice pointer must remain readable for the duration of the borrow.
unsafe fn read_borrowed_utf8<'a>(slice: &'a BorrowedSlice<u8>) -> Result<&'a str, MandrillStatus> {
    let bytes = unsafe { slice.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
    core::str::from_utf8(bytes).map_err(|_| MandrillStatus::InvalidArg)
}

fn get_str(obj: &serde_json::Map<String, Value>, key: &str) -> String {
    obj.get(key)
        .and_then(Value::as_str)
        .map(|s| s.trim().to_owned())
        .unwrap_or_default()
}

fn set_opt_str(obj: &serde_json::Map<String, Value>, key: &str, dst: &mut String) {
    if let Some(s) = obj.get(key).and_then(Value::as_str) {
        *dst = s.trim().to_owned();
    }
}

fn parse_filter_def(obj: &serde_json::Map<String, Value>) -> ResourceFilterDefinition {
    let key = get_str(obj, "key");
    let param = {
        let p = get_str(obj, "param");
        if p.is_empty() { key.clone() } else { p }
    };
    let mode = {
        let m = get_str(obj, "mode");
        if m.is_empty() {
            String::from("single")
        } else {
            m
        }
    };
    let allowed: Vec<ResourceFilterValue> = obj
        .get("allowed")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(|s| ResourceFilterValue::new(s.trim()))
                .collect()
        })
        .unwrap_or_default();
    let options: Vec<ResourceFilterOptionDefinition> = obj
        .get("options")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_object)
                .map(|o| ResourceFilterOptionDefinition {
                    value: ResourceFilterValue::new(get_str(o, "value")),
                    label_key: get_str(o, "label"),
                })
                .collect()
        })
        .unwrap_or_default();
    ResourceFilterDefinition {
        key: ResourceFilterKey::new(key),
        param,
        mode: ResourceFilterMode::new(mode),
        label_key: get_str(obj, "label"),
        add_label_key: get_str(obj, "add_label"),
        remove_label_key: get_str(obj, "remove_label"),
        default_value: ResourceFilterValue::new(get_str(obj, "default_value")),
        allowed: SharedList::new(allowed),
        options: SharedList::new(options),
    }
}

fn parse_list_def(obj: &serde_json::Map<String, Value>) -> ResourceListDefinition {
    let layout = ResourceListLayout::new(get_str(obj, "layout"));
    let sections: Vec<ResourceListSectionDefinition> = obj
        .get("sections")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|v| {
                    v.as_str().map(|s| ResourceListSectionDefinition {
                        key: ResourceSectionKey::new(s.trim()),
                        title_key: String::new(),
                        description_key: String::new(),
                    }).or_else(|| {
                        v.as_object().map(|o| ResourceListSectionDefinition {
                            key: ResourceSectionKey::new(get_str(o, "key")),
                            title_key: get_str(o, "title"),
                            description_key: get_str(o, "description"),
                        })
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    let meta: Vec<ResourceListItemMetaDefinition> = obj
        .get("item_meta")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_object)
                .map(|m| ResourceListItemMetaDefinition {
                    label: get_str(m, "label"),
                    label_key: get_str(m, "label_key"),
                })
                .collect()
        })
        .unwrap_or_default();
    ResourceListDefinition {
        layout,
        sections: SharedList::new(sections),
        item: ResourceListItemDefinition {
            meta: SharedList::new(meta),
        },
    }
}

fn parse_detail_def(obj: &serde_json::Map<String, Value>) -> ResourceDetailDefinition {
    let sections: Vec<ResourceDetailSectionDefinition> = obj
        .get("sections")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_object)
                .map(|s| {
                    let fields: Vec<ResourceDetailFieldDefinition> = s
                        .get("fields")
                        .and_then(Value::as_array)
                        .map(|farr| {
                            farr.iter()
                                .filter_map(Value::as_object)
                                .map(|f| {
                                    let k = get_str(f, "key");
                                    let n = {
                                        let raw_n = get_str(f, "name");
                                        if raw_n.is_empty() { k.clone() } else { raw_n }
                                    };
                                    ResourceDetailFieldDefinition {
                                        key: ResourceFieldKey::new(k),
                                        name: n,
                                        label_key: get_str(f, "label"),
                                    }
                                })
                                .collect()
                        })
                        .unwrap_or_default();
                    ResourceDetailSectionDefinition {
                        key: ResourceSectionKey::new(get_str(s, "key")),
                        title_key: get_str(s, "title"),
                        description_key: get_str(s, "description"),
                        fields: SharedList::new(fields),
                    }
                })
                .collect()
        })
        .unwrap_or_default();
    ResourceDetailDefinition {
        sections: SharedList::new(sections),
    }
}

fn parse_dashboard_def(
    obj: &serde_json::Map<String, Value>,
) -> (
    ResourceDashboardDefinition,
    Option<Vec<ResourceDashboardActionDefinition>>,
) {
    let sections: Vec<ResourceDashboardSectionDefinition> = obj
        .get("sections")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_object)
                .map(|s| ResourceDashboardSectionDefinition {
                    key: ResourceSectionKey::new(get_str(s, "key")),
                    title_key: get_str(s, "title"),
                    description_key: get_str(s, "description"),
                })
                .collect()
        })
        .unwrap_or_default();
    let actions = obj.get("actions").and_then(Value::as_array).map(|arr| {
        arr.iter()
            .filter_map(Value::as_object)
            .map(|a| {
                let filters: Vec<ResourceDashboardActionFilterDefinition> = a
                    .get("filters")
                    .and_then(Value::as_array)
                    .map(|farr| {
                        farr.iter()
                            .filter_map(Value::as_object)
                            .map(|f| ResourceDashboardActionFilterDefinition {
                                key: ResourceFilterKey::new(get_str(f, "key")),
                                value: ResourceFilterValue::new(get_str(f, "value")),
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                ResourceDashboardActionDefinition {
                    location: DashboardActionLocation::new(get_str(a, "location")),
                    label_key: get_str(a, "label"),
                    icon: get_str(a, "icon"),
                    route_slot: ResourceRouteSlot::new(get_str(a, "route_slot")),
                    route_name: get_str(a, "route_name"),
                    filters: SharedList::new(filters),
                }
            })
            .collect()
    });
    (
        ResourceDashboardDefinition {
            sections: SharedList::new(sections),
        },
        actions,
    )
}

fn parse_relation_keys(arr: &[Value]) -> Vec<ResourceRelationKeyDefinition> {
    arr.iter()
        .filter_map(Value::as_object)
        .map(|k| ResourceRelationKeyDefinition {
            source: ResourceFieldKey::new(get_str(k, "source")),
            target: ResourceFieldKey::new(get_str(k, "target")),
            r#type: get_str(k, "type"),
        })
        .collect()
}

fn parse_relation_def(obj: &serde_json::Map<String, Value>) -> ResourceRelationDefinition {
    let keys = obj
        .get("keys")
        .and_then(Value::as_array)
        .map(|a| parse_relation_keys(a))
        .unwrap_or_default();
    let targets = obj
        .get("targets")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_object)
                .map(|t| ResourceRelationTargetDefinition {
                    scope: get_str(t, "scope"),
                    tag: get_str(t, "tag"),
                    target: ResourceKind::new(get_str(t, "target")),
                    keys: t
                        .get("keys")
                        .and_then(Value::as_array)
                        .map(|a| parse_relation_keys(a))
                        .unwrap_or_default(),
                })
                .collect()
        })
        .unwrap_or_default();
    let through = obj
        .get("through")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(|s| s.trim().to_owned())
                .collect()
        })
        .unwrap_or_default();
    let operations = obj
        .get("operations")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(|s| s.trim().to_owned())
                .collect()
        })
        .unwrap_or_default();
    let editor = obj
        .get("editor")
        .and_then(Value::as_object)
        .map(|e| ResourceRelationEditorDefinition {
            control: get_str(e, "control"),
            label_query: get_str(e, "label_query"),
            locale_key: get_str(e, "locale_key"),
            save_mode: get_str(e, "save_mode"),
            removal_operation: get_str(e, "removal_operation"),
            label_field: ResourceFieldKey::new(get_str(e, "label_field")),
            order_field: ResourceFieldKey::new(get_str(e, "order_field")),
            columns: e
                .get("columns")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(Value::as_str)
                        .map(|s| ResourceFieldKey::new(s.trim()))
                        .collect()
                })
                .unwrap_or_default(),
            minimum: e.get("minimum").and_then(Value::as_i64),
            maximum: e.get("maximum").and_then(Value::as_i64),
        })
        .unwrap_or_default();

    ResourceRelationDefinition {
        name: get_str(obj, "name"),
        cardinality: get_str(obj, "cardinality"),
        inverse_of: get_str(obj, "inverse_of"),
        on_target_delete: get_str(obj, "on_target_delete"),
        query_binding: get_str(obj, "query_binding"),
        scope: get_str(obj, "scope"),
        target: ResourceKind::new(get_str(obj, "target")),
        discriminator: ResourceFieldKey::new(get_str(obj, "discriminator")),
        targets,
        optional: obj.get("optional").and_then(Value::as_bool).unwrap_or(false),
        owned: obj.get("owned").and_then(Value::as_bool).unwrap_or(false),
        keys,
        through,
        operations,
        editor,
    }
}
