//! Regional `PreparedCmsMemory` (`REGION_CMS`), `PreparedShortcodeRenderer`,
//! `CmsPlatformConfig` (`FreshnessPolicy`, route mode, configurable CSRF field
//! name & labels), and `cms! { definition_services; ... }` / `compose_platform` wiring.

use super::CmsState;
use crate::abi::MandrillStatus;
use crate::cms_abi::{
    MandrillCmsMemoryStats, MandrillCmsPlatformConfig, MandrillCmsRouteMode,
};
use crate::ffi::{BridgeResult, map_memory_status, read_slice_utf8};
use crate::memory::REGION_CMS;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use effect::memory::{Buffer, Bytes, MemoryError, PreparedMemory, SlotPool};
use effect::memory_write;
use effect_cms::commands::ResourceCommandBindings;
use effect_cms::content::{PreparedShortcodeRenderer, ShortcodeRenderLimits};
use effect_cms::definitions::{
    DefinitionRegistry, RESOURCE_MANAGEMENT_ROUTE_MODE_SPLIT,
    RESOURCE_MANAGEMENT_ROUTE_MODE_UNIFIED, ResourceDefinition, ResourceManagementRouteMode,
};
use effect_cms::forms::MergedFormCapacity;
use effect_cms::localization::LocalizedDraftCapacity;
use effect_cms::memory::{CmsMemoryCapacity, PreparedCmsMemory};
use effect_cms::rendering::{FreshnessPolicy, resource_freshness_kind_at};
use effect_cms::temporal::{TemporalInstant, TemporalZone};
use effect_cms::validation::{
    ActionFormPolicy, Bindings, ValidationError, ValidationResultCapacity,
};
use effect_cms::{DefinitionServiceSet, DefinitionServiceSetOptions, cms, compose_platform};
use effect_server::partition_demand::{PartitionDemand, slot_pool_demand};
use effect_server::{BodyLimit, ByteFieldBounds, ByteFormPolicy};
use std::alloc::Layout;
use std::fmt;
use std::num::NonZeroUsize;
use std::sync::Arc;

const DEFAULT_WEEK_SECS: i64 = 7 * 24 * 3600;
const DEFAULT_MONTH_SECS: i64 = 30 * 24 * 3600;
const DEFAULT_CSRF_FIELD: &str = "_csrf";
const DEFAULT_BASE_PATH: &str = "/admin/cms";
const DEFAULT_DASHBOARD_TITLE: &str = "Dashboard";
const SCRATCH_SLOTS_STANDARD: usize = 2;
const SCRATCH_BYTES_STANDARD: usize = 32 * 1024;
const SCRATCH_BYTES_COMPACT: usize = 8 * 1024;

/// Typed error carrier integrating `effect_cms::validation::ValidationError` into
/// `ActionValidationService`, `CommandService`, and W7 `execute_resource_mutation`.
#[derive(Debug)]
pub enum CmsBridgeError {
    Validation(ValidationError),
    Status {
        status: MandrillStatus,
        message: String,
    },
}

impl fmt::Display for CmsBridgeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Validation(err) => fmt::Display::fmt(err, f),
            Self::Status { status, message } => memory_write! {
                into: *f,
                format: format_args!("{message} (status={})", *status as i32),
            },
        }
    }
}

impl std::error::Error for CmsBridgeError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Validation(err) => Some(err),
            Self::Status { .. } => None,
        }
    }
}

/// Live platform configuration for `CmsState`, configurable via `mandrill_cms_platform_configure`.
#[derive(Clone, Debug)]
pub struct CmsPlatformConfig {
    pub csrf_field_name: String,
    pub default_base_path: String,
    pub default_dashboard_title: String,
    pub unauthorized_message_key: String,
    pub forbidden_message_key: String,
    pub freshness_week_secs: i64,
    pub freshness_month_secs: i64,
    pub route_mode: MandrillCmsRouteMode,
    pub default_page_size: u32,
    pub max_filter_values: u32,
    pub max_query_segments: u32,
}

