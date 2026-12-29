//! Thin C-ABI export of `crates/effect_cms` + `crates/effect_html`:
//! - Resource definition registration (`ResourceDefinition`, `ResourceFormSectionDefinition`,
//!   `ResourceRelationDefinition`, `ResourceSEODefinition`, `ResourceSitemapDefinition`)
//! - Populated Tier-1 `@ui-sdk/web` rendering (`render.rs`) + Tier-2 `SharedHtml` overrides
//! - Reverse `CmsCapabilityCall` async workflows strictly over `EventRing` + pure `Effect<A, E, R>`
//!   run via `run_cancellable_framed` / `run_framed`
//! - Complete `effect_cms` pure domain engines (`domain.rs`: content, attachments, media,
//!   localization, authoring, queries, relations, validation, temporal, SEO, sitemaps).

pub mod access_routing;
pub mod domain;
pub mod media_authoring;
pub mod platform;
pub mod render;
pub mod workflows;

use self::platform::{CmsPlatformConfig, PreparedCmsBundle, prepare_cms_bundle};
use crate::abi::{
    MandrillCmsCapabilityKind, MandrillCmsFormFieldSpec, MandrillCmsResourceSpec, MandrillEvent,
    MandrillEventKind, MandrillHeaderPair, MandrillStatus,
};
use crate::effect_ops::parse_json_value;
use crate::event_ring::{EventRing, StackFmt};
use crate::ffi::{
    BridgeResult, RegionalHandleTable, RegionalMap, map_defect_status, map_memory_status, read_utf8,
};
use crate::html::HtmlState;
use crate::http_helpers::OtelTelemetryFrames;
use crate::runtime::{MandrillRuntimeEnv, OpEnv, OtelOpEnv};
use effect::memory::{FixedVector, MetadataLock, PreparedMemory, RegionAllocator};
use effect::{
    Deferred, Effect, Exit, JsonValue, JsonWriter, JsonWriterPolicy, LogLevel, MetricKind,
    MetricValue, SchemaIssue, effect_drop_guard, effect_try_future, memory_write,
};
use effect_otel::{KeyValue, SpanKind, otel};
use effect_tracing::SinkFieldValue;
use effect_cms::definitions::{
    DashboardActionLocation, LocalizedWidgetVM, ResourceAction,
    ResourceDashboardActionDefinition, ResourceDashboardSectionDefinition,
    ResourceDetailFieldDefinition, ResourceDetailSectionDefinition, ResourceFieldKey,
    ResourceFieldKind, ResourceFilterDefinition, ResourceFilterKey, ResourceFilterMode,
    ResourceFilterOptionDefinition, ResourceFilterValue, ResourceFormFieldDefinition,
    ResourceFormSectionDefinition, ResourceKind, ResourceListLayout,
    ResourceListSectionDefinition, ResourceManagementRouteMode, ResourceRelationDefinition,
    ResourceRelationEditorDefinition, ResourceRelationKeyDefinition,
    ResourceRelationTargetDefinition, ResourceRouteSet, ResourceRouteSlot, ResourceSectionKey,
    SEOPageType, SharedList, SitemapChangeFrequency,
};
use effect_html::SharedHtml;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

const JSON_DEPTH: u32 = 32;
const MIN_CMS_TRANSLATION_ENTRIES: usize = 256;

/// Stored resource metadata + `effect_cms::definitions::ResourceDefinition` + Tier-2 overrides.
#[derive(Clone)]
pub struct RegisteredResource {
    pub definition: effect_cms::definitions::ResourceDefinition,
    pub singular_label: String,
    pub plural_label: String,
    pub permission_prefix: String,
    pub default_page_size: u32,
    pub form_defaults: Vec<(String, FormFieldExtras)>,
    pub typed_editors: Vec<(String, SharedHtml)>,
    pub page_overrides: [Option<SharedHtml>; 4],
}

impl RegisteredResource {
    #[must_use]
    pub fn form_default(&self, name: &str) -> Option<&FormFieldExtras> {
        self.form_defaults
            .iter()
            .find(|(k, _)| k == name)
            .map(|(_, v)| v)
    }

    #[must_use]
    pub fn typed_editor(&self, key: &str) -> Option<&SharedHtml> {
        self.typed_editors
            .iter()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v)
    }

    fn set_typed_editor(&mut self, key: String, html: SharedHtml) {
        if let Some((_, existing)) = self.typed_editors.iter_mut().find(|(k, _)| k == &key) {
            *existing = html;
        } else {
            self.typed_editors.push((key, html));
        }
    }
}

/// Extra form metadata carried across `MandrillCmsFormFieldSpec` that extends `ResourceFormFieldDefinition`.
#[derive(Clone, Default)]
pub struct FormFieldExtras {
    pub default_value: String,
    pub secondary_value: String,
    pub options: Vec<(String, String)>,
}

struct PendingCapabilityCall {
    call_kind: MandrillCmsCapabilityKind,
    op_id: u64,
    started: Instant,
    resource_kind: String,
    payload: Vec<u8>,
    reply: Deferred<Vec<u8>, MandrillStatus>,
}

/// Complete `effect_cms` state owned by `MandrillRuntimeInner` and backed strictly by `REGION_CMS`.
pub struct CmsState {
    pub(crate) env: Arc<MandrillRuntimeEnv>,
    html: Arc<HtmlState>,
    cms_bytes: u64,
    alloc: Option<RegionAllocator<'static>>,
    enabled: bool,
    platform_config: MetadataLock<CmsPlatformConfig>,
    prepared: MetadataLock<Option<PreparedCmsBundle>>,
    resources: RegionalMap<String, RegisteredResource>,
    translations: RegionalMap<String, RegionalMap<String, String>>,
    layout: MetadataLock<Option<(String, String)>>,
    pending_calls: RegionalHandleTable<PendingCapabilityCall>,
    next_call_id: AtomicU64,
}

/// Request metadata for `CmsState::request_detail_page`.
pub struct DetailPageRequest<'a> {
    pub op_id: u64,
    pub kind: &'a str,
    pub record_id: &'a str,
    pub locale: &'a str,
    pub base_path: &'a str,
    pub csrf_token: &'a str,
    pub manage_view: bool,
}

const fn capability_kind_label(kind: MandrillCmsCapabilityKind) -> &'static str {
    match kind {
        MandrillCmsCapabilityKind::QueryList => "query_list",
        MandrillCmsCapabilityKind::QueryDetail => "query_detail",
        MandrillCmsCapabilityKind::ExecuteCommand => "execute_command",
        MandrillCmsCapabilityKind::MediaStore => "media_store",
        MandrillCmsCapabilityKind::TranslateKey => "translate_key",
    }
}

fn retire_pending_call((cms, call_id): (Arc<CmsState>, u64)) {
    if let Some(orphan) = cms.pending_calls.remove(&call_id) {
        let kind_str = capability_kind_label(orphan.call_kind);
        let dur_ms = orphan.started.elapsed().as_secs_f64() * 1000.0;
        let call_i64 = i64::try_from(call_id).unwrap_or(i64::MAX);
        cms.env.otel_emit_borrowed(
            LogLevel::Warn,
            "effect_cms::capability",
            "cms.cap.timeout",
            &[
                ("call_id", SinkFieldValue::I64(call_i64)),
                ("kind", SinkFieldValue::Str(kind_str)),
                ("op_id", SinkFieldValue::U64(orphan.op_id)),
                ("dur_ms", SinkFieldValue::F64(dur_ms)),
                ("orphaned", SinkFieldValue::Bool(true)),
            ],
        );
        cms.env.otel_record_metric_once(
            "cms_capability_orphans_total",
            MetricKind::Counter,
            &[("kind", kind_str)],
            MetricValue::Counter(1),
        );
    }
}

fn build_capability_workflow_effect<R: Send + Sync + 'static>(
    cms: Arc<CmsState>,
    reply: Deferred<Vec<u8>, MandrillStatus>,
    on_settled: impl FnOnce(&CmsState, Vec<u8>) -> BridgeResult<String> + Send + 'static,
) -> Effect<String, MandrillStatus, R> {
    effect_try_future! {
        once;
        body: move |cancel| async move {
            let settled = match cms.env.await_deferred(&reply, cancel).await {
                Exit::Success(bytes) => bytes,
                Exit::Fail(st) => return Err(st),
                Exit::Interrupted => return Err(MandrillStatus::Cancelled),
                Exit::Die(_) | Exit::FinalizationFailed(_) => {
                    return Err(MandrillStatus::InternalDefect);
                }
            };
            on_settled(&cms, settled).map_err(|(s, _)| s)
        },
        on_error: core::convert::identity,
    }
}

