//! Thin C-ABI export of `crates/effect_cms` + `crates/effect_html`:
//! - Resource definition registration (`ResourceDefinition`, `ResourceFormSectionDefinition`,
//!   `ResourceRelationDefinition`, `ResourceSEODefinition`, `ResourceSitemapDefinition`)
//! - Populated Tier-1 `@ui-sdk/web` rendering (`render.rs`) + Tier-2 `SharedHtml` overrides
//! - Reverse `CmsCapabilityCall` async workflows strictly over `EventRing` + `effect! { run_with_frames; ... }`
//! - Complete `effect_cms` pure domain engines (`domain.rs`: content, attachments, media,
//!   localization, authoring, queries, relations, validation, temporal, SEO, sitemaps).

pub mod domain;
pub mod render;

use crate::abi::{
    MandrillCmsCapabilityKind, MandrillCmsFormFieldSpec, MandrillCmsResourceSpec, MandrillEvent,
    MandrillEventKind, MandrillStatus,
};
use crate::effect_ops::parse_json_value;
use crate::ffi::{BridgeResult, map_memory_status, read_utf8};
use crate::html::HtmlState;
use crate::runtime::MandrillRuntimeEnv;
use effect::memory::{MetadataLock, RunFrames};
use effect::{Exit, JsonValue, JsonWriter, JsonWriterPolicy, effect, effect_try_future};
use effect_cms::definitions::{
    LocalizedWidgetVM, ResourceAction, ResourceDetailFieldDefinition,
    ResourceDetailSectionDefinition, ResourceFieldKey, ResourceFieldKind, ResourceFilterDefinition,
    ResourceFilterKey, ResourceFilterMode, ResourceFilterOptionDefinition, ResourceFilterValue,
    ResourceFormFieldDefinition, ResourceFormSectionDefinition, ResourceKind, ResourceListLayout,
    ResourceListSectionDefinition, ResourceManagementRouteMode, ResourceRelationDefinition,
    ResourceRelationEditorDefinition, ResourceRelationKeyDefinition,
    ResourceRelationTargetDefinition, ResourceSectionKey, SEOPageType, SharedList,
    SitemapChangeFrequency,
};
use effect_html::SharedHtml;
use std::collections::BTreeMap;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use tokio::sync::oneshot;

const JSON_DEPTH: u32 = 32;

/// Stored resource metadata + `effect_cms::definitions::ResourceDefinition` + Tier-2 overrides.
#[derive(Clone)]
pub struct RegisteredResource {
    pub definition: effect_cms::definitions::ResourceDefinition,
    pub singular_label: String,
    pub plural_label: String,
    pub permission_prefix: String,
    pub default_page_size: u32,
    pub form_defaults: BTreeMap<String, FormFieldExtras>,
    pub typed_editors: BTreeMap<String, SharedHtml>,
    pub page_overrides: [Option<SharedHtml>; 4],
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
    resource_kind: String,
    payload: Vec<u8>,
    reply_tx: Option<oneshot::Sender<(MandrillStatus, Vec<u8>)>>,
}

/// Complete `effect_cms` state owned by `MandrillRuntimeInner`.
pub struct CmsState {
    env: Arc<MandrillRuntimeEnv>,
    html: Arc<HtmlState>,
    enabled: bool,
    resources: MetadataLock<BTreeMap<String, RegisteredResource>>,
    translations: MetadataLock<BTreeMap<String, BTreeMap<String, String>>>,
    layout: MetadataLock<Option<(String, String)>>,
    pending_calls: MetadataLock<BTreeMap<u64, PendingCapabilityCall>>,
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

struct CapabilityTaskArgs {
    env: Arc<MandrillRuntimeEnv>,
    frames: RunFrames,
    op_id: u64,
    call_id: u64,
    call_kind: MandrillCmsCapabilityKind,
    trace_hi: u64,
    trace_lo: u64,
    rx: oneshot::Receiver<(MandrillStatus, Vec<u8>)>,
}

impl CmsState {
    #[must_use]
    pub const fn new(env: Arc<MandrillRuntimeEnv>, html: Arc<HtmlState>, cms_bytes: u64) -> Self {
        Self {
            env,
            html,
            enabled: cms_bytes > 0,
            resources: MetadataLock::new(BTreeMap::new()),
            translations: MetadataLock::new(BTreeMap::new()),
            layout: MetadataLock::new(None),
            pending_calls: MetadataLock::new(BTreeMap::new()),
            next_call_id: AtomicU64::new(1),
        }
    }

