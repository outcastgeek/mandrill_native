//! `crates/effect_cms` + `crates/effect_html` subsystem funded by `REGION_CMS`.
//!
//! Strictly 100% `maud`-free and zero hardcoded HTML, organized into four focused submodules:
//! - [`mod@self`] (`mod.rs`): `CmsSubsystemState`, resource & full `ResourceDefinition` registry,
//!   translation table, layout/per-page `SharedHtml` overrides, and Zero-Foreign-Thread Reverse
//!   `CmsCapabilityCall` engine over `EventRing`.
//! - [`schema`]: binary C-ABI form-field schema ingestion (`MandrillCmsFormFieldSpec`) and full
//!   `contentmgmt2` `ResourceDefinition` + validated `ResourceRelationDescriptor` configuration.
//! - [`render`]: populated Tier-1/Tier-2/Tier-3 `effect_cms::resourcepages` renderers (list,
//!   detail, form with live values/errors/actions/`LocalizedTabs`/`MediaAttachmentManager`/
//!   `relation_control`/media workbench, dashboard, and Datastar live search/pagination SSE).
//! - [`domain`]: `content` formats & shortcodes, `attachments` & `contentmedia`, `localization`
//!   drafts & W13 `authoring` translation, `queries`/`validation`/`commands` actions & relations,
//!   full `seo` (JSON-LD, filtered SEO, sitemap entries & index), and `temporal` durations/status.

pub(crate) mod domain;
pub(crate) mod render;
pub(crate) mod schema;

pub(crate) use schema::parse_form_sections_abi;

use crate::abi::{
    MandrillCmsCapabilityKind, MandrillCmsResourceSpec, MandrillEvent, MandrillEventKind,
    MandrillStatus,
};
use crate::event_ring::EventRing;
use effect::Cancellation;
use effect::memory::MemoryError;
use effect_cms::definitions::{
    DefinitionRegistry, ResourceDefinition, ResourceKind, ResourceRelationDescriptor,
};
use effect_cms::forms::ResourceFormSectionVM;
use effect_cms::localization::TranslateKeyFunc;
use effect_cms::resourcepages::{
    ResourcePageLayoutProps, ResourcePageLayoutRenderer, ResourceRenderContext,
};
use effect_cms::seo::Hreflang;
use effect_html::{SharedHtml, html};
use effect_server::Request;
use effect_server::native::axum::body::Body;
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use tokio::sync::oneshot;

/// Resource flag bit 0: localized authoring enabled.
pub const CMS_FLAG_LOCALIZED: u32 = 1 << 0;
/// Resource flag bit 1: media attachments enabled.
pub const CMS_FLAG_ATTACHMENTS: u32 = 1 << 1;
/// Resource flag bit 2: public SEO & sitemap enabled.
pub const CMS_FLAG_PUBLIC_SEO: u32 = 1 << 2;
/// Mask of all defined [`MandrillCmsResourceSpec::flags`] bits.
pub(crate) const CMS_KNOWN_FLAGS_MASK: u32 =
    CMS_FLAG_LOCALIZED | CMS_FLAG_ATTACHMENTS | CMS_FLAG_PUBLIC_SEO;

/// Owned CMS resource registration parsed from [`MandrillCmsResourceSpec`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OwnedCmsResourceSpec {
    /// Stable resource kind identifier (e.g., `"articles"`).
    pub(crate) kind: String,
    /// Singular display label.
    pub(crate) singular_label: String,
    /// Plural display label.
    pub(crate) plural_label: String,
    /// Synced permission prefix (e.g., `"cms:articles"`).
    pub(crate) permission_prefix: String,
    /// Explicit positive default page size (never silently clamped).
    pub(crate) default_page_size: u32,
    /// Validated feature flags (`CMS_FLAG_*`).
    pub(crate) flags: u32,
}