fn emit_capability_dispatched_telemetry(
    env: &Arc<MandrillRuntimeEnv>,
    call_i64: i64,
    kind_str: &'static str,
    op_id: u64,
) {
    env.otel_emit_borrowed(
        LogLevel::Debug,
        "effect_cms::capability",
        "cms.cap.dispatched",
        &[
            ("call_id", SinkFieldValue::I64(call_i64)),
            ("kind", SinkFieldValue::Str(kind_str)),
            ("op_id", SinkFieldValue::U64(op_id)),
        ],
    );
    env.otel_record_metric_once(
        "cms_capability_calls_total",
        MetricKind::Counter,
        &[("kind", kind_str), ("outcome", "dispatched")],
        MetricValue::Counter(1),
    );
}

async fn publish_cms_reply_event(
    env_task: &Arc<MandrillRuntimeEnv>,
    op_id: u64,
    trace_hi: u64,
    trace_lo: u64,
    exit: Exit<String, MandrillStatus>,
) {
    let ev = cms_reply_event_from_exit(env_task, op_id, trace_hi, trace_lo, exit);
    let pinned_id = if ev.status == MandrillStatus::Ok.as_i32() {
        ev.resource_id
    } else {
        0
    };
    let push_ok = matches!(
        env_task.run_framed(EventRing::push_effect(ev)).await,
        Ok(Exit::Success(()))
    );
    if !push_ok && pinned_id > 0 {
        let _ = env_task.payloads.release(pinned_id);
    }
}

struct CapabilityWorkflowArgs {
    cap_event: MandrillEvent,
    op_cancel: effect::Cancellation,
    otel_storage: Option<effect::EffectConstruction<OtelOpEnv, MandrillStatus>>,
    call_i64: i64,
    kind_str: &'static str,
    resource: String,
}

async fn drive_capability_workflow(
    env_task: &Arc<MandrillRuntimeEnv>,
    args: CapabilityWorkflowArgs,
    cms_work: Arc<CmsState>,
    reply: Deferred<Vec<u8>, MandrillStatus>,
    on_settled: impl FnOnce(&CmsState, Vec<u8>) -> BridgeResult<String> + Send + 'static,
) -> Exit<String, MandrillStatus> {
    if let Err(st) = env_task.event_ring.push_async(env_task, args.cap_event).await {
        return Exit::Fail(st);
    }
    if let Some(storage) = args.otel_storage {
        let inner = build_capability_workflow_effect::<OtelOpEnv>(cms_work, reply, on_settled);
        let spanned = otel! {
            child_span;
            storage: &storage,
            name: "cms.capability.call",
            target: "effect_cms::capability",
            kind: SpanKind::Client,
            attributes: vec![
                KeyValue::new("cms.cap.call_id", args.call_i64),
                KeyValue::new("cms.cap.kind", args.kind_str),
                KeyValue::new("cms.resource", args.resource),
            ],
            effect: inner,
        };
        match env_task
            .run_otel_cancellable_framed(args.op_cancel, spanned)
            .await
        {
            Ok(ex) => ex,
            Err(mem) => Exit::Fail(map_memory_status(mem)),
        }
    } else {
        let workflow_eff = build_capability_workflow_effect::<OpEnv>(cms_work, reply, on_settled);
        match env_task
            .run_cancellable_framed(args.op_cancel, workflow_eff)
            .await
        {
            Ok(ex) => ex,
            Err(mem) => Exit::Fail(map_memory_status(mem)),
        }
    }
}

impl CmsState {
    #[must_use]
    pub fn new(
        env: Arc<MandrillRuntimeEnv>,
        html: Arc<HtmlState>,
        cms_bytes: u64,
        alloc: Option<RegionAllocator<'static>>,
    ) -> Self {
        Self {
            env,
            html,
            cms_bytes,
            alloc,
            enabled: cms_bytes > 0,
            platform_config: MetadataLock::new(CmsPlatformConfig::default()),
            prepared: MetadataLock::new(None),
            resources: RegionalMap::new(),
            translations: RegionalMap::new(),
            layout: MetadataLock::new(None),
            pending_calls: RegionalHandleTable::new(),
            next_call_id: AtomicU64::new(1),
        }
    }

    pub fn shutdown(&self) {
        self.pending_calls.drain_each(|_, call| {
            let _ = self
                .env
                .complete_deferred_now(&call.reply, Exit::Fail(MandrillStatus::Closed));
        });
        self.resources.clear_and_release();
        self.translations.drain_each(|_, inner| {
            inner.clear_and_release();
        });
        self.layout.with(|slot| *slot = None);
        self.prepared.with(|slot| *slot = None);
    }