    pub fn shutdown(&self) {
        self.pending_calls.with(|m| {
            for (_, mut call) in core::mem::take(m) {
                if let Some(tx) = call.reply_tx.take() {
                    let _ = tx.send((MandrillStatus::Closed, Vec::new()));
                }
            }
        });
        self.resources.with(BTreeMap::clear);
        self.translations.with(BTreeMap::clear);
        self.layout.with(|slot| *slot = None);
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
        self.resources.with(|m| {
            m.get(kind)
                .cloned()
                .ok_or((MandrillStatus::NotFound, "unknown CMS resource kind"))
        })
    }

    pub fn all_definitions(&self) -> Vec<effect_cms::definitions::ResourceDefinition> {
        self.resources
            .with(|m| m.values().map(|r| r.definition.clone()).collect())
    }

    pub fn document_layout(&self) -> Option<(String, String)> {
        self.layout.with(|slot| slot.clone())
    }

    /// Translate `key` strictly from caller-supplied `translations` (zero hardcoded English table).
    #[must_use]
    pub fn translate(&self, locale: &str, key: &str) -> String {
        let loc = locale.trim();
        self.translations.with(|m| {
            if !loc.is_empty() {
                if let Some(v) = m.get(loc).and_then(|t| t.get(key)) {
                    return v.clone();
                }
                if let Some((base, _)) = loc.split_once(['-', '_'])
                    && let Some(v) = m.get(base).and_then(|t| t.get(key))
                {
                    return v.clone();
                }
            }
            if let Some(v) = m.get("").and_then(|t| t.get(key)) {
                return v.clone();
            }
            key.to_owned()
        })
    }