impl OwnedCmsResourceSpec {
    /// Parse and strictly validate a C-ABI [`MandrillCmsResourceSpec`].
    ///
    /// # Safety
    /// All embedded `BorrowedSlice<u8>` fields must remain readable for the duration of this call.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] or [`MandrillStatus::InvalidConfig`] on invalid UTF-8,
    /// blank required fields, `default_page_size == 0`, or unknown flag bits.
    pub(crate) unsafe fn from_abi(raw: &MandrillCmsResourceSpec) -> Result<Self, MandrillStatus> {
        if raw.default_page_size == 0 || (raw.flags & !CMS_KNOWN_FLAGS_MASK) != 0 {
            return Err(MandrillStatus::InvalidConfig);
        }
        // SAFETY: caller guarantees embedded slices remain readable for this call.
        let kind_bytes = unsafe { raw.kind.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
        let singular_bytes =
            unsafe { raw.singular_label.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
        let plural_bytes =
            unsafe { raw.plural_label.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
        let perm_bytes =
            unsafe { raw.permission_prefix.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;

        let kind = core::str::from_utf8(kind_bytes)
            .map_err(|_| MandrillStatus::InvalidArg)?
            .trim()
            .to_owned();
        let singular_label = core::str::from_utf8(singular_bytes)
            .map_err(|_| MandrillStatus::InvalidArg)?
            .trim()
            .to_owned();
        let plural_label = core::str::from_utf8(plural_bytes)
            .map_err(|_| MandrillStatus::InvalidArg)?
            .trim()
            .to_owned();
        let permission_prefix = core::str::from_utf8(perm_bytes)
            .map_err(|_| MandrillStatus::InvalidArg)?
            .trim()
            .to_owned();

        if kind.is_empty()
            || singular_label.is_empty()
            || plural_label.is_empty()
            || permission_prefix.is_empty()
        {
            return Err(MandrillStatus::InvalidArg);
        }

        Ok(Self {
            kind,
            singular_label,
            plural_label,
            permission_prefix,
            default_page_size: raw.default_page_size,
            flags: raw.flags,
        })
    }

    /// Derive the 4 canonical RBAC permissions synced into `identity_rs` (`view/create/edit/delete`).
    #[must_use]
    pub(crate) fn synced_permissions(&self) -> [String; 4] {
        [
            format!("{}:view", self.permission_prefix),
            format!("{}:create", self.permission_prefix),
            format!("{}:edit", self.permission_prefix),
            format!("{}:delete", self.permission_prefix),
        ]
    }
}

/// Canonical CMS resource page kind for per-page `SharedHtml` overrides.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum CmsPageKind {
    /// Resource collection list page.
    List,
    /// Single resource detail page.
    Detail,
    /// Resource create/edit form page.
    Form,
    /// Management dashboard overview page.
    Dashboard,
}

impl CmsPageKind {
    /// Decode a C-ABI `u32` page kind code (`0=List, 1=Detail, 2=Form, 3=Dashboard`).
    #[must_use]
    pub(crate) const fn from_u32(code: u32) -> Option<Self> {
        match code {
            0 => Some(Self::List),
            1 => Some(Self::Detail),
            2 => Some(Self::Form),
            3 => Some(Self::Dashboard),
            _ => None,
        }
    }
}

/// Typed sitemap URL entry input for XML sitemap generation.
#[derive(Clone, Debug, PartialEq)]
pub struct CmsSitemapEntryInput {
    /// Canonical absolute URL (`http://` or `https://`).
    pub(crate) loc: String,
    /// Optional calendar date (`YYYY-MM-DD`) or RFC 3339 timestamp normalized via `effect_cms::seo`.
    pub(crate) lastmod: Option<String>,
    /// Optional change frequency (`always`/`hourly`/`daily`/`weekly`/`monthly`/`yearly`/`never`).
    pub(crate) changefreq: Option<String>,
    /// Optional sitemap priority strictly within `0.0..=1.0`.
    pub(crate) priority: Option<f64>,
    /// Optional `xhtml:link` hreflang alternates for this URL.
    pub(crate) alternates: Vec<Hreflang>,
}

/// In-flight reverse CMS capability call awaiting settlement from an SBCL `sb-thread` worker.
struct PendingCapabilityCall {
    /// Capability kind delivered via `MandrillEvent::aux_id`.
    call_kind: MandrillCmsCapabilityKind,
    /// Resource kind associated with this capability call.
    resource_kind: String,
    /// Pinned framed request payload keeping `MandrillEvent::payload_ptr` valid until settlement.
    framed_payload: Box<[u8]>,
    /// Raw caller payload bytes for structured inspection by `pending_capability_details`.
    raw_payload: Vec<u8>,
    /// Oneshot responder unblocking the awaiting Tokio CMS workflow.
    responder: oneshot::Sender<(MandrillStatus, Vec<u8>)>,
}

/// Drop guard removing a cancelled/dropped pending capability call so zero entries leak.
struct PendingCallGuard {
    state: Arc<CmsSubsystemState>,
    call_id: u64,
    armed: bool,
}

impl Drop for PendingCallGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = self
                .state
                .pending_calls
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .remove(&self.call_id);
        }
    }
}