    pub const fn cms_alloc(&self) -> BridgeResult<&RegionAllocator<'static>> {
        match self.alloc.as_ref() {
            Some(alloc) => Ok(alloc),
            None => Err((MandrillStatus::SubsystemDisabled, "cms partition disabled")),
        }
    }

    const fn require_cms_alloc(&self) -> BridgeResult<&RegionAllocator<'static>> {
        self.cms_alloc()
    }

    fn update_resource(
        &self,
        kind: &str,
        f: impl FnOnce(&mut RegisteredResource),
    ) -> BridgeResult<()> {
        let key = kind.to_owned();
        self.resources
            .get_mut_with(&key, f)
            .ok_or((MandrillStatus::NotFound, "unknown CMS resource kind"))
    }

    pub fn with_prepared_bundle<T>(
        &self,
        memory: &PreparedMemory<'static>,
        f: impl FnOnce(&PreparedCmsBundle) -> BridgeResult<T>,
    ) -> BridgeResult<T> {
        self.require_enabled()?;
        let need_init = self.prepared.with(|slot| slot.is_none());
        if need_init {
            let bundle = prepare_cms_bundle(memory, self.cms_bytes)?;
            self.prepared.with(|slot| {
                if slot.is_none() {
                    *slot = Some(bundle);
                }
            });
        }
        self.prepared.with(|slot| {
            let bundle = slot
                .as_ref()
                .ok_or((MandrillStatus::SubsystemDisabled, "REGION_CMS not prepared"))?;
            f(bundle)
        })
    }

    pub fn ensure_prepared_metrics(
        &self,
        memory: &PreparedMemory<'static>,
    ) -> BridgeResult<(u64, u64, bool)> {
        self.with_prepared_bundle(memory, |b| {
            Ok((b.cms_demand_bytes, b.shortcode_demand_bytes, true))
        })
    }

    #[must_use]
    pub fn platform_config(&self) -> CmsPlatformConfig {
        self.platform_config.with(|v| v.clone())
    }

    pub fn set_platform_config(&self, cfg: CmsPlatformConfig) {
        self.platform_config.with(|slot| *slot = cfg);
    }

    #[must_use]
    pub fn effective_csrf_field_name(&self, explicit: Option<&str>) -> String {
        if let Some(s) = explicit
            && !s.trim().is_empty()
        {
            return s.trim().to_owned();
        }
        let configured = self.platform_config.with(|c| c.csrf_field_name.clone());
        if configured.trim().is_empty() {
            "_csrf".to_owned()
        } else {
            configured
        }
    }

    #[must_use]
    pub fn effective_base_path(&self, explicit: Option<&str>) -> String {
        if let Some(s) = explicit
            && !s.trim().is_empty()
        {
            return s.trim().to_owned();
        }
        self.platform_config.with(|c| c.default_base_path.clone())
    }

    #[must_use]
    pub fn effective_dashboard_title(&self, explicit: Option<&str>) -> String {
        if let Some(s) = explicit
            && !s.trim().is_empty()
        {
            return s.trim().to_owned();
        }
        self.platform_config
            .with(|c| c.default_dashboard_title.clone())
    }

    #[must_use]
    pub fn resource_count(&self) -> usize {
        self.resources.len()
    }

    #[must_use]
    pub fn pending_call_count(&self) -> usize {
        self.pending_calls.len()
    }

    #[must_use]
    pub fn all_registered_resources(&self) -> Vec<RegisteredResource> {
        self.resources
            .with_entries(|entries| entries.iter().map(|(_, v)| v.clone()).collect())
    }

    pub const fn require_enabled(&self) -> BridgeResult<()> {
        if self.enabled {
            Ok(())
        } else {
            Err((MandrillStatus::SubsystemDisabled, "CMS subsystem disabled"))
        }
    }

    pub fn lookup_resource(&self, kind: &str) -> BridgeResult<RegisteredResource> {
        self.require_enabled()?;
        self.resources
            .with_entries(|entries| {
                entries
                    .iter()
                    .find(|(k, _)| k == kind)
                    .map(|(_, v)| v.clone())
            })
            .ok_or((MandrillStatus::NotFound, "unknown CMS resource kind"))
    }

    #[must_use]
    pub fn all_definitions(&self) -> Vec<effect_cms::definitions::ResourceDefinition> {
        self.resources.with_entries(|entries| {
            entries
                .iter()
                .map(|(_, r)| r.definition.clone())
                .collect()
        })
    }

    #[must_use]
    pub fn document_layout(&self) -> Option<(String, String)> {
        self.layout.with(|v| v.clone())
    }

    fn lookup_translation_in(table: &RegionalMap<String, String>, key: &str) -> Option<String> {
        table.with_entries(|entries| {
            entries
                .iter()
                .find(|(k, _)| k == key)
                .map(|(_, v)| v.clone())
        })
    }

    /// Translate `key` strictly from caller-supplied `translations` (zero hardcoded English table).
    #[must_use]
    pub fn translate(&self, locale: &str, key: &str) -> String {
        let loc = locale.trim();
        self.translations.with_entries(|locales| {
            if !loc.is_empty() {
                if let Some((_, t)) = locales.iter().find(|(l, _)| l == loc)
                    && let Some(v) = Self::lookup_translation_in(t, key)
                {
                    return v;
                }
                if let Some((base, _)) = loc.split_once(['-', '_'])
                    && let Some((_, t)) = locales.iter().find(|(l, _)| l == base)
                    && let Some(v) = Self::lookup_translation_in(t, key)
                {
                    return v;
                }
            }
            if let Some((_, t)) = locales.iter().find(|(l, _)| l.is_empty())
                && let Some(v) = Self::lookup_translation_in(t, key)
            {
                return v;
            }
            key.to_owned()
        })
    }

    fn merge_locale_entries(
        out: &mut FixedVector<'static, (String, String)>,
        table: &RegionalMap<String, String>,
    ) {
        table.with_entries(|entries| {
            for (k, v) in entries {
                if let Some((_, slot)) = out.as_mut_slice().iter_mut().find(|(ek, _)| ek == k) {
                    v.clone_into(slot);
                } else {
                    let _ = out.push((k.clone(), v.clone()));
                }
            }
        });
    }

    /// Collect merged `(key, value)` pairs for `locale` in `REGION_CMS` with `""` < `base` < `locale` precedence.
    #[must_use]
    pub fn collect_translations_for_locale(
        &self,
        locale: &str,
    ) -> Option<FixedVector<'static, (String, String)>> {
        let alloc = self.alloc.as_ref()?;
        let loc = locale.trim();
        let base_loc = loc.split_once(['-', '_']).map(|(b, _)| b);
        self.translations.with_entries(|locales| {
            let def_tbl = locales.iter().find(|(l, _)| l.is_empty()).map(|(_, t)| t);
            let base_tbl =
                base_loc.and_then(|b| locales.iter().find(|(l, _)| l == b).map(|(_, t)| t));
            let loc_tbl = (!loc.is_empty())
                .then(|| locales.iter().find(|(l, _)| l == loc).map(|(_, t)| t))
                .flatten();
            let total_cap = def_tbl.map_or(0, RegionalMap::len)
                + base_tbl.map_or(0, RegionalMap::len)
                + loc_tbl.map_or(0, RegionalMap::len);
            if total_cap == 0 {
                return None;
            }
            let Ok(cloned) = alloc.try_clone() else {
                return None;
            };
            let Ok(mut merged) = FixedVector::prepare(cloned, total_cap) else {
                return None;
            };
            if let Some(t) = def_tbl {
                Self::merge_locale_entries(&mut merged, t);
            }
            if let Some(t) = base_tbl {
                Self::merge_locale_entries(&mut merged, t);
            }
            if let Some(t) = loc_tbl {
                Self::merge_locale_entries(&mut merged, t);
            }
            Some(merged)
        })
    }

    /// Register a CMS resource definition in `REGION_CMS`.
    ///
    /// # Safety
    /// `spec` must point to a valid `MandrillCmsResourceSpec`.
    pub unsafe fn register_resource(&self, spec: &MandrillCmsResourceSpec) -> BridgeResult<()> {
        let alloc = self.require_cms_alloc()?;
        self.require_enabled()?;
        // SAFETY: caller guarantees valid slices in `spec`.
        let kind = unsafe { read_utf8(spec.kind.data, spec.kind.length) }
            .map_err(|st| (st, "invalid resource kind"))?
            .trim()
            .to_owned();
        if kind.is_empty() {
            return Err((
                MandrillStatus::InvalidArg,
                "CMS resource kind must not be empty",
            ));
        }
        // SAFETY: caller guarantees valid slices in `spec`.
        let singular = unsafe { read_utf8(spec.singular_label.data, spec.singular_label.length) }
            .map_err(|st| (st, "invalid singular label"))?
            .to_owned();
        // SAFETY: caller guarantees valid slices in `spec`.
        let plural = unsafe { read_utf8(spec.plural_label.data, spec.plural_label.length) }
            .map_err(|st| (st, "invalid plural label"))?
            .to_owned();
        // SAFETY: caller guarantees valid slices in `spec`.
        let perm_prefix =
            unsafe { read_utf8(spec.permission_prefix.data, spec.permission_prefix.length) }
                .map_err(|st| (st, "invalid permission prefix"))?
                .trim()
                .to_owned();
        let existing_display = self.resources.with_entries(|entries| {
            entries
                .iter()
                .find(|(k, _)| k == &kind)
                .map(|(_, r)| r.definition.display.clone())
        });
        if spec.default_page_size == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "CMS resource default_page_size must be > 0",
            ));
        }
        let rec = build_registered_resource(
            &kind,
            singular,
            plural,
            perm_prefix,
            spec.flags,
            spec.default_page_size,
            existing_display,
        );
        let _ = self.resources.insert_in(
            alloc,
            self.env.handle_capacity(),
            kind,
            rec,
            "cms resources capacity exhausted",
        )?;
        Ok(())
    }

    /// Populate per-field form sections & defaults from `MandrillCmsFormFieldSpec` slice.
    ///
    /// # Safety
    /// Every pointer/slice in `fields` must be valid.
    pub unsafe fn set_resource_form_schema(
        &self,
        kind: &str,
        fields: &[MandrillCmsFormFieldSpec],
    ) -> BridgeResult<()> {
        self.require_enabled()?;
        let mut sections: Vec<(String, String, String, Vec<ResourceFormFieldDefinition>)> =
            Vec::new();
        let mut extras: Vec<(String, FormFieldExtras)> = Vec::with_capacity(fields.len());
        let mut inline_editors: Vec<(String, SharedHtml)> = Vec::new();

        for f in fields {
            // SAFETY: caller guarantees valid slices inside each `MandrillCmsFormFieldSpec`.
            let parsed = unsafe { parse_form_field_spec(kind, f)? };
            if f.editor_sink_id > 0 {
                let html_str = self.take_sink_html(f.editor_sink_id)?;
                inline_editors.push((parsed.key, SharedHtml::from_trusted_owned(html_str)));
            }
            if let Some((_, _, _, flds)) =
                sections.iter_mut().find(|(sk, _, _, _)| sk == &parsed.section_key)
            {
                flds.push(parsed.field_def);
            } else {
                sections.push((
                    parsed.section_key,
                    parsed.section_title,
                    parsed.section_desc,
                    vec![parsed.field_def],
                ));
            }
            if let Some((_, existing)) =
                extras.iter_mut().find(|(ek, _)| ek == &parsed.effective_name)
            {
                *existing = parsed.extras;
            } else {
                extras.push((parsed.effective_name, parsed.extras));
            }
        }

        let built_sections: Vec<ResourceFormSectionDefinition> = sections
            .into_iter()
            .map(|(sk, title, desc, flds)| ResourceFormSectionDefinition {
                key: ResourceSectionKey::new(sk),
                title_key: title,
                description_key: desc,
                fields: SharedList::new(flds),
            })
            .collect();

        self.update_resource(kind, |rec| {
            rec.definition.form.sections = SharedList::new(built_sections);
            rec.form_defaults = extras;
            for (k, v) in inline_editors {
                rec.set_typed_editor(k, v);
            }
        })
    }

    /// Configure full `contentmgmt2` model & relation declarations from typed JSON (`effect::JsonValue`).
    pub fn configure_resource_model(&self, kind: &str, model_json: &str) -> BridgeResult<()> {
        self.require_enabled()?;
        let val = parse_json_value(model_json, JSON_DEPTH)
            .map_err(|st| (st, "invalid resource model JSON"))?;
        let obj = j_as_obj(&val).ok_or((MandrillStatus::InvalidArg, "model JSON must be object"))?;
        self.update_resource(kind, |rec| apply_model_config(&mut rec.definition, obj))
    }

    pub fn set_field_typed_editor(
        &self,
        kind: &str,
        field_key: &str,
        sink_id: u64,
    ) -> BridgeResult<()> {
        self.require_enabled()?;
        let html_str = self.take_sink_html(sink_id)?;
        let shared = SharedHtml::from_trusted_owned(html_str);
        self.update_resource(kind, |rec| rec.set_typed_editor(field_key.to_owned(), shared))
    }

    /// Register caller-supplied locale translation pairs directly in `REGION_CMS`.
    ///
    /// # Safety
    /// Every `MandrillHeaderPair` in `entries` must contain valid UTF-8 byte slices.
    pub unsafe fn set_translations(
        &self,
        locale: &str,
        entries: &[MandrillHeaderPair],
    ) -> BridgeResult<()> {
        let alloc = self.require_cms_alloc()?;
        self.require_enabled()?;
        if entries.is_empty() {
            return Ok(());
        }
        let loc = locale.trim();
        let locale_cap = self.env.handle_capacity().max(16);
        let entry_cap = entries.len().max(locale_cap).max(MIN_CMS_TRANSLATION_ENTRIES);
        let exists = self
            .translations
            .with_entries(|locales| locales.iter().any(|(l, _)| l == loc));
        if !exists {
            let _ = self.translations.insert_in(
                alloc,
                locale_cap,
                loc.to_owned(),
                RegionalMap::new(),
                "cms translations locale capacity exhausted",
            )?;
        }
        self.translations.with_entries(|locales| {
            let Some((_, table)) = locales.iter().find(|(l, _)| l == loc) else {
                return Err((MandrillStatus::NotFound, "cms translation locale missing"));
            };
            for pair in entries {
                // SAFETY: caller guarantees valid slices in each pair.
                let k = unsafe { read_utf8(pair.name.data, pair.name.length) }
                    .map_err(|st| (st, "invalid pair key"))?;
                // SAFETY: caller guarantees valid slices in each pair.
                let v = unsafe { read_utf8(pair.value.data, pair.value.length) }
                    .map_err(|st| (st, "invalid pair value"))?;
                let _ = table.insert_in(
                    alloc,
                    entry_cap,
                    k.to_owned(),
                    v.to_owned(),
                    "cms translations entry capacity exhausted",
                )?;
            }
            Ok(())
        })
    }

    pub fn list_synced_permissions(
        &self,
        memory: &PreparedMemory<'static>,
    ) -> BridgeResult<String> {
        self.require_enabled()?;
        platform::with_cms_scratch_buffer(self, memory, |buf| {
            self.resources.with_entries(|entries| {
                let mut first = true;
                for (_, rec) in entries {
                    if rec.permission_prefix.is_empty() {
                        continue;
                    }
                    for suffix in ["view", "create", "edit", "delete"] {
                        if !first {
                            buf.extend_from_slice(b"\n").map_err(|_| {
                                (
                                    MandrillStatus::MemoryUnderbudget,
                                    "REGION_CMS permissions buffer exceeded",
                                )
                            })?;
                        }
                        first = false;
                        let mut line = StackFmt::<128>::new();
                        let _ = memory_write! {
                            into: line,
                            format: format_args!("{}:{suffix}", rec.permission_prefix),
                        };
                        buf.extend_from_slice(line.as_str().as_bytes())
                            .map_err(|_| {
                                (
                                    MandrillStatus::MemoryUnderbudget,
                                    "REGION_CMS permissions buffer exceeded",
                                )
                            })?;
                    }
                }
                core::str::from_utf8(buf.as_slice())
                    .map(ToOwned::to_owned)
                    .map_err(|_| (MandrillStatus::InternalDefect, "permissions output non-UTF-8"))
            })
        })
    }

    pub fn set_page_override(
        &self,
        kind: &str,
        page_kind: u32,
        sink_id: u64,
    ) -> BridgeResult<()> {
        self.require_enabled()?;
        let idx = page_kind_index(page_kind)?;
        let html_str = self.take_sink_html(sink_id)?;
        let shared = SharedHtml::from_trusted_owned(html_str);
        self.update_resource(kind, |rec| {
            if let Some(slot) = rec.page_overrides.get_mut(idx) {
                *slot = Some(shared);
            }
        })
    }

    pub fn clear_page_override(&self, kind: &str, page_kind: u32) -> BridgeResult<()> {
        self.require_enabled()?;
        let idx = page_kind_index(page_kind)?;
        self.update_resource(kind, |rec| {
            if let Some(slot) = rec.page_overrides.get_mut(idx) {
                *slot = None;
            }
        })
    }

    pub fn set_document_layout(&self, lang: &str, site_name: &str) -> BridgeResult<()> {
        self.require_enabled()?;
        let l = lang.trim();
        self.layout.with(|slot| {
            if l.is_empty() {
                *slot = None;
            } else {
                *slot = Some((l.to_owned(), site_name.trim().to_owned()));
            }
        });
        Ok(())
    }

    fn take_sink_html(&self, sink_id: u64) -> BridgeResult<String> {
        let (bytes, _) = self.html.sink_finish(sink_id, usize::MAX)?;
        String::from_utf8(bytes)
            .map_err(|_| (MandrillStatus::InvalidArg, "HtmlSink contained invalid UTF-8"))
    }

    // -----------------------------------------------------------------------
    // Reverse `CmsCapabilityCall` Async Engine over `EventRing` + `Effect`
    // -----------------------------------------------------------------------

    pub fn pending_capability_details(
        &self,
        call_id: u64,
    ) -> BridgeResult<(u32, String, Vec<u8>)> {
        self.require_enabled()?;
        self.pending_calls
            .get_with(&call_id, |call| {
                (
                    call.call_kind as u32,
                    call.resource_kind.clone(),
                    call.payload.clone(),
                )
            })
            .ok_or((MandrillStatus::NotFound, "unknown CMS capability call_id"))
    }

    pub fn complete_capability_call(
        &self,
        call_id: u64,
        status: i32,
        payload: &[u8],
    ) -> BridgeResult<()> {
        self.require_enabled()?;
        let st = status_from_i32(status);
        let call = self
            .pending_calls
            .remove(&call_id)
            .ok_or((MandrillStatus::NotFound, "unknown CMS capability call_id"))?;
        let kind_str = capability_kind_label(call.call_kind);
        let dur_ms = call.started.elapsed().as_secs_f64() * 1000.0;
        let call_i64 = i64::try_from(call_id).unwrap_or(i64::MAX);
        self.env.otel_emit_borrowed(
            LogLevel::Debug,
            "effect_cms::capability",
            "cms.cap.settled",
            &[
                ("call_id", SinkFieldValue::I64(call_i64)),
                ("kind", SinkFieldValue::Str(kind_str)),
                ("op_id", SinkFieldValue::U64(call.op_id)),
                ("status", SinkFieldValue::I64(i64::from(st.as_i32()))),
                ("dur_ms", SinkFieldValue::F64(dur_ms)),
            ],
        );
        let outcome = if st == MandrillStatus::Ok { "settled" } else { "failed" };
        self.env.otel_record_metric_once(
            "cms_capability_calls_total",
            MetricKind::Counter,
            &[("kind", kind_str), ("outcome", outcome)],
            MetricValue::Counter(1),
        );
        if st == MandrillStatus::Timeout {
            self.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_cms::capability",
                "cms.cap.timeout",
                &[
                    ("call_id", SinkFieldValue::I64(call_i64)),
                    ("kind", SinkFieldValue::Str(kind_str)),
                    ("op_id", SinkFieldValue::U64(call.op_id)),
                    ("dur_ms", SinkFieldValue::F64(dur_ms)),
                    ("orphaned", SinkFieldValue::Bool(false)),
                ],
            );
        }
        if call.call_kind == MandrillCmsCapabilityKind::TranslateKey && st != MandrillStatus::Ok {
            self.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_cms::authoring",
                "cms.translation.failed",
                &[
                    ("provider", SinkFieldValue::Str("cl_capability")),
                    ("target_lang", SinkFieldValue::Str(call.resource_kind.as_str())),
                    ("status", SinkFieldValue::I64(i64::from(st.as_i32()))),
                    ("dur_ms", SinkFieldValue::F64(dur_ms)),
                ],
            );
        }
        if st == MandrillStatus::Ok {
            let _ = self
                .env
                .complete_deferred_now(&call.reply, Exit::Success(payload.to_vec()));
        } else {
            let _ = self.env.complete_deferred_now(&call.reply, Exit::Fail(st));
        }
        Ok(())
    }

    pub fn request_list_page(
        self: &Arc<Self>,
        op_id: u64,
        kind: &str,
        locale: &str,
        base_path: &str,
        csrf_token: &str,
        manage_view: bool,
    ) -> BridgeResult<()> {
        let rec = self.lookup_resource(kind)?;
        let kind_owned = kind.to_owned();
        let locale_owned = locale.to_owned();
        let base_owned = base_path.to_owned();
        let csrf_owned = csrf_token.to_owned();
        let override_html = rec.page_overrides.first().cloned().flatten();
        self.spawn_capability_workflow(
            op_id,
            MandrillCmsCapabilityKind::QueryList,
            kind_owned.clone(),
            locale_owned.as_bytes().to_vec(),
            move |cms, settled| {
                if let Some(ov) = override_html {
                    return cms.wrap_layout(&rec.plural_label, &ov);
                }
                let raw_json = core::str::from_utf8(&settled).unwrap_or("{}");
                let merged = inject_request_meta(
                    raw_json,
                    &locale_owned,
                    &base_owned,
                    &csrf_owned,
                    manage_view,
                )?;
                render::render_list_page_with_data(cms, &kind_owned, &merged)
            },
        )
    }

    pub fn request_detail_page(
        self: &Arc<Self>,
        req: &DetailPageRequest<'_>,
    ) -> BridgeResult<()> {
        let DetailPageRequest {
            op_id,
            kind,
            record_id,
            locale,
            base_path,
            csrf_token,
            manage_view,
        } = *req;
        let rec = self.lookup_resource(kind)?;
        let kind_owned = kind.to_owned();
        let locale_owned = locale.to_owned();
        let base_owned = base_path.to_owned();
        let csrf_owned = csrf_token.to_owned();
        let override_html = rec.page_overrides.get(1).cloned().flatten();
        self.spawn_capability_workflow(
            op_id,
            MandrillCmsCapabilityKind::QueryDetail,
            kind_owned.clone(),
            record_id.as_bytes().to_vec(),
            move |cms, settled| {
                if let Some(ov) = override_html {
                    return cms.wrap_layout(&rec.singular_label, &ov);
                }
                let raw_json = core::str::from_utf8(&settled).unwrap_or("{}");
                let merged = inject_request_meta(
                    raw_json,
                    &locale_owned,
                    &base_owned,
                    &csrf_owned,
                    manage_view,
                )?;
                render::render_detail_page_with_data(cms, &kind_owned, &merged)
            },
        )
    }

    pub fn request_translate_key_capability(
        self: &Arc<Self>,
        op_id: u64,
        kind: &str,
        payload: &[u8],
    ) -> BridgeResult<()> {
        self.require_enabled()?;
        if !kind.trim().is_empty() {
            let _ = self.lookup_resource(kind)?;
        }
        self.spawn_capability_workflow(
            op_id,
            MandrillCmsCapabilityKind::TranslateKey,
            kind.trim().to_owned(),
            payload.to_vec(),
            move |_cms, settled| {
                String::from_utf8(settled).map_err(|_| {
                    (
                        MandrillStatus::ProtocolError,
                        "CMS TranslateKey settlement payload is not valid UTF-8",
                    )
                })
            },
        )
    }

    pub fn request_passthrough_capability(
        self: &Arc<Self>,
        op_id: u64,
        call_kind: MandrillCmsCapabilityKind,
        kind: &str,
        payload: &[u8],
    ) -> BridgeResult<()> {
        let _ = self.lookup_resource(kind)?;
        self.spawn_capability_workflow(
            op_id,
            call_kind,
            kind.to_owned(),
            payload.to_vec(),
            move |_cms, settled| {
                String::from_utf8(settled).map_err(|_| {
                    (
                        MandrillStatus::ProtocolError,
                        "CMS capability settlement payload is not valid UTF-8",
                    )
                })
            },
        )
    }

    fn spawn_capability_workflow(
        self: &Arc<Self>,
        op_id: u64,
        call_kind: MandrillCmsCapabilityKind,
        resource_kind: String,
        cap_payload: Vec<u8>,
        on_settled: impl FnOnce(&Self, Vec<u8>) -> BridgeResult<String> + Send + 'static,
    ) -> BridgeResult<()> {
        let alloc = self.require_cms_alloc()?;
        self.require_enabled()?;
        if self.env.is_shutdown_requested() {
            return Err((MandrillStatus::Closed, "runtime shutdown requested"));
        }
        let op_cancel = self.env.register_op_cancellation(op_id)?;
        let call_id = self.next_call_id.fetch_add(1, Ordering::Relaxed);
        let started = Instant::now();
        let kind_str = capability_kind_label(call_kind);
        let resource_for_tel = resource_kind.clone();
        let reply = Deferred::<Vec<u8>, MandrillStatus>::new();
        if let Err(err) = self.pending_calls.insert_in(
            alloc,
            self.env.handle_capacity(),
            call_id,
            PendingCapabilityCall {
                call_kind,
                op_id,
                started,
                resource_kind,
                payload: cap_payload,
                reply: reply.clone(),
            },
            "cms pending_calls capacity exhausted",
        ) {
            self.env.unregister_op_cancellation(op_id);
            return Err(err);
        }
        let call_i64 = i64::try_from(call_id).unwrap_or(i64::MAX);
        emit_capability_dispatched_telemetry(&self.env, call_i64, kind_str, op_id);

        let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
        let cap_event = MandrillEvent {
            kind: MandrillEventKind::CmsCapabilityCall as u32,
            status: MandrillStatus::Ok.as_i32(),
            op_id,
            resource_id: call_id,
            aux_id: u64::from(call_kind as u32),
            trace_id_hi: trace_hi,
            trace_id_lo: trace_lo,
            ..MandrillEvent::empty()
        };
        let env_task = Arc::clone(&self.env);
        let cms_guard = Arc::clone(self);
        let cms_work = Arc::clone(self);
        let otel_storage = OtelTelemetryFrames::ensure_storage(&self.env);
        let spawned = self.env.spawn_tracked_async_op_with_trace(
            crate::event_ring::InFlightMeta {
                op_id,
                subsystem: "cms",
                label: "capability_workflow",
                resource_id: call_id,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id,
            },
            async move {
                let _orphan_guard = effect_drop_guard! {
                    value: (cms_guard, call_id),
                    cleanup: retire_pending_call as fn((Arc<Self>, u64)),
                };
                let exit = drive_capability_workflow(
                    &env_task,
                    CapabilityWorkflowArgs {
                        cap_event,
                        op_cancel,
                        otel_storage,
                        call_i64,
                        kind_str,
                        resource: resource_for_tel,
                    },
                    cms_work,
                    reply,
                    on_settled,
                )
                .await;
                publish_cms_reply_event(&env_task, op_id, trace_hi, trace_lo, exit).await;
            },
        );
        if let Err(err) = spawned {
            let _ = self.pending_calls.remove(&call_id);
            self.env.unregister_op_cancellation(op_id);
            return Err(err);
        }
        Ok(())
    }

    /// Wrap a rendered `SharedHtml` fragment inside the configured HTML5 document layout (via `effect_html::html!`).
    pub fn wrap_layout(&self, page_title: &str, body: &SharedHtml) -> BridgeResult<String> {
        let Some((lang, site_name)) = self.document_layout() else {
            return effect_cms::render_html_to_string(body)
                .map_err(|_| (MandrillStatus::InternalDefect, "CMS HTML render failed"));
        };
        let full_title = if site_name.is_empty() {
            page_title.to_owned()
        } else if page_title.is_empty() {
            site_name
        } else {
            let mut buf = String::with_capacity(page_title.len() + site_name.len() + 5);
            let _ = memory_write! {
                into: buf,
                format: format_args!("{page_title} — {site_name}"),
            };
            buf
        };
        let inner = body.clone();
        let doc = SharedHtml::from_node(effect_html::elements::doctype(effect_html::html! {
            html lang=(lang) {
                head {
                    meta charset="utf-8";
                    meta name="viewport" content="width=device-width, initial-scale=1";
                    title { (full_title) }
                }
                body {
                    (inner)
                }
            }
        }));
        effect_cms::render_html_to_string(&doc)
            .map_err(|_| (MandrillStatus::InternalDefect, "CMS HTML document render failed"))
    }
}