    /// Register a CMS resource definition.
    ///
    /// # Safety
    /// `spec` must point to a valid `MandrillCmsResourceSpec`.
    pub unsafe fn register_resource(&self, spec: &MandrillCmsResourceSpec) -> BridgeResult<()> {
        self.require_enabled()?;
        // SAFETY: caller guarantees valid slices in `spec`.
        let kind = unsafe { read_utf8(spec.kind.data, spec.kind.length) }
            .map_err(|st| (st, "invalid resource kind"))?
            .trim()
            .to_owned();
        if kind.is_empty() {
            return Err((MandrillStatus::InvalidArg, "CMS resource kind must not be empty"));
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
        let mut def = effect_cms::definitions::ResourceDefinition {
            kind: ResourceKind::new(kind.clone()),
            ..Default::default()
        };
        def.display.list_title_key.clone_from(&plural);
        def.display.detail_title_key.clone_from(&singular);
        def.display.new_title_key = format!("New {singular}");
        def.display.edit_title_key = format!("Edit {singular}");
        def.actions = SharedList::new(vec![
            ResourceAction::new("create"),
            ResourceAction::new("update"),
            ResourceAction::new("delete"),
        ]);
        if (spec.flags & 0b0100) != 0 {
            def.seo.indexable_list = true;
            def.seo.indexable_detail = true;
            def.sitemap.enabled = true;
            def.sitemap.route_name = format!("/sitemap-{kind}.xml");
        }
        let rec = RegisteredResource {
            definition: def,
            singular_label: singular,
            plural_label: plural,
            permission_prefix: perm_prefix,
            default_page_size: spec.default_page_size.max(1),
            form_defaults: BTreeMap::new(),
            typed_editors: BTreeMap::new(),
            page_overrides: [None, None, None, None],
        };
        self.resources.with(|m| {
            let _ = m.insert(kind, rec);
        });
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
        let mut sections_order: Vec<String> = Vec::new();
        let mut sections_map: BTreeMap<String, (String, String, Vec<ResourceFormFieldDefinition>)> =
            BTreeMap::new();
        let mut extras: BTreeMap<String, FormFieldExtras> = BTreeMap::new();
        let mut inline_editors: BTreeMap<String, SharedHtml> = BTreeMap::new();

        for f in fields {
            // SAFETY: caller guarantees valid slices inside each `MandrillCmsFormFieldSpec`.
            let parsed = unsafe { parse_form_field_spec(kind, f)? };
            if f.editor_sink_id > 0 {
                let html_str = self.take_sink_html(f.editor_sink_id)?;
                let _ = inline_editors
                    .insert(parsed.key.clone(), SharedHtml::from_trusted_owned(html_str));
            }
            if !sections_map.contains_key(&parsed.section_key) {
                sections_order.push(parsed.section_key.clone());
                let _ = sections_map.insert(
                    parsed.section_key.clone(),
                    (parsed.section_title, parsed.section_desc, Vec::new()),
                );
            }
            if let Some(entry) = sections_map.get_mut(&parsed.section_key) {
                entry.2.push(parsed.field_def);
            }
            let _ = extras.insert(parsed.effective_name, parsed.extras);
        }

        let built_sections: Vec<ResourceFormSectionDefinition> = sections_order
            .into_iter()
            .filter_map(|sk| {
                let (title, desc, flds) = sections_map.remove(&sk)?;
                Some(ResourceFormSectionDefinition {
                    key: ResourceSectionKey::new(sk),
                    title_key: title,
                    description_key: desc,
                    fields: SharedList::new(flds),
                })
            })
            .collect();

        self.resources.with(|m| {
            let rec = m
                .get_mut(kind)
                .ok_or((MandrillStatus::NotFound, "unknown CMS resource kind"))?;
            rec.definition.form.sections = SharedList::new(built_sections);
            rec.form_defaults = extras;
            for (k, v) in inline_editors {
                let _ = rec.typed_editors.insert(k, v);
            }
            Ok(())
        })
    }

    /// Configure full `contentmgmt2` model & relation declarations from typed JSON (`effect::JsonValue`).
    pub fn configure_resource_model(&self, kind: &str, model_json: &str) -> BridgeResult<()> {
        self.require_enabled()?;
        let val = parse_json_value(model_json, JSON_DEPTH)
            .map_err(|st| (st, "invalid resource model JSON"))?;
        let obj = j_as_obj(&val).ok_or((MandrillStatus::InvalidArg, "model JSON must be object"))?;

        self.resources.with(|m| {
            let rec = m
                .get_mut(kind)
                .ok_or((MandrillStatus::NotFound, "unknown CMS resource kind"))?;
            apply_model_config(&mut rec.definition, obj);
            Ok(())
        })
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
        self.resources.with(|m| {
            let rec = m
                .get_mut(kind)
                .ok_or((MandrillStatus::NotFound, "unknown CMS resource kind"))?;
            let _ = rec.typed_editors.insert(field_key.to_owned(), shared);
            Ok(())
        })
    }

    pub fn set_translations(&self, locale: &str, entries: &[(String, String)]) -> BridgeResult<()> {
        self.require_enabled()?;
        self.translations.with(|m| {
            let table = m.entry(locale.trim().to_owned()).or_default();
            for (k, v) in entries {
                let _ = table.insert(k.clone(), v.clone());
            }
        });
        Ok(())
    }

    #[must_use]
    pub fn list_synced_permissions(&self) -> String {
        self.resources.with(|m| {
            let mut perms: Vec<String> = Vec::new();
            for rec in m.values() {
                if rec.permission_prefix.is_empty() {
                    continue;
                }
                for suffix in ["view", "create", "edit", "delete"] {
                    perms.push(format!("{}:{suffix}", rec.permission_prefix));
                }
            }
            perms.join("\n")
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
        self.resources.with(|m| {
            let rec = m
                .get_mut(kind)
                .ok_or((MandrillStatus::NotFound, "unknown CMS resource kind"))?;
            if let Some(slot) = rec.page_overrides.get_mut(idx) {
                *slot = Some(shared);
            }
            Ok(())
        })
    }

    pub fn clear_page_override(&self, kind: &str, page_kind: u32) -> BridgeResult<()> {
        self.require_enabled()?;
        let idx = page_kind_index(page_kind)?;
        self.resources.with(|m| {
            let rec = m
                .get_mut(kind)
                .ok_or((MandrillStatus::NotFound, "unknown CMS resource kind"))?;
            if let Some(slot) = rec.page_overrides.get_mut(idx) {
                *slot = None;
            }
            Ok(())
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
        self.pending_calls.with(|m| {
            let call = m
                .get(&call_id)
                .ok_or((MandrillStatus::NotFound, "unknown CMS capability call_id"))?;
            Ok((
                call.call_kind as u32,
                call.resource_kind.clone(),
                call.payload.clone(),
            ))
        })
    }

    pub fn complete_capability_call(
        &self,
        call_id: u64,
        status: i32,
        payload: &[u8],
    ) -> BridgeResult<()> {
        self.require_enabled()?;
        let st = status_from_i32(status);
        let tx = self.pending_calls.with(|m| {
            let call = m
                .remove(&call_id)
                .ok_or((MandrillStatus::NotFound, "unknown CMS capability call_id"))?;
            Ok::<_, (MandrillStatus, &'static str)>(call.reply_tx)
        })?;
        if let Some(sender) = tx {
            let _ = sender.send((st, payload.to_vec()));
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

    async fn run_capability_workflow_task(
        self: Arc<Self>,
        args: CapabilityTaskArgs,
        on_settled: impl FnOnce(&Self, Vec<u8>) -> BridgeResult<String> + Send + 'static,
    ) {
        let CapabilityTaskArgs {
            env,
            frames,
            op_id,
            call_id,
            call_kind,
            trace_hi,
            trace_lo,
            rx,
        } = args;
        let env_for_eff = Arc::clone(&env);
        let cms_for_eff = Arc::clone(&self);
        let prog = effect_try_future! {
            once;
            body: move |cancel| async move {
                env_for_eff
                    .event_ring
                    .push_async(MandrillEvent {
                        kind: MandrillEventKind::CmsCapabilityCall as u32,
                        status: MandrillStatus::Ok.as_i32(),
                        op_id,
                        resource_id: call_id,
                        aux_id: u64::from(call_kind as u32),
                        trace_id_hi: trace_hi,
                        trace_id_lo: trace_lo,
                        ..MandrillEvent::empty()
                    })
                    .await?;
                let (st, settled) = tokio::select! {
                    biased;
                    _ = cancel.cancelled() => return Err(MandrillStatus::Cancelled),
                    res = rx => res.map_err(|_| MandrillStatus::Cancelled)?,
                };
                if st != MandrillStatus::Ok {
                    return Err(st);
                }
                on_settled(&cms_for_eff, settled).map_err(|(s, _)| s)
            },
            on_error: core::convert::identity,
        };
        let exit = effect! {
            run_with_frames;
            program: prog,
            environment: Arc::clone(&env),
            frames: frames,
        }
        .await;
        // ACL2 Domain 10: guarantee 0 orphaned `pending_calls` on push failure or cancellation.
        self.pending_calls.with(|m| {
            let _ = m.remove(&call_id);
        });
        let ev = cms_reply_event_from_exit(&env, op_id, trace_hi, trace_lo, exit);
        let pinned_id = if ev.status == MandrillStatus::Ok.as_i32() {
            ev.resource_id
        } else {
            0
        };
        if env.event_ring.push_async(ev).await.is_err() && pinned_id > 0 {
            let _ = env.payloads.release(pinned_id);
        }
    }

    fn spawn_capability_workflow(
        self: &Arc<Self>,
        op_id: u64,
        call_kind: MandrillCmsCapabilityKind,
        resource_kind: String,
        cap_payload: Vec<u8>,
        on_settled: impl FnOnce(&Self, Vec<u8>) -> BridgeResult<String> + Send + 'static,
    ) -> BridgeResult<()> {
        if self.env.is_shutdown_requested() {
            return Err((MandrillStatus::Closed, "runtime shutdown requested"));
        }
        let env = Arc::clone(&self.env);
        let cms = Arc::clone(self);
        let frames = self
            .env
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "RunFrames clone refused"))?;
        let call_id = self.next_call_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel::<(MandrillStatus, Vec<u8>)>();
        self.pending_calls.with(|m| {
            let _ = m.insert(
                call_id,
                PendingCapabilityCall {
                    call_kind,
                    resource_kind,
                    payload: cap_payload,
                    reply_tx: Some(tx),
                },
            );
        });

        let (trace_hi, trace_lo, span_id) = self.env.current_trace_ids();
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
            cms.run_capability_workflow_task(
                CapabilityTaskArgs {
                    env,
                    frames,
                    op_id,
                    call_id,
                    call_kind,
                    trace_hi,
                    trace_lo,
                    rx,
                },
                on_settled,
            ),
        );
        if let Err(err) = spawned {
            self.pending_calls.with(|m| {
                let _ = m.remove(&call_id);
            });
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
            format!("{page_title} — {site_name}")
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
// Typed `effect::JsonValue` + `effect::JsonWriter` Helpers (ZERO `serde_json`!)
// ---------------------------------------------------------------------------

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
        Exit::Die(_) | Exit::FinalizationFailed(_) => err_ev(MandrillStatus::InternalDefect),
    }
}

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

pub fn json_obj(map: BTreeMap<String, JsonValue>) -> JsonValue {
    JsonValue::Object(map.into_iter().collect())
}

pub fn j_as_arr(v: &JsonValue) -> Option<&[JsonValue]> {
    v.as_array().map(Vec::as_slice)
}

pub fn j_str<'a>(obj: &'a JsonValue, key: &str) -> Option<&'a str> {
    obj.get(key).and_then(JsonValue::as_str)
}

pub fn j_str_or(obj: &JsonValue, key: &str, default: &str) -> String {
    j_str(obj, key).map_or_else(|| default.to_owned(), ToOwned::to_owned)
}

pub fn j_bool(obj: &JsonValue, key: &str) -> Option<bool> {
    obj.get(key).and_then(JsonValue::as_bool)
}

pub fn j_i64(obj: &JsonValue, key: &str) -> Option<i64> {
    obj.get(key).and_then(JsonValue::as_i64)
}

pub fn j_f64(obj: &JsonValue, key: &str) -> Option<f64> {
    obj.get(key).and_then(JsonValue::as_f64)
}

pub fn write_json_value_to_string(value: &JsonValue) -> BridgeResult<String> {
    let policy = JsonWriterPolicy {
        bytes: NonZeroUsize::MIN.saturating_add(4 * 1024 * 1024 - 1),
        depth: NonZeroUsize::MIN.saturating_add(63),
    };
    let mut writer = JsonWriter::new(policy);
    writer
        .tree(value)
        .map_err(|_| (MandrillStatus::InternalDefect, "JsonWriter write error"))?;
    let bytes = writer
        .finish()
        .map_err(|_| (MandrillStatus::InternalDefect, "JsonWriter finish failed"))?;
    String::from_utf8(bytes)
        .map_err(|_| (MandrillStatus::InternalDefect, "JsonWriter non-UTF-8 output"))
}

fn inject_request_meta(
    raw_json: &str,
    locale: &str,
    base_path: &str,
    csrf_token: &str,
    manage_view: bool,
) -> BridgeResult<String> {
    let mut val = parse_json_value(raw_json, JSON_DEPTH)
        .unwrap_or_else(|_| json_obj(BTreeMap::new()));
    if let JsonValue::Object(ref mut map) = val {
        if !locale.is_empty() && !map.contains_key("locale") {
            let _ = map.insert("locale".to_owned(), JsonValue::String(locale.to_owned()));
        }
        if !base_path.is_empty() && !map.contains_key("base_path") {
            let _ = map.insert("base_path".to_owned(), JsonValue::String(base_path.to_owned()));
        }
        if !csrf_token.is_empty() && !map.contains_key("csrf_token") {
            let _ = map.insert(
                "csrf_token".to_owned(),
                JsonValue::String(csrf_token.to_owned()),
            );
        }
        if !map.contains_key("manage_view") {
            let _ = map.insert("manage_view".to_owned(), JsonValue::Bool(manage_view));
        }
    }
    write_json_value_to_string(&val)
}

const fn page_kind_index(page_kind: u32) -> BridgeResult<usize> {
    match page_kind {
        0 => Ok(0),
        1 => Ok(1),
        2 => Ok(2),
        3 => Ok(3),
        _ => Err((MandrillStatus::InvalidArg, "invalid CMS page_kind (expected 0..=3)")),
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

unsafe fn parse_form_field_spec(
    kind: &str,
    f: &MandrillCmsFormFieldSpec,
) -> BridgeResult<ParsedFormField> {
    // SAFETY: caller guarantees valid slices in `MandrillCmsFormFieldSpec`.
    let sec_key = unsafe { read_utf8(f.section_key.data, f.section_key.length) }
        .map_err(|st| (st, "invalid section_key"))?;
    // SAFETY: valid slice.
    let sec_title = unsafe { read_utf8(f.section_title.data, f.section_title.length) }
        .map_err(|st| (st, "invalid section_title"))?;
    // SAFETY: valid slice.
    let sec_desc = unsafe { read_utf8(f.section_description.data, f.section_description.length) }
        .map_err(|st| (st, "invalid section_description"))?;
    // SAFETY: valid slice.
    let key = unsafe { read_utf8(f.key.data, f.key.length) }
        .map_err(|st| (st, "invalid field key"))?;
    // SAFETY: valid slice.
    let fkind = unsafe { read_utf8(f.field_kind.data, f.field_kind.length) }
        .map_err(|st| (st, "invalid field_kind"))?;
    // SAFETY: valid slice.
    let name = unsafe { read_utf8(f.name.data, f.name.length) }
        .map_err(|st| (st, "invalid field name"))?;
    // SAFETY: valid slice.
    let input_id = unsafe { read_utf8(f.input_id.data, f.input_id.length) }
        .map_err(|st| (st, "invalid input_id"))?;
    // SAFETY: valid slice.
    let label = unsafe { read_utf8(f.label.data, f.label.length) }
        .map_err(|st| (st, "invalid label"))?;
    // SAFETY: valid slice.
    let placeholder = unsafe { read_utf8(f.placeholder.data, f.placeholder.length) }
        .map_err(|st| (st, "invalid placeholder"))?;
    // SAFETY: valid slice.
    let help_text = unsafe { read_utf8(f.help_text.data, f.help_text.length) }
        .map_err(|st| (st, "invalid help_text"))?;
    // SAFETY: valid slice.
    let description = unsafe { read_utf8(f.description.data, f.description.length) }
        .map_err(|st| (st, "invalid description"))?;
    // SAFETY: valid slice.
    let sec_name = unsafe { read_utf8(f.secondary_name.data, f.secondary_name.length) }
        .map_err(|st| (st, "invalid secondary_name"))?;
    // SAFETY: valid slice.
    let sec_id = unsafe { read_utf8(f.secondary_id.data, f.secondary_id.length) }
        .map_err(|st| (st, "invalid secondary_id"))?;
    // SAFETY: valid slice.
    let def_val = unsafe { read_utf8(f.default_value.data, f.default_value.length) }
        .map_err(|st| (st, "invalid default_value"))?;
    // SAFETY: valid slice.
    let sec_val = unsafe { read_utf8(f.secondary_value.data, f.secondary_value.length) }
        .map_err(|st| (st, "invalid secondary_value"))?;

    let mut opts: Vec<(String, String)> = Vec::new();
    if f.options_len > 0 && !f.options_ptr.is_null() {
        // SAFETY: caller guarantees `options_ptr..options_len` is valid.
        let slice = unsafe { core::slice::from_raw_parts(f.options_ptr, f.options_len) };
        for pair in slice {
            // SAFETY: valid slices in header pair.
            let ov = unsafe { read_utf8(pair.name.data, pair.name.length) }
                .map_err(|st| (st, "invalid option value"))?;
            // SAFETY: valid slices in header pair.
            let ol = unsafe { read_utf8(pair.value.data, pair.value.length) }
                .map_err(|st| (st, "invalid option label"))?;
            opts.push((ov.to_owned(), ol.to_owned()));
        }
    }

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
        format!("cms-{kind}-{effective_name}")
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

fn apply_model_config(
    def: &mut effect_cms::definitions::ResourceDefinition,
    obj: &JsonValue,
) {
    if let Some(rm) = j_str(obj, "management_route_mode") {
        def.management_route_mode = ResourceManagementRouteMode::new(rm);
    }
    apply_list_and_detail_config(def, obj);
    apply_filters_actions_widgets(def, obj);
    apply_relations_seo_sitemap(def, obj);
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
                                key: ResourceSectionKey::new(j_str_or(v, "key", "results")),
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
                            let k = j_str_or(f, "key", "");
                            ResourceDetailFieldDefinition {
                                key: ResourceFieldKey::new(k.as_str()),
                                name: j_str_or(f, "name", &k),
                                label_key: j_str_or(f, "label", &k),
                            }
                        })
                        .collect::<Vec<_>>()
                });
                ResourceDetailSectionDefinition {
                    key: ResourceSectionKey::new(j_str_or(m, "key", "overview")),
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
                let key = j_str_or(m, "key", "");
                let allowed = m.get("allowed").and_then(j_as_arr).map_or_default(|a| {
                    a.iter()
                        .filter_map(|v| v.as_str().map(ResourceFilterValue::new))
                        .collect::<Vec<_>>()
                });
                let options = m.get("options").and_then(j_as_arr).map_or_default(|a| {
                    a.iter()
                        .filter_map(j_as_obj)
                        .map(|o| {
                            let val = j_str_or(o, "value", "");
                            ResourceFilterOptionDefinition {
                                value: ResourceFilterValue::new(val.as_str()),
                                label_key: j_str_or(o, "label", &val),
                            }
                        })
                        .collect::<Vec<_>>()
                });
                ResourceFilterDefinition {
                    key: ResourceFilterKey::new(key.as_str()),
                    param: j_str_or(m, "param", &key),
                    mode: ResourceFilterMode::new(j_str_or(m, "mode", "single")),
                    label_key: j_str_or(m, "label", &key),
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
                source: ResourceFieldKey::new(j_str_or(k, "source", "id")),
                target: ResourceFieldKey::new(j_str_or(k, "target", "id")),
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
                target: ResourceKind::new(j_str_or(t, "target", "")),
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
            label_field: ResourceFieldKey::new(j_str_or(e, "label_field", "")),
            minimum: j_i64(e, "minimum"),
            maximum: j_i64(e, "maximum"),
            ..Default::default()
        }
    });
    ResourceRelationDefinition {
        name: j_str_or(m, "name", ""),
        cardinality: j_str_or(m, "cardinality", "many_to_many"),
        target: ResourceKind::new(j_str_or(m, "target", "")),
        discriminator: ResourceFieldKey::new(j_str_or(m, "discriminator", "")),
        targets,
        keys,
        editor,
        ..Default::default()
    }
}