impl Default for CmsPlatformConfig {
    fn default() -> Self {
        Self {
            csrf_field_name: DEFAULT_CSRF_FIELD.to_owned(),
            default_base_path: DEFAULT_BASE_PATH.to_owned(),
            default_dashboard_title: DEFAULT_DASHBOARD_TITLE.to_owned(),
            unauthorized_message_key: String::new(),
            forbidden_message_key: String::new(),
            freshness_week_secs: DEFAULT_WEEK_SECS,
            freshness_month_secs: DEFAULT_MONTH_SECS,
            route_mode: MandrillCmsRouteMode::Split,
            default_page_size: 20,
            max_filter_values: 0,
            max_query_segments: 0,
        }
    }
}

impl CmsPlatformConfig {
    /// Construct an authoritative `effect_cms::rendering::FreshnessPolicy` without importing `chrono`.
    pub fn freshness_policy(&self) -> BridgeResult<FreshnessPolicy> {
        build_freshness_policy(self.freshness_week_secs, self.freshness_month_secs)
    }
}

/// Map `MandrillCmsRouteMode` to `ResourceManagementRouteMode`.
#[must_use]
pub fn route_mode_to_cms(mode: MandrillCmsRouteMode) -> ResourceManagementRouteMode {
    match mode {
        MandrillCmsRouteMode::Split => {
            ResourceManagementRouteMode::new(RESOURCE_MANAGEMENT_ROUTE_MODE_SPLIT)
        }
        MandrillCmsRouteMode::Unified => {
            ResourceManagementRouteMode::new(RESOURCE_MANAGEMENT_ROUTE_MODE_UNIFIED)
        }
    }
}

/// Parse raw `u32` route mode discriminant fail-closed.
pub const fn parse_route_mode(raw: u32) -> BridgeResult<MandrillCmsRouteMode> {
    match raw {
        0 => Ok(MandrillCmsRouteMode::Split),
        1 => Ok(MandrillCmsRouteMode::Unified),
        _ => Err((MandrillStatus::InvalidConfig, "invalid CMS route_mode discriminant")),
    }
}

/// Build an authoritative `effect_cms::rendering::FreshnessPolicy` from second counts.
pub fn build_freshness_policy(week_secs: i64, month_secs: i64) -> BridgeResult<FreshnessPolicy> {
    if week_secs <= 0 || month_secs < week_secs {
        return Err((
            MandrillStatus::InvalidConfig,
            "freshness policy requires week_secs > 0 and month_secs >= week_secs",
        ));
    }
    let epoch = TemporalInstant::from_utc_millis(0, TemporalZone::utc())
        .ok_or((MandrillStatus::InternalDefect, "UTC epoch instant unavailable"))?
        .instant();
    let week_ms = week_secs
        .checked_mul(1000)
        .ok_or((MandrillStatus::InvalidConfig, "freshness_week_secs overflow"))?;
    let month_ms = month_secs
        .checked_mul(1000)
        .ok_or((MandrillStatus::InvalidConfig, "freshness_month_secs overflow"))?;
    let week_end = TemporalInstant::from_utc_millis(week_ms, TemporalZone::utc())
        .ok_or((MandrillStatus::InvalidConfig, "freshness_week_secs out of range"))?
        .instant();
    let month_end = TemporalInstant::from_utc_millis(month_ms, TemporalZone::utc())
        .ok_or((MandrillStatus::InvalidConfig, "freshness_month_secs out of range"))?
        .instant();
    let policy = FreshnessPolicy {
        week_threshold: week_end.signed_duration_since(epoch),
        month_threshold: month_end.signed_duration_since(epoch),
    };
    let check_now = epoch.fixed_offset();
    let _ = resource_freshness_kind_at(0, &check_now, policy)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid FreshnessPolicy thresholds"))?;
    Ok(policy)
}