// ---------------------------------------------------------------------------
// Typed `effect::JsonValue` + Streaming `effect::JsonWriter` Helpers (ZERO `serde_json`!)
// ---------------------------------------------------------------------------

fn build_registered_resource(
    kind: &str,
    singular: String,
    plural: String,
    perm_prefix: String,
    flags: u32,
    default_page_size: u32,
    existing_display: Option<effect_cms::definitions::ResourceDisplayDefinition>,
) -> RegisteredResource {
    let mut def = effect_cms::definitions::ResourceDefinition {
        kind: ResourceKind::new(kind),
        ..Default::default()
    };
    if let Some(prev) = existing_display {
        def.display = prev;
    }
    if def.display.list_title_key.is_empty() {
        def.display.list_title_key.clone_from(&plural);
    }
    if def.display.detail_title_key.is_empty() {
        def.display.detail_title_key.clone_from(&singular);
    }
    if def.display.new_title_key.is_empty() {
        let mut buf = String::with_capacity(4 + singular.len());
        let _ = memory_write! { into: buf, format: format_args!("New {singular}"), };
        def.display.new_title_key = buf;
    }
    if def.display.edit_title_key.is_empty() {
        let mut buf = String::with_capacity(5 + singular.len());
        let _ = memory_write! { into: buf, format: format_args!("Edit {singular}"), };
        def.display.edit_title_key = buf;
    }
    def.actions = SharedList::new(vec![
        ResourceAction::new("create"),
        ResourceAction::new("update"),
        ResourceAction::new("delete"),
    ]);
    if (flags & 0b0100) != 0 {
        def.seo.indexable_list = true;
        def.seo.indexable_detail = true;
        def.sitemap.enabled = true;
        let mut route = String::with_capacity(13 + kind.len());
        let _ = memory_write! { into: route, format: format_args!("/sitemap-{kind}.xml"), };
        def.sitemap.route_name = route;
    }
    RegisteredResource {
        definition: def,
        singular_label: singular,
        plural_label: plural,
        permission_prefix: perm_prefix,
        default_page_size,
        form_defaults: Vec::new(),
        typed_editors: Vec::new(),
        page_overrides: [None, None, None, None],
    }
}