/// `effect_cms` + `effect_html` subsystem state funded by `REGION_CMS`.
pub struct CmsSubsystemState {
    /// Whether `REGION_CMS` was budgeted (`cms_bytes > 0`).
    enabled: bool,
    /// Set during `clear_all()` to reject new registrations and capability calls.
    closed: AtomicBool,
    /// Monotonic non-zero call ID generator for reverse `CmsCapabilityCall` dispatch.
    next_call_id: AtomicU64,
    /// Registered resource specs keyed by `kind`.
    pub(crate) resources: Mutex<HashMap<String, OwnedCmsResourceSpec>>,
    /// Registration order preserved for deterministic permission/sitemap iteration.
    pub(crate) resource_order: Mutex<Vec<String>>,
    /// Full `contentmgmt2` `ResourceDefinition` per registered resource kind.
    pub(crate) definitions: Mutex<HashMap<String, ResourceDefinition>>,
    /// Checked `ResourceRelationDescriptor` map keyed by `(source_kind, relation_name)`.
    pub(crate) relation_descriptors: Mutex<HashMap<(String, String), ResourceRelationDescriptor>>,
    /// Per-resource declared form sections and chosen field widgets keyed by `kind`.
    pub(crate) form_sections: Mutex<HashMap<String, Vec<ResourceFormSectionVM>>>,
    /// Registered translation catalog keyed by `(locale, message_key) -> translated_text`.
    pub(crate) translations: Mutex<HashMap<(String, String), String>>,
    /// Optional outer page layout wrapping canonical or overridden `SharedHtml` pages.
    pub(crate) layout_override: Mutex<Option<ResourcePageLayoutRenderer>>,
    /// Optional per-`(resource_kind, CmsPageKind)` `SharedHtml` overrides.
    pub(crate) page_overrides: Mutex<HashMap<(String, CmsPageKind), SharedHtml>>,
    /// Active reverse capability calls awaiting SBCL `sb-thread` completion.
    pending_calls: Mutex<HashMap<u64, PendingCapabilityCall>>,
}

impl CmsSubsystemState {
    /// Construct a new CMS subsystem state (`enabled == (cfg.cms_bytes > 0)`).
    #[must_use]
    pub(crate) fn new(enabled: bool) -> Self {
        Self {
            enabled,
            closed: AtomicBool::new(false),
            next_call_id: AtomicU64::new(1),
            resources: Mutex::new(HashMap::new()),
            resource_order: Mutex::new(Vec::new()),
            definitions: Mutex::new(HashMap::new()),
            relation_descriptors: Mutex::new(HashMap::new()),
            form_sections: Mutex::new(HashMap::new()),
            translations: Mutex::new(HashMap::new()),
            layout_override: Mutex::new(None),
            page_overrides: Mutex::new(HashMap::new()),
            pending_calls: Mutex::new(HashMap::new()),
        }
    }

    /// Whether the CMS subsystem is enabled by consumer budget configuration.
    #[must_use]
    pub(crate) const fn is_enabled(&self) -> bool {
        self.enabled
    }

    /// Validate enabled and open invariants before admitting work.
    pub(crate) fn check_active(&self) -> Result<(), MandrillStatus> {
        if !self.enabled {
            return Err(MandrillStatus::SubsystemDisabled);
        }
        if self.closed.load(Ordering::Acquire) {
            return Err(MandrillStatus::Closed);
        }
        Ok(())
    }