/// Classify a creation timestamp via `effect_cms::rendering::resource_freshness_kind_at`.
pub fn classify_freshness(
    created_at: i64,
    now_unix_secs: i64,
    policy: FreshnessPolicy,
) -> BridgeResult<String> {
    let now_ms = now_unix_secs
        .checked_mul(1000)
        .ok_or((MandrillStatus::InvalidArg, "now_unix_secs overflow"))?;
    let now = TemporalInstant::from_utc_millis(now_ms, TemporalZone::utc())
        .ok_or((MandrillStatus::InvalidArg, "now_unix_secs out of range"))?
        .instant()
        .fixed_offset();
    resource_freshness_kind_at(created_at, &now, policy)
        .map_err(|_| (MandrillStatus::InvalidArg, "freshness classification failed"))
}

/// Regional CMS backing allocated strictly from `REGION_CMS` and released on `CmsState::shutdown`.
pub struct PreparedCmsBundle {
    pub memory: Arc<PreparedCmsMemory>,
    pub shortcodes: Arc<PreparedShortcodeRenderer>,
    pub scratch: SlotPool<'static, Buffer<'static>>,
    pub cms_demand_bytes: u64,
    pub shortcode_demand_bytes: u64,
}

#[derive(Clone, Copy)]
struct CmsProfile {
    capacity: CmsMemoryCapacity,
    shortcode_calls: NonZeroUsize,
    shortcode_limits: ShortcodeRenderLimits,
    scratch_slots: usize,
    scratch_bytes: usize,
}

const fn nz(n: usize) -> NonZeroUsize {
    match NonZeroUsize::new(n) {
        Some(v) => v,
        None => NonZeroUsize::MIN,
    }
}

const fn standard_cms_profile() -> CmsProfile {
    CmsProfile {
        capacity: CmsMemoryCapacity {
            forms: MergedFormCapacity {
                forms: nz(4),
                pairs: nz(32),
                bytes: Bytes::new(8_192),
                query_segments: nz(32),
                body_segments: nz(32),
            },
            validation_results: ValidationResultCapacity {
                results: nz(4),
                issues: nz(32),
                arguments: 16,
                path_bytes: Bytes::new(4_096),
                text_bytes: Bytes::new(8_192),
            },
            localized_drafts: LocalizedDraftCapacity {
                snapshots: nz(4),
                drafts: nz(16),
                bytes: Bytes::new(8_192),
            },
            event_frames: nz(4),
            event_frame_bytes: Bytes::new(8_192),
        },
        shortcode_calls: nz(4),
        shortcode_limits: ShortcodeRenderLimits {
            arguments: nz(32),
            input_bytes: nz(8_192),
            html_bytes: nz(16_384),
            cache_key_bytes: nz(256),
        },
        scratch_slots: SCRATCH_SLOTS_STANDARD,
        scratch_bytes: SCRATCH_BYTES_STANDARD,
    }
}

const fn compact_cms_profile() -> CmsProfile {
    CmsProfile {
        capacity: CmsMemoryCapacity {
            forms: MergedFormCapacity {
                forms: nz(1),
                pairs: nz(16),
                bytes: Bytes::new(2_048),
                query_segments: nz(16),
                body_segments: nz(16),
            },
            validation_results: ValidationResultCapacity {
                results: nz(1),
                issues: nz(16),
                arguments: 8,
                path_bytes: Bytes::new(1_024),
                text_bytes: Bytes::new(2_048),
            },
            localized_drafts: LocalizedDraftCapacity {
                snapshots: nz(1),
                drafts: nz(8),
                bytes: Bytes::new(2_048),
            },
            event_frames: nz(1),
            event_frame_bytes: Bytes::new(2_048),
        },
        shortcode_calls: nz(1),
        shortcode_limits: ShortcodeRenderLimits {
            arguments: nz(16),
            input_bytes: nz(2_048),
            html_bytes: nz(4_096),
            cache_key_bytes: nz(128),
        },
        scratch_slots: 1,
        scratch_bytes: SCRATCH_BYTES_COMPACT,
    }
}