fn cms_reply_event_from_exit(
    env: &MandrillRuntimeEnv,
    op_id: u64,
    trace_id_hi: u64,
    trace_id_lo: u64,
    exit: Exit<String, MandrillStatus>,
) -> MandrillEvent {
    let err_ev = |st: MandrillStatus| MandrillEvent {
        kind: MandrillEventKind::CmsReplyComplete as u32,
        status: st.as_i32(),
        op_id,
        trace_id_hi,
        trace_id_lo,
        ..MandrillEvent::empty()
    };
    match exit {
        Exit::Success(html_text) => match env.payloads.pin(html_text.as_bytes()) {
            Ok((pid, ptr, len)) => MandrillEvent {
                kind: MandrillEventKind::CmsReplyComplete as u32,
                status: MandrillStatus::Ok.as_i32(),
                op_id,
                resource_id: pid,
                payload_ptr: ptr,
                payload_len: len,
                trace_id_hi,
                trace_id_lo,
                ..MandrillEvent::empty()
            },
            Err(st) => err_ev(st),
        },
        Exit::Fail(st) => err_ev(st),
        Exit::Interrupted => err_ev(MandrillStatus::Cancelled),
        Exit::Die(d) => err_ev(map_defect_status(&d)),
        Exit::FinalizationFailed(_) => err_ev(MandrillStatus::InternalDefect),
    }
}

