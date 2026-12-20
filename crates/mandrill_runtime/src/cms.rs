//! `crates/effect_cms` + `crates/effect_html` subsystem funded by `REGION_CMS`.
//!
//! Strictly 100% `maud`-free and zero hardcoded HTML:
//! - Registers CMS resource specs (`MandrillCmsResourceSpec`) with their synced
//!   `identity_rs` permission sets (`<prefix>:view`, `<prefix>:create`, `<prefix>:edit`,
//!   `<prefix>:delete`).
//! - Bridges `effect_cms::content::sanitize_html` (`html5ever`), `effect_cms::temporal`
//!   (IANA `chrono-tz` timezone validation/normalization/formatting), `effect_cms::seo`
//!   (canonical URL, `hreflang`, `seo_head` via `effect_html`, sitemap XML builder), and
//!   `effect_cms::resourcepages` (`SharedHtml` + `@ui-sdk/web` canonical default list, detail,
//!   form, and dashboard pages with optional consumer `layout` and per-page `SharedHtml`
//!   overrides).
//! - Implements the Zero-Foreign-Thread Reverse `CmsCapabilityCall` bridge: Tokio CMS workflows
//!   await a `tokio::sync::oneshot` while posting `MandrillEventKind::CmsCapabilityCall` onto
//!   the regional `EventRing`, and SBCL `sb-thread` workers settle the call via
//!   `complete_capability_call` (NEVER invoking SBCL from a Tokio thread!).

use crate::abi::{
    MandrillCmsCapabilityKind, MandrillCmsResourceSpec, MandrillEvent, MandrillEventKind,
    MandrillStatus,
};
use crate::event_ring::EventRing;
use effect::memory::MemoryError;
use effect_cms::content::sanitize_html as cms_sanitize_html;
use effect_cms::dashboards::ResourceDashboardPageVM;
use effect_cms::definitions::ResourceKind;
use effect_cms::forms::ResourceFormPageVM;
use effect_cms::render_html_to_string;
use effect_cms::rendering::{ResourceDetailPageVM, ResourceListPageVM, SEOView};
use effect_cms::resourcepages::{
    ResourcePageLayoutProps, ResourcePageLayoutRenderer, ResourcePageShellOptions,
    ResourceRenderContext, managed_resource_dashboard_page, managed_resource_detail_page,
    managed_resource_form_page, managed_resource_list_page, management_form_submit_actions,
};
use effect_cms::seo::{Hreflang, SEOProps, normalize_sitemap_lastmod, seo_head};
use effect_cms::temporal::{
    BackgroundContext, DATE_TIME_VALIDATION_VALID, TemporalZone, format_date, format_date_iso,
    format_date_time, format_localized_date_time_ctx, normalize_date_time_form_values,
};
use effect_html::{SharedHtml, html};
use percent_encoding::{AsciiSet, NON_ALPHANUMERIC, utf8_percent_encode};
use std::collections::HashMap;
use std::fmt::Write as _;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use tokio::sync::oneshot;

/// RFC 3986 query percent-encoding set preserving unreserved characters (`A-Z a-z 0-9 - _ . ~`).
const QUERY_ENCODE_SET: &AsciiSet = &NON_ALPHANUMERIC
    .remove(b'-')
    .remove(b'_')
    .remove(b'.')
    .remove(b'~');