    /// Register a CMS resource spec and its synced permission prefix (`<prefix>:view/create/edit/delete`).
    ///
    /// # Errors
    /// Returns [`MandrillStatus::Conflict`] if `spec.kind` is already registered.
    pub(crate) fn register_resource(
        &self,
        spec: OwnedCmsResourceSpec,
    ) -> Result<[String; 4], MandrillStatus> {
        self.check_active()?;
        if spec.kind.trim().is_empty()
            || spec.singular_label.trim().is_empty()
            || spec.plural_label.trim().is_empty()
            || spec.permission_prefix.trim().is_empty()
            || spec.default_page_size == 0
            || (spec.flags & !CMS_KNOWN_FLAGS_MASK) != 0
        {
            return Err(MandrillStatus::InvalidConfig);
        }

        let perms = spec.synced_permissions();
        let kind = spec.kind.clone();
        let mut default_def = ResourceDefinition {
            kind: ResourceKind::new(kind.clone()),
            ..ResourceDefinition::default()
        };
        default_def.display.list_title_key = spec.plural_label.clone();
        default_def.display.detail_title_key = spec.singular_label.clone();
        default_def.display.dashboard_title_key = spec.plural_label.clone();
        default_def.display.new_title_key = format!("New {}", spec.singular_label);
        default_def.display.edit_title_key = format!("Edit {}", spec.singular_label);
        default_def.sitemap.enabled = (spec.flags & CMS_FLAG_PUBLIC_SEO) != 0;
        default_def.seo.indexable_list = (spec.flags & CMS_FLAG_PUBLIC_SEO) != 0;
        default_def.seo.indexable_detail = (spec.flags & CMS_FLAG_PUBLIC_SEO) != 0;
        {
            let mut resources = self
                .resources
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            if resources.contains_key(&kind) {
                return Err(MandrillStatus::Conflict);
            }
            resources.insert(kind.clone(), spec);
        }
        self.definitions
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(kind.clone(), default_def);
        self.resource_order
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(kind);
        Ok(perms)
    }

    /// Look up a registered CMS resource spec by `kind`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] if `kind` is not registered.
    pub(crate) fn get_resource(&self, kind: &str) -> Result<OwnedCmsResourceSpec, MandrillStatus> {
        self.check_active()?;
        self.resources
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(kind.trim())
            .cloned()
            .ok_or(MandrillStatus::NotFound)
    }

    /// Look up the full `ResourceDefinition` for `kind`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] if `kind` is not registered.
    pub(crate) fn get_definition(&self, kind: &str) -> Result<ResourceDefinition, MandrillStatus> {
        self.check_active()?;
        self.definitions
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(kind.trim())
            .cloned()
            .ok_or(MandrillStatus::NotFound)
    }

    /// Snapshot all registered `ResourceDefinition` values into a `DefinitionRegistry`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::SubsystemDisabled`] or [`MandrillStatus::Closed`] when inactive.
    pub(crate) fn definition_registry(&self) -> Result<DefinitionRegistry, MandrillStatus> {
        self.check_active()?;
        let order = self
            .resource_order
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        let defs = self
            .definitions
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let ordered: Vec<ResourceDefinition> = order
            .iter()
            .filter_map(|k| defs.get(k).cloned())
            .collect();
        drop(defs);
        Ok(DefinitionRegistry::new(ordered))
    }

    /// List all registered CMS resource specs in registration order.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::SubsystemDisabled`] or [`MandrillStatus::Closed`] when inactive.
    pub(crate) fn list_resources(&self) -> Result<Vec<OwnedCmsResourceSpec>, MandrillStatus> {
        self.check_active()?;
        let order = self
            .resource_order
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        let resources = self
            .resources
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let mut out = Vec::with_capacity(order.len());
        for kind in &order {
            if let Some(spec) = resources.get(kind) {
                out.push(spec.clone());
            }
        }
        drop(resources);
        Ok(out)
    }

    /// Return all synced RBAC permissions (`<prefix>:{view,create,edit,delete}`) across every
    /// registered CMS resource in deterministic registration order.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::SubsystemDisabled`] or [`MandrillStatus::Closed`] when inactive.
    pub(crate) fn all_synced_permissions(&self) -> Result<Vec<String>, MandrillStatus> {
        let specs = self.list_resources()?;
        let mut out = Vec::with_capacity(specs.len().saturating_mul(4));
        for spec in &specs {
            out.extend(spec.synced_permissions());
        }
        Ok(out)
    }