#[must_use]
pub fn j_as_obj(v: &JsonValue) -> Option<&JsonValue> {
    v.is_object().then_some(v)
}

pub fn j_for_each_entry(v: &JsonValue, mut f: impl FnMut(&str, &JsonValue)) {
    if let JsonValue::Object(map) = v {
        for (k, val) in map {
            f(k.as_str(), val);
        }
    }
}

#[must_use]
pub fn j_as_arr(v: &JsonValue) -> Option<&[JsonValue]> {
    v.as_array().map(Vec::as_slice)
}

#[must_use]
pub fn j_str<'a>(obj: &'a JsonValue, key: &str) -> Option<&'a str> {
    obj.get(key).and_then(JsonValue::as_str)
}

#[must_use]
pub fn j_str_or_ref<'a>(obj: &'a JsonValue, key: &str, default: &'a str) -> &'a str {
    j_str(obj, key).unwrap_or(default)
}

#[must_use]
pub fn j_str_or(obj: &JsonValue, key: &str, default: &str) -> String {
    j_str(obj, key).map_or_else(|| default.to_owned(), ToOwned::to_owned)
}

#[must_use]
pub fn j_bool(obj: &JsonValue, key: &str) -> Option<bool> {
    obj.get(key).and_then(JsonValue::as_bool)
}

#[must_use]
pub fn j_i64(obj: &JsonValue, key: &str) -> Option<i64> {
    obj.get(key).and_then(JsonValue::as_i64)
}

#[must_use]
pub fn j_f64(obj: &JsonValue, key: &str) -> Option<f64> {
    obj.get(key).and_then(JsonValue::as_f64)
}

/// Stream a JSON document directly through `effect::JsonWriter` (zero intermediate `BTreeMap`/`Vec<JsonValue>`).
pub fn build_json_string(
    f: impl FnOnce(&mut JsonWriter) -> Result<(), SchemaIssue>,
) -> BridgeResult<String> {
    let policy = JsonWriterPolicy {
        bytes: NonZeroUsize::MIN.saturating_add(4 * 1024 * 1024 - 1),
        depth: NonZeroUsize::MIN.saturating_add(63),
    };
    let mut writer = JsonWriter::new(policy);
    f(&mut writer).map_err(|_| (MandrillStatus::InternalDefect, "JsonWriter write error"))?;
    let bytes = writer
        .finish()
        .map_err(|_| (MandrillStatus::InternalDefect, "JsonWriter finish failed"))?;
    String::from_utf8(bytes)
        .map_err(|_| (MandrillStatus::InternalDefect, "JsonWriter non-UTF-8 output"))
}

pub fn json_str_field(w: &mut JsonWriter, key: &str, val: &str) -> Result<(), SchemaIssue> {
    w.property(key)?;
    w.string(val)
}

pub fn json_bool_field(w: &mut JsonWriter, key: &str, val: bool) -> Result<(), SchemaIssue> {
    w.property(key)?;
    w.boolean(val)
}

pub fn json_i64_field(w: &mut JsonWriter, key: &str, val: i64) -> Result<(), SchemaIssue> {
    w.property(key)?;
    w.i64(val)
}

pub fn json_usize_field(w: &mut JsonWriter, key: &str, val: usize) -> Result<(), SchemaIssue> {
    w.property(key)?;
    w.usize(val)
}

fn inject_request_meta(
    raw_json: &str,
    locale: &str,
    base_path: &str,
    csrf_token: &str,
    manage_view: bool,
) -> BridgeResult<String> {
    let parsed = parse_json_value(raw_json, JSON_DEPTH).ok();
    build_json_string(|w| {
        if let Some(JsonValue::Object(map)) = parsed.as_ref() {
            w.begin_object()?;
            for (k, v) in map {
                w.property(k.as_str())?;
                w.tree(v)?;
            }
            if !locale.is_empty() && !map.contains_key("locale") {
                json_str_field(w, "locale", locale)?;
            }
            if !base_path.is_empty() && !map.contains_key("base_path") {
                json_str_field(w, "base_path", base_path)?;
            }
            if !csrf_token.is_empty() && !map.contains_key("csrf_token") {
                json_str_field(w, "csrf_token", csrf_token)?;
            }
            if !map.contains_key("manage_view") {
                json_bool_field(w, "manage_view", manage_view)?;
            }
            w.end_object()
        } else if let Some(val) = parsed.as_ref() {
            w.tree(val)
        } else {
            w.begin_object()?;
            if !locale.is_empty() {
                json_str_field(w, "locale", locale)?;
            }
            if !base_path.is_empty() {
                json_str_field(w, "base_path", base_path)?;
            }
            if !csrf_token.is_empty() {
                json_str_field(w, "csrf_token", csrf_token)?;
            }
            json_bool_field(w, "manage_view", manage_view)?;
            w.end_object()
        }
    })
}

const fn page_kind_index(page_kind: u32) -> BridgeResult<usize> {
    match page_kind {
        0 => Ok(0),
        1 => Ok(1),
        2 => Ok(2),
        3 => Ok(3),
        _ => Err((
            MandrillStatus::InvalidArg,
            "invalid CMS page_kind (expected 0..=3)",
        )),
    }
}

const fn status_from_i32(code: i32) -> MandrillStatus {
    match code {
        0 => MandrillStatus::Ok,
        1 => MandrillStatus::InvalidArg,
        2 => MandrillStatus::InvalidConfig,
        3 => MandrillStatus::MemoryUnderbudget,
        4 => MandrillStatus::NoSlot,
        5 => MandrillStatus::Closed,
        6 => MandrillStatus::Timeout,
        7 => MandrillStatus::Cancelled,
        8 => MandrillStatus::NotFound,
        9 => MandrillStatus::Conflict,
        10 => MandrillStatus::Unauthorized,
        11 => MandrillStatus::Forbidden,
        12 => MandrillStatus::IoError,
        13 => MandrillStatus::ProtocolError,
        15 => MandrillStatus::SubsystemDisabled,
        _ => MandrillStatus::InternalDefect,
    }
}

struct ParsedFormField {
    key: String,
    section_key: String,
    section_title: String,
    section_desc: String,
    effective_name: String,
    field_def: ResourceFormFieldDefinition,
    extras: FormFieldExtras,
}