fn try_prepare_profile(
    memory: &PreparedMemory<'static>,
    profile: CmsProfile,
) -> Result<PreparedCmsBundle, MemoryError> {
    let cms_demand = PreparedCmsMemory::partition_demand(profile.capacity)?;
    let sc_demand =
        PreparedShortcodeRenderer::partition_demand(profile.shortcode_calls, profile.shortcode_limits)?;
    let prepared_mem = PreparedCmsMemory::prepare(memory, REGION_CMS, profile.capacity)?;
    let shortcodes = PreparedShortcodeRenderer::prepare(
        memory,
        REGION_CMS,
        profile.shortcode_calls,
        profile.shortcode_limits,
    )?;
    let scratch = memory.buffers(
        REGION_CMS,
        profile.scratch_slots,
        Bytes::new(profile.scratch_bytes),
    )?;
    Ok(PreparedCmsBundle {
        memory: Arc::new(prepared_mem),
        shortcodes: Arc::new(shortcodes),
        scratch,
        cms_demand_bytes: u64::try_from(cms_demand.bytes.get()).unwrap_or(u64::MAX),
        shortcode_demand_bytes: u64::try_from(sc_demand.bytes.get()).unwrap_or(u64::MAX),
    })
}

fn profile_exact_demand_bytes(profile: CmsProfile) -> Result<u64, MemoryError> {
    let cms_demand = PreparedCmsMemory::partition_demand(profile.capacity)?;
    let sc_demand = PreparedShortcodeRenderer::partition_demand(
        profile.shortcode_calls,
        profile.shortcode_limits,
    )?;
    let scratch_pool = slot_pool_demand::<Buffer<'static>>(profile.scratch_slots)?;
    let scratch_buf_layout =
        Layout::array::<u8>(profile.scratch_bytes).map_err(|_| MemoryError::InvalidLayout)?;
    let scratch_bufs =
        PartitionDemand::for_repeated_layout(scratch_buf_layout, profile.scratch_slots)?;
    let total = cms_demand
        .checked_add(sc_demand)?
        .checked_add(scratch_pool)?
        .checked_add(scratch_bufs)?;
    Ok(u64::try_from(total.bytes.get()).unwrap_or(u64::MAX))
}

/// Allocate `PreparedCmsMemory`, `PreparedShortcodeRenderer`, and scratch XML buffers in `REGION_CMS`.
pub fn prepare_cms_bundle(
    memory: &PreparedMemory<'static>,
    cms_bytes: u64,
) -> BridgeResult<PreparedCmsBundle> {
    if cms_bytes == 0 {
        return Err((MandrillStatus::SubsystemDisabled, "CMS subsystem disabled"));
    }
    let std_profile = standard_cms_profile();
    let std_total = profile_exact_demand_bytes(std_profile)
        .map_err(|e| (map_memory_status(e), "CMS demand calculation failed"))?;
    let available = memory.usage(REGION_CMS).map_or(cms_bytes, |usage| {
        u64::try_from(
            usage
                .reserved
                .get()
                .saturating_sub(usage.active_backing.get()),
        )
        .unwrap_or(0)
    });
    let selected = if available >= std_total {
        std_profile
    } else {
        compact_cms_profile()
    };
    try_prepare_profile(memory, selected)
        .map_err(|e| (map_memory_status(e), "REGION_CMS preparation failed"))
}

/// Build the standard `ActionFormPolicy` honoring `CmsPlatformConfig` segment bounds.
#[must_use]
pub fn build_action_form_policy(cfg: &CmsPlatformConfig) -> ActionFormPolicy {
    let q_seg = usize::try_from(cfg.max_query_segments)
        .ok()
        .and_then(NonZeroUsize::new)
        .unwrap_or_else(|| nz(64));
    ActionFormPolicy {
        urlencoded: ByteFormPolicy {
            body: BodyLimit::new(nz(256 * 1024)),
            fields: nz(128),
            values: ByteFieldBounds {
                count: nz(64),
                bytes: nz(16_384),
            },
        },
        query_segments: q_seg,
        body_segments: nz(128),
    }
}