    /// Register or merge localized UI message translations for `locale`.
    pub(crate) fn set_translations(&self, locale: &str, entries: &[(String, String)]) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let loc = locale.trim().to_owned();
        let mut guard = self
            .translations
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        for (k, v) in entries {
            let key = k.trim();
            if !key.is_empty() {
                guard.insert((loc.clone(), key.to_owned()), v.clone());
            }
        }
        MandrillStatus::Ok
    }

    /// Resolve a message translation for `(locale, key)` falling back to `("", key)` then `key`.
    #[must_use]
    pub(crate) fn translate_key_value(&self, locale: &str, key: &str) -> String {
        let guard = self
            .translations
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let loc = locale.trim();
        if !loc.is_empty()
            && let Some(val) = guard.get(&(loc.to_owned(), key.to_owned()))
        {
            return val.clone();
        }
        if let Some(val) = guard.get(&(String::new(), key.to_owned())) {
            return val.clone();
        }
        default_cms_label(key).unwrap_or_else(|| key.to_owned())
    }

    /// Build a reusable `TranslateKeyFunc<Request>` snapshot for `locale`.
    #[must_use]
    pub(crate) fn make_translator(&self, locale: &str) -> TranslateKeyFunc<Request> {
        let snapshot: HashMap<String, String> = {
            let guard = self
                .translations
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            let loc = locale.trim();
            let mut merged = HashMap::new();
            for ((l, k), v) in guard.iter() {
                if l.is_empty() {
                    merged.insert(k.clone(), v.clone());
                }
            }
            if !loc.is_empty() {
                for ((l, k), v) in guard.iter() {
                    if l == loc {
                        merged.insert(k.clone(), v.clone());
                    }
                }
            }
            merged
        };
        Arc::new(move |_req: &Request, key: &str| {
            snapshot
                .get(key)
                .cloned()
                .or_else(|| default_cms_label(key))
                .unwrap_or_else(|| key.to_owned())
        })
    }

    /// Construct a placeholder `Request` + `ResourceRenderContext` carrying real translations.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InternalDefect`] if cancellation/request construction fails.
    pub(crate) fn with_render_context<T>(
        &self,
        locale: &str,
        f: impl FnOnce(ResourceRenderContext<'_>, &Request, &TranslateKeyFunc<Request>) -> T,
    ) -> Result<T, MandrillStatus> {
        let cancel = Cancellation::try_new().map_err(|_| MandrillStatus::InternalDefect)?;
        let req = Request::from_native(http::Request::new(Body::empty()), cancel)
            .map_err(|_| MandrillStatus::InternalDefect)?;
        let translator = self.make_translator(locale);
        let ctx = ResourceRenderContext {
            request: Some(&req),
            translate: Some(&translator),
            translate_args: None,
        };
        Ok(f(ctx, &req, &translator))
    }

    /// Install or clear an optional outer layout (`ResourcePageLayoutRenderer`) wrapping all
    /// canonical and overridden `effect_cms::resourcepages` `SharedHtml` pages.
    pub(crate) fn set_layout_override(
        &self,
        layout: Option<ResourcePageLayoutRenderer>,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        *self
            .layout_override
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = layout;
        MandrillStatus::Ok
    }

    /// Register a per-`(resource_kind, CmsPageKind)` `SharedHtml` page override.
    pub(crate) fn set_page_override(
        &self,
        resource_kind: &str,
        page_kind: CmsPageKind,
        override_html: SharedHtml,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let key = resource_kind.trim();
        if key.is_empty() {
            return MandrillStatus::InvalidArg;
        }
        self.page_overrides
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert((key.to_owned(), page_kind), override_html);
        MandrillStatus::Ok
    }

    /// Remove a previously registered per-page `SharedHtml` override.
    pub(crate) fn clear_page_override(
        &self,
        resource_kind: &str,
        page_kind: CmsPageKind,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let removed = self
            .page_overrides
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&(resource_kind.trim().to_owned(), page_kind))
            .is_some();
        if removed {
            MandrillStatus::Ok
        } else {
            MandrillStatus::NotFound
        }
    }

    /// Clone the currently registered optional layout renderer without holding the lock.
    pub(crate) fn current_layout(&self) -> Option<ResourcePageLayoutRenderer> {
        self.layout_override
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// Look up a registered per-page `SharedHtml` override without holding the lock.
    pub(crate) fn lookup_page_override(
        &self,
        kind: &str,
        page_kind: CmsPageKind,
    ) -> Option<SharedHtml> {
        self.page_overrides
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&(kind.to_owned(), page_kind))
            .cloned()
    }

    /// Build a reusable `ResourcePageLayoutRenderer` wrapping `effect_cms` page content inside a
    /// semantic `effect_html` HTML5 document shell (zero hardcoded HTML strings!).
    #[must_use]
    pub(crate) fn build_document_layout(lang: String, site_name: String) -> ResourcePageLayoutRenderer {
        Arc::new(move |props: &ResourcePageLayoutProps<'_>, body: SharedHtml| {
            let doc_title = if site_name.trim().is_empty() {
                props.title.clone()
            } else if props.title.trim().is_empty() {
                site_name.clone()
            } else {
                format!("{} — {}", props.title, site_name)
            };
            let lang_attr = lang.clone();
            Some(SharedHtml::from_node(html! {
                @doctype
                html lang=(lang_attr) {
                    head {
                        meta charset="utf-8";
                        meta name="viewport" content="width=device-width, initial-scale=1";
                        title { (doc_title) }
                    }
                    body {
                        main data-cms-part="layout-main" {
                            (body)
                        }
                    }
                }
            }))
        })
    }

    /// Dispatch a reverse consumer-capability call from a Tokio CMS workflow to an SBCL
    /// `sb-thread` worker via the regional `EventRing` (`MandrillEventKind::CmsCapabilityCall`).
    ///
    /// ZERO Tokio -> SBCL foreign-thread callbacks.
    ///
    /// # Errors
    /// Returns [`MandrillStatus`] if disabled/closed, ring push fails, or the SBCL worker settles
    /// with a non-`Ok` status.
    pub(crate) async fn dispatch_capability_call(
        self: &Arc<Self>,
        event_ring: &EventRing,
        call_kind: MandrillCmsCapabilityKind,
        resource_kind: &str,
        payload: Vec<u8>,
    ) -> Result<Vec<u8>, MandrillStatus> {
        self.check_active()?;
        let kind_trimmed = resource_kind.trim();
        if kind_trimmed.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }

        let queue = event_ring
            .try_clone_queue()
            .map_err(map_ring_clone_error)?;

        let framed = frame_capability_payload(kind_trimmed, &payload)?;
        let payload_len = u32::try_from(framed.len()).map_err(|_| MandrillStatus::InvalidArg)?;
        let payload_ptr = framed.as_ptr();

        let (tx, rx) = oneshot::channel();
        let call_id = self.next_call_id.fetch_add(1, Ordering::Relaxed);
        {
            let mut guard = self
                .pending_calls
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            if self.closed.load(Ordering::Acquire) {
                return Err(MandrillStatus::Closed);
            }
            guard.insert(
                call_id,
                PendingCapabilityCall {
                    call_kind,
                    resource_kind: kind_trimmed.to_owned(),
                    framed_payload: framed,
                    raw_payload: payload,
                    responder: tx,
                },
            );
        }

        let mut cleanup = PendingCallGuard {
            state: Arc::clone(self),
            call_id,
            armed: true,
        };

        let event = MandrillEvent {
            kind: MandrillEventKind::CmsCapabilityCall as u32,
            status: MandrillStatus::Ok.as_i32(),
            op_id: call_id,
            resource_id: call_id,
            aux_id: u64::from(call_kind as u32),
            flags: 0,
            payload_len,
            payload_ptr,
            trace_id_hi: 0,
            trace_id_lo: 0,
        };

        let push_status = EventRing::push_async(queue, event).await;
        if push_status != MandrillStatus::Ok {
            return Err(push_status);
        }

        match rx.await {
            Ok((MandrillStatus::Ok, response_bytes)) => {
                cleanup.armed = false;
                Ok(response_bytes)
            }
            Ok((err_status, _)) => {
                cleanup.armed = false;
                Err(err_status)
            }
            Err(_) => {
                cleanup.armed = false;
                Err(MandrillStatus::Closed)
            }
        }
    }

    /// Inspect an in-flight capability call's metadata `(call_kind, resource_kind, raw_payload)`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] if `call_id` is not pending.
    pub(crate) fn pending_capability_details(
        &self,
        call_id: u64,
    ) -> Result<(MandrillCmsCapabilityKind, String, Vec<u8>), MandrillStatus> {
        self.pending_calls
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&call_id)
            .map(|entry| {
                (
                    entry.call_kind,
                    entry.resource_kind.clone(),
                    entry.raw_payload.clone(),
                )
            })
            .ok_or(MandrillStatus::NotFound)
    }

    /// Settle an awaiting Tokio `CmsCapabilityCall` from an SBCL `sb-thread` worker via
    /// `mandrill_cms_complete_capability_call`.
    pub(crate) fn complete_capability_call(
        &self,
        call_id: u64,
        status: MandrillStatus,
        payload_bytes: Vec<u8>,
    ) -> MandrillStatus {
        let pending = self
            .pending_calls
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&call_id);
        let Some(call) = pending else {
            return MandrillStatus::NotFound;
        };
        drop(call.framed_payload);
        if call.responder.send((status, payload_bytes)).is_ok() {
            MandrillStatus::Ok
        } else {
            MandrillStatus::Cancelled
        }
    }

    /// Deterministically cancel all pending capability oneshots and clear all CMS registries.
    pub(crate) fn clear_all(&self) {
        self.closed.store(true, Ordering::Release);
        let drained: Vec<PendingCapabilityCall> = self
            .pending_calls
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .drain()
            .map(|(_, call)| call)
            .collect();
        for call in drained {
            let _ = call.responder.send((MandrillStatus::Closed, Vec::new()));
        }
        self.page_overrides
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        *self
            .layout_override
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = None;
        self.translations
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        self.form_sections
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        self.relation_descriptors
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        self.definitions
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        self.resources
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        self.resource_order
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
    }
}