unsafe fn parse_field_options(
    ptr: *const crate::abi::MandrillHeaderPair,
    len: usize,
) -> BridgeResult<Vec<(String, String)>> {
    if len == 0 || ptr.is_null() {
        return Ok(Vec::new());
    }
    let mut opts = Vec::with_capacity(len);
    // SAFETY: caller guarantees `ptr..len` is valid.
    let slice = unsafe { core::slice::from_raw_parts(ptr, len) };
    for pair in slice {
        // SAFETY: valid slices in header pair.
        let ov = unsafe { read_utf8(pair.name.data, pair.name.length) }
            .map_err(|st| (st, "invalid option value"))?;
        // SAFETY: valid slices in header pair.
        let ol = unsafe { read_utf8(pair.value.data, pair.value.length) }
            .map_err(|st| (st, "invalid option label"))?;
        opts.push((ov.to_owned(), ol.to_owned()));
    }
    Ok(opts)
}

unsafe fn parse_form_field_spec(
    kind: &str,
    f: &MandrillCmsFormFieldSpec,
) -> BridgeResult<ParsedFormField> {
    // SAFETY: caller guarantees valid slices in `MandrillCmsFormFieldSpec`.
    let (sec_key, sec_title, sec_desc, key, fkind, name, input_id) = unsafe {
        (
            read_utf8(f.section_key.data, f.section_key.length)
                .map_err(|st| (st, "invalid section_key"))?,
            read_utf8(f.section_title.data, f.section_title.length)
                .map_err(|st| (st, "invalid section_title"))?,
            read_utf8(f.section_description.data, f.section_description.length)
                .map_err(|st| (st, "invalid section_description"))?,
            read_utf8(f.key.data, f.key.length).map_err(|st| (st, "invalid field key"))?,
            read_utf8(f.field_kind.data, f.field_kind.length)
                .map_err(|st| (st, "invalid field_kind"))?,
            read_utf8(f.name.data, f.name.length).map_err(|st| (st, "invalid field name"))?,
            read_utf8(f.input_id.data, f.input_id.length)
                .map_err(|st| (st, "invalid input_id"))?,
        )
    };
    // SAFETY: caller guarantees valid slices in `MandrillCmsFormFieldSpec`.
    let (label, placeholder, help_text, description, sec_name, sec_id, def_val, sec_val) = unsafe {
        (
            read_utf8(f.label.data, f.label.length).map_err(|st| (st, "invalid label"))?,
            read_utf8(f.placeholder.data, f.placeholder.length)
                .map_err(|st| (st, "invalid placeholder"))?,
            read_utf8(f.help_text.data, f.help_text.length)
                .map_err(|st| (st, "invalid help_text"))?,
            read_utf8(f.description.data, f.description.length)
                .map_err(|st| (st, "invalid description"))?,
            read_utf8(f.secondary_name.data, f.secondary_name.length)
                .map_err(|st| (st, "invalid secondary_name"))?,
            read_utf8(f.secondary_id.data, f.secondary_id.length)
                .map_err(|st| (st, "invalid secondary_id"))?,
            read_utf8(f.default_value.data, f.default_value.length)
                .map_err(|st| (st, "invalid default_value"))?,
            read_utf8(f.secondary_value.data, f.secondary_value.length)
                .map_err(|st| (st, "invalid secondary_value"))?,
        )
    };
    // SAFETY: caller guarantees `options_ptr..options_len` is valid.
    let opts = unsafe { parse_field_options(f.options_ptr, f.options_len)? };
    let section_key = if sec_key.trim().is_empty() {
        "default".to_owned()
    } else {
        sec_key.trim().to_owned()
    };
    let effective_name = if name.trim().is_empty() {
        key.to_owned()
    } else {
        name.trim().to_owned()
    };
    let effective_id = if input_id.trim().is_empty() {
        let mut id_buf = StackFmt::<160>::new();
        let _ = memory_write! {
            into: id_buf,
            format: format_args!("cms-{kind}-{effective_name}"),
        };
        id_buf.as_str().to_owned()
    } else {
        input_id.trim().to_owned()
    };
    Ok(ParsedFormField {
        key: key.to_owned(),
        section_key,
        section_title: sec_title.to_owned(),
        section_desc: sec_desc.to_owned(),
        effective_name: effective_name.clone(),
        field_def: ResourceFormFieldDefinition {
            key: ResourceFieldKey::new(key),
            kind: ResourceFieldKind::new(fkind),
            name: effective_name,
            input_id: effective_id,
            label_key: label.to_owned(),
            placeholder_key: placeholder.to_owned(),
            help_text_key: help_text.to_owned(),
            description_key: description.to_owned(),
            required: f.required != 0,
            rows: f.rows,
            secondary_name: sec_name.to_owned(),
            secondary_id: sec_id.to_owned(),
        },
        extras: FormFieldExtras {
            default_value: def_val.to_owned(),
            secondary_value: sec_val.to_owned(),
            options: opts,
        },
    })
}

fn apply_model_config(def: &mut effect_cms::definitions::ResourceDefinition, obj: &JsonValue) {
    if let Some(rm) = j_str(obj, "management_route_mode") {
        def.management_route_mode = ResourceManagementRouteMode::new(rm);
    }
    apply_display_dashboard_routes(def, obj);
    apply_list_and_detail_config(def, obj);
    apply_filters_actions_widgets(def, obj);
    apply_relations_seo_sitemap(def, obj);
}

fn apply_route_set_json(set: &mut ResourceRouteSet, obj: &JsonValue) {
    if let Some(s) = j_str(obj, "dashboard") {
        s.clone_into(&mut set.dashboard);
    }
    if let Some(s) = j_str(obj, "list") {
        s.clone_into(&mut set.list);
    }
    if let Some(s) = j_str(obj, "detail") {
        s.clone_into(&mut set.detail);
    }
    if let Some(s) = j_str(obj, "new") {
        s.clone_into(&mut set.new);
    }
    if let Some(s) = j_str(obj, "new_post") {
        s.clone_into(&mut set.new_post);
    }
    if let Some(s) = j_str(obj, "edit") {
        s.clone_into(&mut set.edit);
    }
    if let Some(s) = j_str(obj, "edit_post") {
        s.clone_into(&mut set.edit_post);
    }
    if let Some(s) = j_str(obj, "delete") {
        s.clone_into(&mut set.delete);
    }
}

fn apply_display_dashboard_routes(
    def: &mut effect_cms::definitions::ResourceDefinition,
    obj: &JsonValue,
) {
    if let Some(disp) = obj.get("display").and_then(j_as_obj) {
        if let Some(s) = j_str(disp, "dashboard_title_key") {
            s.clone_into(&mut def.display.dashboard_title_key);
        }
        if let Some(s) = j_str(disp, "dashboard_subtitle_key") {
            s.clone_into(&mut def.display.dashboard_subtitle_key);
        }
        if let Some(s) = j_str(disp, "list_title_key") {
            s.clone_into(&mut def.display.list_title_key);
        }
        if let Some(s) = j_str(disp, "list_subtitle_key") {
            s.clone_into(&mut def.display.list_subtitle_key);
        }
        if let Some(s) = j_str(disp, "new_title_key") {
            s.clone_into(&mut def.display.new_title_key);
        }
        if let Some(s) = j_str(disp, "edit_title_key") {
            s.clone_into(&mut def.display.edit_title_key);
        }
        if let Some(s) = j_str(disp, "detail_title_key") {
            s.clone_into(&mut def.display.detail_title_key);
        }
    }
    if let Some(dash) = obj.get("dashboard").and_then(j_as_obj) {
        if let Some(secs) = dash.get("sections").and_then(j_as_arr) {
            let built: Vec<ResourceDashboardSectionDefinition> = secs
                .iter()
                .filter_map(j_as_obj)
                .map(|m| ResourceDashboardSectionDefinition {
                    key: ResourceSectionKey::new(j_str_or_ref(m, "key", "metrics")),
                    title_key: j_str_or(m, "title_key", j_str_or_ref(m, "title", "")),
                    description_key: j_str_or(
                        m,
                        "description_key",
                        j_str_or_ref(m, "description", ""),
                    ),
                })
                .collect();
            def.dashboard.sections = SharedList::new(built);
        }
        if let Some(acts) = dash.get("actions").and_then(j_as_arr) {
            let built: Vec<ResourceDashboardActionDefinition> = acts
                .iter()
                .filter_map(j_as_obj)
                .map(|m| ResourceDashboardActionDefinition {
                    location: DashboardActionLocation::new(j_str_or_ref(m, "location", "header")),
                    label_key: j_str_or(m, "label_key", j_str_or_ref(m, "label", "")),
                    icon: j_str_or(m, "icon", ""),
                    route_slot: ResourceRouteSlot::new(j_str_or_ref(m, "route_slot", "")),
                    route_name: j_str_or(m, "route_name", ""),
                    filters: SharedList::default(),
                })
                .collect();
            def.dashboard_actions = SharedList::new(built);
        }
    }
    if let Some(mr) = obj.get("management_routes").and_then(j_as_obj) {
        apply_route_set_json(&mut def.management_routes, mr);
    }
    if let Some(pr) = obj.get("public_routes").and_then(j_as_obj) {
        apply_route_set_json(&mut def.public_routes, pr);
    }
}