/// Compose a live `effect_cms::DefinitionServiceSet` via `cms! { definition_services; ... }`
/// and witness `effect_cms::compose_platform`.
#[must_use]
pub fn build_definition_services(
    definitions: Vec<ResourceDefinition>,
    cfg: &CmsPlatformConfig,
    validation_bindings: Bindings<
        effect_cms::commands::CommandInput,
        CmsBridgeError,
        MandrillRuntimeEnv,
    >,
    command_bindings: ResourceCommandBindings<CmsBridgeError, MandrillRuntimeEnv>,
) -> DefinitionServiceSet<CmsBridgeError, MandrillRuntimeEnv> {
    let default_page = usize::try_from(cfg.default_page_size)
        .ok()
        .and_then(NonZeroUsize::new)
        .unwrap_or_else(|| nz(20));
    let mut options = DefinitionServiceSetOptions::new(build_action_form_policy(cfg), default_page);
    options.resources = Some(Arc::new(DefinitionRegistry::new(definitions)));
    options.max_filter_values = usize::try_from(cfg.max_filter_values)
        .ok()
        .and_then(NonZeroUsize::new);
    options.max_query_segments = usize::try_from(cfg.max_query_segments)
        .ok()
        .and_then(NonZeroUsize::new);
    options.validation_bindings = validation_bindings;
    options.command_bindings = command_bindings;
    let services = cms! { definition_services; options: options, };
    let platform = compose_platform(services.dependencies::<
        CmsBridgeError,
        CmsBridgeError,
        CmsBridgeError,
    >(None, None));
    let _ = platform.resources();
    services
}

/// Snapshot `REGION_CMS` usage and `PreparedCmsMemory` / `PreparedShortcodeRenderer` demand.
pub fn cms_memory_stats(rt: &MandrillRuntimeInner) -> BridgeResult<MandrillCmsMemoryStats> {
    rt.cms.require_enabled()?;
    let (cms_demand, sc_demand, prepared) = rt.cms.ensure_prepared_metrics(&rt.memory)?;
    let usage = rt
        .memory
        .usage(REGION_CMS)
        .map_err(|e| (map_memory_status(e), "REGION_CMS usage unavailable"))?;
    let registered_resources =
        u32::try_from(rt.cms.resource_count()).unwrap_or(u32::MAX);
    let pending_capability_calls =
        u32::try_from(rt.cms.pending_call_count()).unwrap_or(u32::MAX);
    Ok(MandrillCmsMemoryStats {
        reserved_bytes: u64::try_from(usage.reserved.get()).unwrap_or(u64::MAX),
        committed_bytes: u64::try_from(usage.committed.get()).unwrap_or(u64::MAX),
        active_payload_bytes: u64::try_from(usage.active_payload.get()).unwrap_or(u64::MAX),
        active_backing_bytes: u64::try_from(usage.active_backing.get()).unwrap_or(u64::MAX),
        active_allocations: u64::try_from(usage.active_allocations).unwrap_or(u64::MAX),
        rejected_allocations: u64::try_from(usage.rejected_allocations).unwrap_or(u64::MAX),
        cms_prepared_demand_bytes: cms_demand,
        shortcode_demand_bytes: sc_demand,
        registered_resources,
        pending_capability_calls,
        prepared: u32::from(prepared),
        pad: 0,
    })
}