/// Human-friendly English fallbacks for canonical `effect_cms` UI keys when no locale override is set.
fn default_cms_label(key: &str) -> Option<String> {
    let text = match key {
        "common.cancel" => "Cancel",
        "common.save" => "Save",
        "common.create" => "Create",
        "common.update" => "Update",
        "common.edit" => "Edit",
        "common.delete" => "Delete",
        "common.back" => "Back",
        "common.remove" => "Remove",
        "common.actions" => "Actions",
        "common.search" => "Search",
        "common.new" => "New",
        "common.previous" => "Previous",
        "common.next" => "Next",
        "common.dashboard" => "Dashboard",
        "component.datetimepicker.use_24_hour" => "true",
        "component.datetimepicker.week_starts_on" => "monday",
        _ => return None,
    };
    Some(text.to_owned())
}

/// Exhaustively map a `MemoryError` from `EventRing::try_clone_queue` into [`MandrillStatus`].
#[must_use]
const fn map_ring_clone_error(err: MemoryError) -> MandrillStatus {
    match err {
        MemoryError::Closed => MandrillStatus::Closed,
        MemoryError::NoSlot
        | MemoryError::OwnerLimit
        | MemoryError::BudgetExceeded { .. }
        | MemoryError::Exhausted { .. } => MandrillStatus::NoSlot,
        MemoryError::ArithmeticOverflow
        | MemoryError::CollectionReservationFailed
        | MemoryError::Busy
        | MemoryError::InvalidUtf8Boundary
        | MemoryError::InvalidRange
        | MemoryError::MissingRuntimeStorage
        | MemoryError::UnsupportedRunContract
        | MemoryError::ConstructionAlreadyBound
        | MemoryError::ConstructionUnbound
        | MemoryError::ConstructionDuplicateKey(_)
        | MemoryError::ConstructionMissingKey(_)
        | MemoryError::ConstructionTypeMismatch(_)
        | MemoryError::ConstructionAlreadyClaimed(_)
        | MemoryError::ControlPoolAlias
        | MemoryError::ValueTooLarge { .. }
        | MemoryError::CapacityExceeded { .. }
        | MemoryError::InvalidLayout
        | MemoryError::DuplicateRegion(_)
        | MemoryError::UnknownRegion(_)
        | MemoryError::BackingAllocationFailed
        | MemoryError::BackingExceedsBudget { .. }
        | MemoryError::UnsupportedAlignment { .. }
        | MemoryError::Sealed
        | MemoryError::NotSealed
        | MemoryError::PreparedOnly => MandrillStatus::InternalDefect,
    }
}

/// Encode `[u32 resource_kind_len][resource_kind_utf8][payload_bytes]` into a pinned `Box<[u8]>`.
fn frame_capability_payload(
    resource_kind: &str,
    payload: &[u8],
) -> Result<Box<[u8]>, MandrillStatus> {
    let kind_bytes = resource_kind.as_bytes();
    let kind_len = u32::try_from(kind_bytes.len()).map_err(|_| MandrillStatus::InvalidArg)?;
    let total = core::mem::size_of::<u32>()
        .checked_add(kind_bytes.len())
        .and_then(|v| v.checked_add(payload.len()))
        .ok_or(MandrillStatus::InvalidArg)?;
    let mut buf = Vec::with_capacity(total);
    buf.extend_from_slice(&kind_len.to_le_bytes());
    buf.extend_from_slice(kind_bytes);
    buf.extend_from_slice(payload);
    Ok(buf.into_boxed_slice())
}