fn apply_list_and_detail_config(
    def: &mut effect_cms::definitions::ResourceDefinition,
    obj: &JsonValue,
) {
    if let Some(list_obj) = obj.get("list").and_then(j_as_obj) {
        if let Some(layout) = j_str(list_obj, "layout") {
            def.list.layout = ResourceListLayout::new(layout);
        }
        if let Some(secs) = list_obj.get("sections").and_then(j_as_arr) {
            let built: Vec<ResourceListSectionDefinition> = secs
                .iter()
                .filter_map(|v| {
                    v.as_str()
                        .map(|s| ResourceListSectionDefinition {
                            key: ResourceSectionKey::new(s),
                            ..Default::default()
                        })
                        .or_else(|| {
                            j_as_obj(v).map(|_| ResourceListSectionDefinition {
                                key: ResourceSectionKey::new(j_str_or_ref(v, "key", "results")),
                                title_key: j_str_or(v, "title", ""),
                                description_key: j_str_or(v, "description", ""),
                            })
                        })
                })
                .collect();
            def.list.sections = SharedList::new(built);
        }
    }
    if let Some(det_obj) = obj.get("detail").and_then(j_as_obj)
        && let Some(secs) = det_obj.get("sections").and_then(j_as_arr)
    {
        let built: Vec<ResourceDetailSectionDefinition> = secs
            .iter()
            .filter_map(j_as_obj)
            .map(|m| {
                let fields = m.get("fields").and_then(j_as_arr).map_or_default(|arr| {
                    arr.iter()
                        .filter_map(j_as_obj)
                        .map(|f| {
                            let k = j_str_or_ref(f, "key", "");
                            ResourceDetailFieldDefinition {
                                key: ResourceFieldKey::new(k),
                                name: j_str_or(f, "name", k),
                                label_key: j_str_or(f, "label", k),
                            }
                        })
                        .collect::<Vec<_>>()
                });
                ResourceDetailSectionDefinition {
                    key: ResourceSectionKey::new(j_str_or_ref(m, "key", "overview")),
                    title_key: j_str_or(m, "title", ""),
                    description_key: j_str_or(m, "description", ""),
                    fields: SharedList::new(fields),
                }
            })
            .collect();
        def.detail.sections = SharedList::new(built);
    }
}

fn apply_filters_actions_widgets(
    def: &mut effect_cms::definitions::ResourceDefinition,
    obj: &JsonValue,
) {
    if let Some(filters) = obj.get("filters").and_then(j_as_arr) {
        let built: Vec<ResourceFilterDefinition> = filters
            .iter()
            .filter_map(j_as_obj)
            .map(|m| {
                let key = j_str_or_ref(m, "key", "");
                let allowed = m.get("allowed").and_then(j_as_arr).map_or_default(|a| {
                    a.iter()
                        .filter_map(|v| v.as_str().map(ResourceFilterValue::new))
                        .collect::<Vec<_>>()
                });
                let options = m.get("options").and_then(j_as_arr).map_or_default(|a| {
                    a.iter()
                        .filter_map(j_as_obj)
                        .map(|o| {
                            let val = j_str_or_ref(o, "value", "");
                            ResourceFilterOptionDefinition {
                                value: ResourceFilterValue::new(val),
                                label_key: j_str_or(o, "label", val),
                            }
                        })
                        .collect::<Vec<_>>()
                });
                ResourceFilterDefinition {
                    key: ResourceFilterKey::new(key),
                    param: j_str_or(m, "param", key),
                    mode: ResourceFilterMode::new(j_str_or_ref(m, "mode", "single")),
                    label_key: j_str_or(m, "label", key),
                    allowed: SharedList::new(allowed),
                    options: SharedList::new(options),
                    ..Default::default()
                }
            })
            .collect();
        def.filters = SharedList::new(built);
    }
    if let Some(actions) = obj.get("actions").and_then(j_as_arr) {
        let built: Vec<ResourceAction> = actions
            .iter()
            .filter_map(|v| v.as_str().map(ResourceAction::new))
            .collect();
        if !built.is_empty() {
            def.actions = SharedList::new(built);
        }
    }
    if let Some(widgets) = obj.get("widgets").and_then(j_as_arr) {
        let built: Vec<LocalizedWidgetVM> = widgets
            .iter()
            .filter_map(j_as_obj)
            .map(|m| LocalizedWidgetVM {
                widget_key: j_str_or(m, "widget_key", ""),
                scope: j_str_or(m, "scope", ""),
            })
            .collect();
        def.widgets = SharedList::new(built);
    }
}

fn apply_relations_seo_sitemap(
    def: &mut effect_cms::definitions::ResourceDefinition,
    obj: &JsonValue,
) {
    if let Some(rels) = obj.get("relations").and_then(j_as_arr) {
        def.relations = rels
            .iter()
            .filter_map(j_as_obj)
            .map(parse_relation_def)
            .collect();
    }
    if let Some(seo) = obj.get("seo").and_then(j_as_obj) {
        if let Some(pt) = j_str(seo, "page_type") {
            def.seo.page_type = SEOPageType::new(pt);
        }
        if let Some(b) = j_bool(seo, "indexable_list") {
            def.seo.indexable_list = b;
        }
        if let Some(b) = j_bool(seo, "indexable_filtered_list") {
            def.seo.indexable_filtered_list = b;
        }
        if let Some(b) = j_bool(seo, "indexable_detail") {
            def.seo.indexable_detail = b;
        }
    }
    if let Some(sm) = obj.get("sitemap").and_then(j_as_obj) {
        if let Some(b) = j_bool(sm, "enabled") {
            def.sitemap.enabled = b;
        }
        if let Some(rn) = j_str(sm, "route_name") {
            rn.clone_into(&mut def.sitemap.route_name);
        }
        if let Some(cf) = j_str(sm, "change_frequency") {
            def.sitemap.change_frequency = SitemapChangeFrequency::new(cf);
        }
        if let Some(p) = j_f64(sm, "priority") {
            def.sitemap.priority = p;
        }
    }
}

fn parse_relation_def(m: &JsonValue) -> ResourceRelationDefinition {
    let parse_keys = |arr: &[JsonValue]| -> Vec<ResourceRelationKeyDefinition> {
        arr.iter()
            .filter_map(j_as_obj)
            .map(|k| ResourceRelationKeyDefinition {
                source: ResourceFieldKey::new(j_str_or_ref(k, "source", "id")),
                target: ResourceFieldKey::new(j_str_or_ref(k, "target", "id")),
                r#type: j_str_or(k, "type", "string"),
            })
            .collect()
    };
    let keys = m
        .get("keys")
        .and_then(j_as_arr)
        .map_or_else(Vec::new, parse_keys);
    let targets = m.get("targets").and_then(j_as_arr).map_or_default(|arr| {
        arr.iter()
            .filter_map(j_as_obj)
            .map(|t| ResourceRelationTargetDefinition {
                scope: j_str_or(t, "scope", ""),
                tag: j_str_or(t, "tag", ""),
                target: ResourceKind::new(j_str_or_ref(t, "target", "")),
                keys: t
                    .get("keys")
                    .and_then(j_as_arr)
                    .map_or_else(Vec::new, parse_keys),
            })
            .collect()
    });
    let editor = m.get("editor").and_then(j_as_obj).map_or_default(|e| {
        ResourceRelationEditorDefinition {
            control: j_str_or(e, "control", ""),
            save_mode: j_str_or(e, "save_mode", "patch"),
            label_field: ResourceFieldKey::new(j_str_or_ref(e, "label_field", "")),
            order_field: ResourceFieldKey::new(j_str_or_ref(e, "order_field", "")),
            minimum: j_i64(e, "minimum"),
            maximum: j_i64(e, "maximum"),
            ..Default::default()
        }
    });
    let explicit_ops: Vec<String> = m.get("operations").and_then(j_as_arr).map_or_default(|arr| {
        arr.iter()
            .filter_map(|v| v.as_str().map(ToOwned::to_owned))
            .collect()
    });
    let operations = if explicit_ops.is_empty() {
        vec![
            "select".to_owned(),
            "link".to_owned(),
            "replace".to_owned(),
            "unlink".to_owned(),
            "reorder".to_owned(),
            "create_related".to_owned(),
        ]
    } else {
        explicit_ops
    };
    ResourceRelationDefinition {
        name: j_str_or(m, "name", ""),
        cardinality: j_str_or(m, "cardinality", "many_to_many"),
        target: ResourceKind::new(j_str_or_ref(m, "target", "")),
        discriminator: ResourceFieldKey::new(j_str_or_ref(m, "discriminator", "")),
        targets,
        keys,
        operations,
        editor,
        ..Default::default()
    }
}