/// Resource flag bit 0: localized authoring enabled.
pub const CMS_FLAG_LOCALIZED: u32 = 1 << 0;
/// Resource flag bit 1: media attachments enabled.
pub const CMS_FLAG_ATTACHMENTS: u32 = 1 << 1;
/// Resource flag bit 2: public SEO & sitemap enabled.
pub const CMS_FLAG_PUBLIC_SEO: u32 = 1 << 2;
/// Mask of all defined [`MandrillCmsResourceSpec::flags`] bits.
const CMS_KNOWN_FLAGS_MASK: u32 = CMS_FLAG_LOCALIZED | CMS_FLAG_ATTACHMENTS | CMS_FLAG_PUBLIC_SEO;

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
        // SAFETY: caller guarantees embedded slices remain readable for this call.
        let singular_bytes =
            unsafe { raw.singular_label.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
        // SAFETY: caller guarantees embedded slices remain readable for this call.
        let plural_bytes =
            unsafe { raw.plural_label.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
        // SAFETY: caller guarantees embedded slices remain readable for this call.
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
    /// Pinned framed request payload (`[u32 kind_len][kind_utf8][payload_bytes]`) keeping
    /// `MandrillEvent::payload_ptr` valid until `complete_capability_call` settles or drops.
    framed_payload: Box<[u8]>,
    /// Raw caller payload bytes for structured inspection by `pending_capability_details`.
    raw_payload: Vec<u8>,
    /// Oneshot responder unblocking the awaiting Tokio CMS workflow.
    responder: oneshot::Sender<(MandrillStatus, Vec<u8>)>,
}

/// Drop guard removing a cancelled/dropped pending capability call so zero entries leak.
struct PendingCallGuard {
    /// Owning subsystem state.
    state: Arc<CmsSubsystemState>,
    /// Pending call ID to remove if not completed normally.
    call_id: u64,
    /// Armed until `rx.await` finishes.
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
    resources: Mutex<HashMap<String, OwnedCmsResourceSpec>>,
    /// Registration order preserved for deterministic permission/sitemap iteration.
    resource_order: Mutex<Vec<String>>,
    /// Optional outer page layout wrapping canonical or overridden `SharedHtml` pages.
    layout_override: Mutex<Option<ResourcePageLayoutRenderer>>,
    /// Optional per-`(resource_kind, CmsPageKind)` `SharedHtml` overrides (e.g., from `HtmlEngineState`).
    page_overrides: Mutex<HashMap<(String, CmsPageKind), SharedHtml>>,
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
    fn check_active(&self) -> Result<(), MandrillStatus> {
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

    /// Sanitize untrusted HTML via `crates/effect_cms::content::sanitize_html` (`html5ever`).
    ///
    /// # Errors
    /// Returns [`MandrillStatus::SubsystemDisabled`] or [`MandrillStatus::Closed`] when inactive.
    pub(crate) fn sanitize_html(&self, raw_html: &str) -> Result<String, MandrillStatus> {
        self.check_active()?;
        Ok(cms_sanitize_html(raw_html))
    }

    /// Validate an IANA time-zone identifier via `effect_cms::temporal::TemporalZone::iana`,
    /// returning its canonical IANA name.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] if `zone_name` is blank or unknown in the IANA DB.
    pub(crate) fn validate_timezone(&self, zone_name: &str) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let trimmed = zone_name.trim();
        let zone = TemporalZone::iana(trimmed).ok_or(MandrillStatus::InvalidArg)?;
        Ok(zone.name().to_owned())
    }

    /// Normalize form date/time + IANA zone into stored `(utc_rfc3339, canonical_iana_zone)` via
    /// `effect_cms::temporal::normalize_date_time_form_values`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] when required fields are missing or invalid.
    pub(crate) fn normalize_datetime(
        &self,
        raw_date_time: &str,
        raw_time_zone: &str,
    ) -> Result<(String, String), MandrillStatus> {
        self.check_active()?;
        let (utc_text, canonical_zone, code) =
            normalize_date_time_form_values(raw_date_time, raw_time_zone);
        if code != DATE_TIME_VALIDATION_VALID {
            return Err(MandrillStatus::InvalidArg);
        }
        Ok((utc_text, canonical_zone))
    }

    /// Format a UNIX timestamp (seconds) in an explicit IANA time zone via `effect_cms::temporal`.
    ///
    /// - `iso_date == true` -> `YYYY-MM-DD` (`format_date_iso`)
    /// - `include_time == true` -> `Jan 2, 2006 15:04` (`format_date_time`)
    /// - otherwise -> `Jan 2, 2006` (`format_date`)
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on unknown IANA zone.
    pub(crate) fn format_unix_timestamp(
        &self,
        unix_secs: i64,
        iana_zone: &str,
        include_time: bool,
        iso_date: bool,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let zone = TemporalZone::iana(iana_zone.trim()).ok_or(MandrillStatus::InvalidArg)?;
        if iso_date {
            Ok(format_date_iso(unix_secs, &zone))
        } else if include_time {
            Ok(format_date_time(unix_secs, &zone))
        } else {
            Ok(format_date(unix_secs, &zone))
        }
    }

    /// Format a stored date/time string localized for `iana_zone` via `effect_cms::temporal`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on unknown IANA zone or empty `date_time`.
    pub(crate) fn format_localized_datetime(
        &self,
        date_time: &str,
        iana_zone: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        if date_time.trim().is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let zone = TemporalZone::iana(iana_zone.trim()).ok_or(MandrillStatus::InvalidArg)?;
        Ok(format_localized_date_time_ctx(
            &BackgroundContext,
            date_time,
            zone.name(),
        ))
    }

    /// Build a validated canonical URL from `origin`, `path`, and ordered query parameters.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] if `origin` does not start with `http://` or `https://`.
    pub(crate) fn build_canonical_url(
        &self,
        origin: &str,
        path: &str,
        query_pairs: &[(String, String)],
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let clean_origin = normalize_http_origin(origin)?;
        let clean_path = normalize_url_path(path);
        let mut out = format!("{clean_origin}{clean_path}");
        let mut first = true;
        for (k, v) in query_pairs {
            let key = k.trim();
            if key.is_empty() {
                continue;
            }
            out.push(if first { '?' } else { '&' });
            first = false;
            let _ = write!(
                out,
                "{}={}",
                utf8_percent_encode(key, QUERY_ENCODE_SET),
                utf8_percent_encode(v.trim(), QUERY_ENCODE_SET)
            );
        }
        Ok(out)
    }

    /// Build ordered `effect_cms::seo::Hreflang` alternates plus `x-default` for `locales`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on invalid origin or empty `locales`.
    pub(crate) fn build_hreflangs(
        &self,
        origin: &str,
        locales: &[String],
        default_locale: &str,
        path_suffix: &str,
    ) -> Result<Vec<Hreflang>, MandrillStatus> {
        self.check_active()?;
        let clean_origin = normalize_http_origin(origin)?;
        let suffix = path_suffix.trim_start_matches('/');
        let mut out = Vec::with_capacity(locales.len().saturating_add(1));
        for loc in locales {
            let tag = loc.trim();
            if tag.is_empty() {
                continue;
            }
            let url = if suffix.is_empty() {
                format!("{clean_origin}/{tag}")
            } else {
                format!("{clean_origin}/{tag}/{suffix}")
            };
            out.push(Hreflang {
                lang: tag.to_owned(),
                url,
            });
        }
        if out.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let def = default_locale.trim();
        if !def.is_empty() {
            let default_url = if suffix.is_empty() {
                format!("{clean_origin}/{def}")
            } else {
                format!("{clean_origin}/{def}/{suffix}")
            };
            out.push(Hreflang {
                lang: String::from("x-default"),
                url: default_url,
            });
        }
        Ok(out)
    }

    /// Render `effect_cms::seo::seo_head(props)` strictly via `effect_html` + `render_html_to_string`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::ProtocolError`] if `effect_html` rejects unsafe URLs or markup.
    pub(crate) fn render_seo_head_html(&self, props: &SEOProps) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let fragment = seo_head(props);
        render_html_to_string(&fragment).map_err(|_| MandrillStatus::ProtocolError)
    }

    /// Build a strictly XML-escaped Sitemap 0.9 document (`<urlset>`) normalizing `lastmod` via
    /// `effect_cms::seo::normalize_sitemap_lastmod` and validating `priority` in `0.0..=1.0`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on non-HTTP(S) URLs, invalid `changefreq`, or
    /// out-of-range priority.
    pub(crate) fn build_sitemap_xml(
        &self,
        entries: &[CmsSitemapEntryInput],
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let has_alternates = entries.iter().any(|e| !e.alternates.is_empty());
        let mut xml = String::new();
        xml.push_str("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
        if has_alternates {
            xml.push_str(
                "<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\" \
                 xmlns:xhtml=\"http://www.w3.org/1999/xhtml\">\n",
            );
        } else {
            xml.push_str("<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n");
        }

        for entry in entries {
            let loc = entry.loc.trim();
            if !(loc.starts_with("http://") || loc.starts_with("https://")) {
                return Err(MandrillStatus::InvalidArg);
            }
            xml.push_str("  <url>\n    <loc>");
            push_xml_escaped(&mut xml, loc);
            xml.push_str("</loc>\n");

            if let Some(raw_lastmod) = &entry.lastmod {
                let norm = normalize_sitemap_lastmod(raw_lastmod);
                if !norm.is_empty() {
                    xml.push_str("    <lastmod>");
                    push_xml_escaped(&mut xml, &norm);
                    xml.push_str("</lastmod>\n");
                }
            }
            if let Some(raw_freq) = &entry.changefreq {
                let freq = raw_freq.trim();
                if !freq.is_empty() {
                    if !matches!(
                        freq,
                        "always" | "hourly" | "daily" | "weekly" | "monthly" | "yearly" | "never"
                    ) {
                        return Err(MandrillStatus::InvalidArg);
                    }
                    xml.push_str("    <changefreq>");
                    xml.push_str(freq);
                    xml.push_str("</changefreq>\n");
                }
            }
            if let Some(prio) = entry.priority {
                if !prio.is_finite() || !(0.0..=1.0).contains(&prio) {
                    return Err(MandrillStatus::InvalidArg);
                }
                let _ = writeln!(xml, "    <priority>{prio:.1}</priority>");
            }
            for alt in &entry.alternates {
                let lang = alt.lang.trim();
                let href = alt.url.trim();
                if lang.is_empty() || !(href.starts_with("http://") || href.starts_with("https://"))
                {
                    return Err(MandrillStatus::InvalidArg);
                }
                xml.push_str("    <xhtml:link rel=\"alternate\" hreflang=\"");
                push_xml_escaped(&mut xml, lang);
                xml.push_str("\" href=\"");
                push_xml_escaped(&mut xml, href);
                xml.push_str("\"/>\n");
            }
            xml.push_str("  </url>\n");
        }
        xml.push_str("</urlset>\n");
        Ok(xml)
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

    /// Register a per-`(resource_kind, CmsPageKind)` `SharedHtml` page override (for example,
    /// constructed from `HtmlEngineState` or `effect_html::html!`).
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

    /// Render a canonical `effect_cms::resourcepages` list page (or registered `SharedHtml` override
    /// + optional outer layout) through `effect_html` into UTF-8 HTML.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::ProtocolError`] if HTML rendering fails.
    pub(crate) fn render_list_page(
        &self,
        page: &ResourceListPageVM,
        csrf_token: &str,
        csrf_field_name: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let layout = self.current_layout();
        let html_node = self
            .lookup_page_override(page.kind.as_str(), CmsPageKind::List)
            .map_or_else(
                || {
                    let shell = build_shell_options(csrf_token, csrf_field_name);
                    managed_resource_list_page(
                        ResourceRenderContext::default(),
                        page,
                        &shell,
                        layout.as_ref(),
                    )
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
    }

    /// Render a canonical `effect_cms::resourcepages` detail page (or registered `SharedHtml` override
    /// + optional outer layout) through `effect_html` into UTF-8 HTML.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::ProtocolError`] if HTML rendering fails.
    pub(crate) fn render_detail_page(
        &self,
        page: &ResourceDetailPageVM,
        csrf_token: &str,
        csrf_field_name: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let layout = self.current_layout();
        let html_node = self
            .lookup_page_override(page.kind.as_str(), CmsPageKind::Detail)
            .map_or_else(
                || {
                    let shell = build_shell_options(csrf_token, csrf_field_name);
                    managed_resource_detail_page(
                        ResourceRenderContext::default(),
                        page,
                        &shell,
                        layout.as_ref(),
                    )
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
    }

    /// Render a canonical `effect_cms::resourcepages` form page (or registered `SharedHtml` override
    /// + optional outer layout) through `effect_html` into UTF-8 HTML.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidConfig`] on missing typed editor/textarea rows or
    /// [`MandrillStatus::ProtocolError`] on HTML render failure.
    pub(crate) fn render_form_page(
        &self,
        page: &ResourceFormPageVM,
        csrf_token: &str,
        csrf_field_name: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let layout = self.current_layout();
        let html_node = if let Some(override_body) =
            self.lookup_page_override(page.kind.as_str(), CmsPageKind::Form)
        {
            apply_optional_layout(&page.title, SEOView::none(), override_body, layout.as_ref())
        } else {
            let shell = build_shell_options(csrf_token, csrf_field_name);
            managed_resource_form_page(
                ResourceRenderContext::default(),
                page,
                &shell,
                layout.as_ref(),
            )
            .map_err(|_| MandrillStatus::InvalidConfig)?
        };
        render_html_to_string(&html_node).map_err(|_| MandrillStatus::ProtocolError)
    }

    /// Render a canonical `effect_cms::resourcepages` dashboard page (or registered `SharedHtml`
    /// override + optional outer layout) through `effect_html` into UTF-8 HTML.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::ProtocolError`] if HTML rendering fails.
    pub(crate) fn render_dashboard_page(
        &self,
        page: &ResourceDashboardPageVM,
        csrf_token: &str,
        csrf_field_name: &str,
    ) -> Result<String, MandrillStatus> {
        self.check_active()?;
        let layout = self.current_layout();
        let html_node = self
            .lookup_page_override(page.kind.as_str(), CmsPageKind::Dashboard)
            .map_or_else(
                || {
                    let shell = build_shell_options(csrf_token, csrf_field_name);
                    managed_resource_dashboard_page(
                        ResourceRenderContext::default(),
                        page,
                        &shell,
                        layout.as_ref(),
                    )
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
    }

    /// Convenience canonical page renderer for a registered resource kind using `effect_cms::resourcepages`
    /// default `@ui-sdk/web` shells (100% `maud`-free via `effect_html`).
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
                self.render_list_page(&page, csrf_token, csrf_field_name)
            }
            CmsPageKind::Detail => {
                let page = ResourceDetailPageVM {
                    kind,
                    title: resolved_title,
                    manage_view: true,
                    ..ResourceDetailPageVM::default()
                };
                self.render_detail_page(&page, csrf_token, csrf_field_name)
            }
            CmsPageKind::Form => {
                let page = ResourceFormPageVM {
                    kind,
                    title: resolved_title,
                    ..ResourceFormPageVM::default()
                };
                self.render_form_page(&page, csrf_token, csrf_field_name)
            }
            CmsPageKind::Dashboard => {
                let page = ResourceDashboardPageVM {
                    kind,
                    title: resolved_title,
                    ..ResourceDashboardPageVM::default()
                };
                self.render_dashboard_page(&page, csrf_token, csrf_field_name)
            }
        }
    }

    /// Build a reusable `ResourcePageLayoutRenderer` wrapping `effect_cms` page content inside a
    /// semantic `effect_html` HTML5 document shell (zero hardcoded HTML strings!).
    #[must_use]
    pub(crate) fn build_document_layout(lang: String, site_name: String) -> ResourcePageLayoutRenderer {
        Arc::new(move |props, body| {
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
    /// ZERO Tokio -> SBCL foreign-thread callbacks:
    /// - Registers a `tokio::sync::oneshot` + pinned framed payload under a fresh `call_id`.
    /// - Enqueues `MandrillEventKind::CmsCapabilityCall` onto `event_ring`.
    /// - Suspends asynchronously until an SBCL worker settles `call_id` via
    ///   [`Self::complete_capability_call`].
    /// - Drop-safe: if this future is cancelled before completion, its `PendingCallGuard` removes
    ///   `call_id` deterministically.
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
    /// `mandrill_cms_capability_complete`.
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
        // Drop `framed_payload` only now that SBCL worker has finished reading & settled the call.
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
        self.resources
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        self.resource_order
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
    }

    /// Clone the currently registered optional layout renderer without holding the lock.
    fn current_layout(&self) -> Option<ResourcePageLayoutRenderer> {
        self.layout_override
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// Look up a registered per-page `SharedHtml` override without holding the lock.
    fn lookup_page_override(&self, kind: &str, page_kind: CmsPageKind) -> Option<SharedHtml> {
        self.page_overrides
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&(kind.to_owned(), page_kind))
            .cloned()
    }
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

/// Build `ResourcePageShellOptions` with CSRF binding and canonical submit actions.
fn build_shell_options(csrf_token: &str, csrf_field_name: &str) -> ResourcePageShellOptions<'static> {
    ResourcePageShellOptions {
        csrf_token: csrf_token.to_owned(),
        csrf_field_name: csrf_field_name.to_owned(),
        form_submit_actions: Some(Arc::new(management_form_submit_actions)),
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

/// Validate and normalize an HTTP(S) origin (`http://host[:port]` or `https://host[:port]`).
fn normalize_http_origin(origin: &str) -> Result<String, MandrillStatus> {
    let trimmed = origin.trim().trim_end_matches('/');
    let rest = trimmed
        .strip_prefix("https://")
        .or_else(|| trimmed.strip_prefix("http://"))
        .ok_or(MandrillStatus::InvalidArg)?;
    if rest.is_empty() || rest.contains('/') || rest.contains('?') || rest.contains('#') {
        return Err(MandrillStatus::InvalidArg);
    }
    Ok(trimmed.to_owned())
}

/// Normalize a URL path to always begin with `/` and collapse empty paths to `/`.
#[must_use]
fn normalize_url_path(path: &str) -> String {
    let trimmed = path.trim();
    if trimmed.is_empty() || trimmed == "/" {
        return String::from("/");
    }
    if trimmed.starts_with('/') {
        trimmed.to_owned()
    } else {
        format!("/{trimmed}")
    }
}

/// Escape XML 1.0 special characters (`&`, `<`, `>`, `"`, `'`) into `out`.
fn push_xml_escaped(out: &mut String, text: &str) {
    for ch in text.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            other => out.push(other),
        }
    }
}