/// Validate and apply a `MandrillCmsPlatformConfig`, preparing `REGION_CMS` and verifying
/// `FreshnessPolicy` + `cms! { definition_services; ... }`.
///
/// # Safety
/// Every `BorrowedSlice` in `raw` must be valid for reads.
pub unsafe fn cms_platform_configure(
    rt: &MandrillRuntimeInner,
    raw: &MandrillCmsPlatformConfig,
) -> BridgeResult<()> {
    rt.cms.require_enabled()?;
    // SAFETY: caller guarantees valid slices in `raw`.
    let csrf_raw = unsafe { read_slice_utf8(raw.csrf_field_name) }
        .map_err(|st| (st, "invalid csrf_field_name"))?;
    // SAFETY: valid slice.
    let base_raw = unsafe { read_slice_utf8(raw.default_base_path) }
        .map_err(|st| (st, "invalid default_base_path"))?;
    // SAFETY: valid slice.
    let dash_raw = unsafe { read_slice_utf8(raw.default_dashboard_title) }
        .map_err(|st| (st, "invalid default_dashboard_title"))?;
    // SAFETY: valid slice.
    let unauth_raw = unsafe { read_slice_utf8(raw.unauthorized_message_key) }
        .map_err(|st| (st, "invalid unauthorized_message_key"))?;
    // SAFETY: valid slice.
    let forbid_raw = unsafe { read_slice_utf8(raw.forbidden_message_key) }
        .map_err(|st| (st, "invalid forbidden_message_key"))?;
    if csrf_raw.bytes().any(|b| b == 0 || b.is_ascii_whitespace()) {
        return Err((
            MandrillStatus::InvalidConfig,
            "csrf_field_name must not contain NUL or whitespace",
        ));
    }
    let route_mode = parse_route_mode(raw.route_mode)?;
    let week_secs = if raw.freshness_week_secs == 0 {
        DEFAULT_WEEK_SECS
    } else {
        raw.freshness_week_secs
    };
    let month_secs = if raw.freshness_month_secs == 0 {
        DEFAULT_MONTH_SECS.max(week_secs)
    } else {
        raw.freshness_month_secs
    };
    let _ = build_freshness_policy(week_secs, month_secs)?;
    let next = CmsPlatformConfig {
        csrf_field_name: if csrf_raw.is_empty() {
            DEFAULT_CSRF_FIELD.to_owned()
        } else {
            csrf_raw.to_owned()
        },
        default_base_path: if base_raw.trim().is_empty() {
            DEFAULT_BASE_PATH.to_owned()
        } else {
            base_raw.trim().to_owned()
        },
        default_dashboard_title: if dash_raw.trim().is_empty() {
            DEFAULT_DASHBOARD_TITLE.to_owned()
        } else {
            dash_raw.trim().to_owned()
        },
        unauthorized_message_key: unauth_raw.trim().to_owned(),
        forbidden_message_key: forbid_raw.trim().to_owned(),
        freshness_week_secs: week_secs,
        freshness_month_secs: month_secs,
        route_mode,
        default_page_size: if raw.default_page_size == 0 {
            20
        } else {
            raw.default_page_size
        },
        max_filter_values: raw.max_filter_values,
        max_query_segments: raw.max_query_segments,
    };
    let _ = rt.cms.ensure_prepared_metrics(&rt.memory)?;
    let defs = rt.cms.all_definitions();
    let _services = build_definition_services(
        defs,
        &next,
        Bindings::default(),
        ResourceCommandBindings::default(),
    );
    rt.cms.set_platform_config(next);
    Ok(())
}

/// Ensure `CmsState` has prepared regional buffers and borrow a checked-out scratch buffer.
pub fn with_cms_scratch_buffer<T>(
    cms: &CmsState,
    memory: &PreparedMemory<'static>,
    f: impl FnOnce(&mut Buffer<'static>) -> BridgeResult<T>,
) -> BridgeResult<T> {
    cms.with_prepared_bundle(memory, |bundle| {
        let mut lease = bundle
            .scratch
            .checkout()
            .map_err(|e| (map_memory_status(e), "REGION_CMS scratch buffer exhausted"))?;
        lease.clear();
        f(&mut lease)
    })
}
