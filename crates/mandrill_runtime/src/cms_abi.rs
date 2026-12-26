//! Phase R15b zero-JSON `#[repr(C)]` C-ABI definitions for `crates/effect_cms`.
//!
//! Every enum discriminant, struct size, alignment, and field offset is verified
//! at compile time below so Common Lisp CFFI (`cl/mandrill_ffi/structs.lisp`) and
//! Rust tests share a single verified wire layout.

use core::mem::{align_of, offset_of, size_of};
use native_interop::BorrowedSlice;

/// Route-mode selector value indicating "use resource definition or platform default".
pub const MANDRILL_CMS_ROUTE_MODE_DEFAULT: u32 = 2;

/// Management route layout mode (`effect_cms::definitions::ResourceManagementRouteMode`).
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillCmsRouteMode {
    Split = 0,
    Unified = 1,
}

/// Resource access action checked against `<permission_prefix>:{view,create,edit,delete}`.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillCmsAccessAction {
    View = 0,
    Create = 1,
    Edit = 2,
    Delete = 3,
}

/// Outcome discriminant produced by `mandrill_cms_access_check_resource`.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillCmsAccessDecisionKind {
    Allowed = 0,
    Bypassed = 1,
    Unauthorized = 2,
    ForbiddenRbac = 3,
    ForbiddenCsrf = 4,
    StaleRevision = 5,
}

/// Snapshot of `REGION_CMS` usage and `PreparedCmsMemory` / `PreparedShortcodeRenderer` demand.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillCmsMemoryStats {
    pub reserved_bytes: u64,
    pub committed_bytes: u64,
    pub active_payload_bytes: u64,
    pub active_backing_bytes: u64,
    pub active_allocations: u64,
    pub rejected_allocations: u64,
    pub cms_prepared_demand_bytes: u64,
    pub shortcode_demand_bytes: u64,
    pub registered_resources: u32,
    pub pending_capability_calls: u32,
    pub prepared: u32,
    pub pad: u32,
}

/// Platform-wide configuration for `effect_cms` composition, freshness policy, routes, and labels.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillCmsPlatformConfig {
    pub csrf_field_name: BorrowedSlice<u8>,
    pub default_base_path: BorrowedSlice<u8>,
    pub default_dashboard_title: BorrowedSlice<u8>,
    pub unauthorized_message_key: BorrowedSlice<u8>,
    pub forbidden_message_key: BorrowedSlice<u8>,
    pub freshness_week_secs: i64,
    pub freshness_month_secs: i64,
    pub route_mode: u32,
    pub default_page_size: u32,
    pub max_filter_values: u32,
    pub max_query_segments: u32,
}

/// Request payload for `mandrill_cms_access_check_resource`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillCmsAccessCheckRequest {
    pub kind: BorrowedSlice<u8>,
    pub user_id: BorrowedSlice<u8>,
    pub granted_permissions: BorrowedSlice<u8>,
    pub submitted_csrf: BorrowedSlice<u8>,
    pub expected_csrf: BorrowedSlice<u8>,
    pub expected_revision: u64,
    pub observed_revision: u64,
    pub action: u32,
    pub is_authenticated: u32,
    pub is_managed: u32,
    pub require_csrf: u32,
    pub flags: u32,
    pub pad: u32,
}

/// Result written by `mandrill_cms_access_check_resource`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillCmsAccessDecision {
    pub decision: u32,
    pub http_status: u32,
    pub allowed: u32,
    pub requires_csrf: u32,
}

/// Request payload for per-resource RBAC dashboard filtering and dashboard summary.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillCmsDashboardFilterRequest {
    pub user_id: BorrowedSlice<u8>,
    pub granted_permissions: BorrowedSlice<u8>,
    pub locale: BorrowedSlice<u8>,
    pub base_path: BorrowedSlice<u8>,
    pub now_unix_secs: i64,
    pub is_authenticated: u32,
    pub pad: u32,
}

/// Request payload for `mandrill_cms_route_set_resolve`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillCmsRouteResolveRequest {
    pub kind: BorrowedSlice<u8>,
    pub surface: BorrowedSlice<u8>,
    pub record_id: BorrowedSlice<u8>,
    pub base_path: BorrowedSlice<u8>,
    pub locale: BorrowedSlice<u8>,
    pub route_mode: u32,
    pub manage_view: u32,
}

/// Upload metadata validated by `mandrill_cms_media_validate_upload`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillCmsMediaUploadSpec {
    pub filename: BorrowedSlice<u8>,
    pub content_type: BorrowedSlice<u8>,
    pub url: BorrowedSlice<u8>,
    pub kind: BorrowedSlice<u8>,
    pub source_kind: BorrowedSlice<u8>,
    pub provider: BorrowedSlice<u8>,
    pub size_bytes: u64,
    pub max_bytes: u64,
}

/// Media library / picker query normalized by `mandrill_cms_media_picker_query`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillCmsMediaPickerQuery {
    pub search: BorrowedSlice<u8>,
    pub kind: BorrowedSlice<u8>,
    pub status: BorrowedSlice<u8>,
    pub sort: BorrowedSlice<u8>,
    pub limit: i64,
    pub offset: i64,
}

const _: () = {
    assert!(size_of::<MandrillCmsRouteMode>() == 4 && align_of::<MandrillCmsRouteMode>() == 4);
    assert!(
        size_of::<MandrillCmsAccessAction>() == 4 && align_of::<MandrillCmsAccessAction>() == 4
    );
    assert!(
        size_of::<MandrillCmsAccessDecisionKind>() == 4
            && align_of::<MandrillCmsAccessDecisionKind>() == 4
    );

    assert!(
        size_of::<MandrillCmsMemoryStats>() == 80 && align_of::<MandrillCmsMemoryStats>() == 8
    );
    assert!(offset_of!(MandrillCmsMemoryStats, reserved_bytes) == 0);
    assert!(offset_of!(MandrillCmsMemoryStats, committed_bytes) == 8);
    assert!(offset_of!(MandrillCmsMemoryStats, active_payload_bytes) == 16);
    assert!(offset_of!(MandrillCmsMemoryStats, active_backing_bytes) == 24);
    assert!(offset_of!(MandrillCmsMemoryStats, active_allocations) == 32);
    assert!(offset_of!(MandrillCmsMemoryStats, rejected_allocations) == 40);
    assert!(offset_of!(MandrillCmsMemoryStats, cms_prepared_demand_bytes) == 48);
    assert!(offset_of!(MandrillCmsMemoryStats, shortcode_demand_bytes) == 56);
    assert!(offset_of!(MandrillCmsMemoryStats, registered_resources) == 64);
    assert!(offset_of!(MandrillCmsMemoryStats, pending_capability_calls) == 68);
    assert!(offset_of!(MandrillCmsMemoryStats, prepared) == 72);
    assert!(offset_of!(MandrillCmsMemoryStats, pad) == 76);

    assert!(
        size_of::<MandrillCmsPlatformConfig>() == 112
            && align_of::<MandrillCmsPlatformConfig>() == 8
    );
    assert!(offset_of!(MandrillCmsPlatformConfig, csrf_field_name) == 0);
    assert!(offset_of!(MandrillCmsPlatformConfig, default_base_path) == 16);
    assert!(offset_of!(MandrillCmsPlatformConfig, default_dashboard_title) == 32);
    assert!(offset_of!(MandrillCmsPlatformConfig, unauthorized_message_key) == 48);
    assert!(offset_of!(MandrillCmsPlatformConfig, forbidden_message_key) == 64);
    assert!(offset_of!(MandrillCmsPlatformConfig, freshness_week_secs) == 80);
    assert!(offset_of!(MandrillCmsPlatformConfig, freshness_month_secs) == 88);
    assert!(offset_of!(MandrillCmsPlatformConfig, route_mode) == 96);
    assert!(offset_of!(MandrillCmsPlatformConfig, default_page_size) == 100);
    assert!(offset_of!(MandrillCmsPlatformConfig, max_filter_values) == 104);
    assert!(offset_of!(MandrillCmsPlatformConfig, max_query_segments) == 108);

    assert!(
        size_of::<MandrillCmsAccessCheckRequest>() == 120
            && align_of::<MandrillCmsAccessCheckRequest>() == 8
    );
    assert!(offset_of!(MandrillCmsAccessCheckRequest, kind) == 0);
    assert!(offset_of!(MandrillCmsAccessCheckRequest, user_id) == 16);
    assert!(offset_of!(MandrillCmsAccessCheckRequest, granted_permissions) == 32);
    assert!(offset_of!(MandrillCmsAccessCheckRequest, submitted_csrf) == 48);
    assert!(offset_of!(MandrillCmsAccessCheckRequest, expected_csrf) == 64);
    assert!(offset_of!(MandrillCmsAccessCheckRequest, expected_revision) == 80);
    assert!(offset_of!(MandrillCmsAccessCheckRequest, observed_revision) == 88);
    assert!(offset_of!(MandrillCmsAccessCheckRequest, action) == 96);
    assert!(offset_of!(MandrillCmsAccessCheckRequest, is_authenticated) == 100);
    assert!(offset_of!(MandrillCmsAccessCheckRequest, is_managed) == 104);
    assert!(offset_of!(MandrillCmsAccessCheckRequest, require_csrf) == 108);
    assert!(offset_of!(MandrillCmsAccessCheckRequest, flags) == 112);
    assert!(offset_of!(MandrillCmsAccessCheckRequest, pad) == 116);

    assert!(
        size_of::<MandrillCmsAccessDecision>() == 16
            && align_of::<MandrillCmsAccessDecision>() == 4
    );
    assert!(offset_of!(MandrillCmsAccessDecision, decision) == 0);
    assert!(offset_of!(MandrillCmsAccessDecision, http_status) == 4);
    assert!(offset_of!(MandrillCmsAccessDecision, allowed) == 8);
    assert!(offset_of!(MandrillCmsAccessDecision, requires_csrf) == 12);

    assert!(
        size_of::<MandrillCmsDashboardFilterRequest>() == 80
            && align_of::<MandrillCmsDashboardFilterRequest>() == 8
    );
    assert!(offset_of!(MandrillCmsDashboardFilterRequest, user_id) == 0);
    assert!(offset_of!(MandrillCmsDashboardFilterRequest, granted_permissions) == 16);
    assert!(offset_of!(MandrillCmsDashboardFilterRequest, locale) == 32);
    assert!(offset_of!(MandrillCmsDashboardFilterRequest, base_path) == 48);
    assert!(offset_of!(MandrillCmsDashboardFilterRequest, now_unix_secs) == 64);
    assert!(offset_of!(MandrillCmsDashboardFilterRequest, is_authenticated) == 72);
    assert!(offset_of!(MandrillCmsDashboardFilterRequest, pad) == 76);

    assert!(
        size_of::<MandrillCmsRouteResolveRequest>() == 88
            && align_of::<MandrillCmsRouteResolveRequest>() == 8
    );
    assert!(offset_of!(MandrillCmsRouteResolveRequest, kind) == 0);
    assert!(offset_of!(MandrillCmsRouteResolveRequest, surface) == 16);
    assert!(offset_of!(MandrillCmsRouteResolveRequest, record_id) == 32);
    assert!(offset_of!(MandrillCmsRouteResolveRequest, base_path) == 48);
    assert!(offset_of!(MandrillCmsRouteResolveRequest, locale) == 64);
    assert!(offset_of!(MandrillCmsRouteResolveRequest, route_mode) == 80);
    assert!(offset_of!(MandrillCmsRouteResolveRequest, manage_view) == 84);

    assert!(
        size_of::<MandrillCmsMediaUploadSpec>() == 112
            && align_of::<MandrillCmsMediaUploadSpec>() == 8
    );
    assert!(offset_of!(MandrillCmsMediaUploadSpec, filename) == 0);
    assert!(offset_of!(MandrillCmsMediaUploadSpec, content_type) == 16);
    assert!(offset_of!(MandrillCmsMediaUploadSpec, url) == 32);
    assert!(offset_of!(MandrillCmsMediaUploadSpec, kind) == 48);
    assert!(offset_of!(MandrillCmsMediaUploadSpec, source_kind) == 64);
    assert!(offset_of!(MandrillCmsMediaUploadSpec, provider) == 80);
    assert!(offset_of!(MandrillCmsMediaUploadSpec, size_bytes) == 96);
    assert!(offset_of!(MandrillCmsMediaUploadSpec, max_bytes) == 104);

    assert!(
        size_of::<MandrillCmsMediaPickerQuery>() == 80
            && align_of::<MandrillCmsMediaPickerQuery>() == 8
    );
    assert!(offset_of!(MandrillCmsMediaPickerQuery, search) == 0);
    assert!(offset_of!(MandrillCmsMediaPickerQuery, kind) == 16);
    assert!(offset_of!(MandrillCmsMediaPickerQuery, status) == 32);
    assert!(offset_of!(MandrillCmsMediaPickerQuery, sort) == 48);
    assert!(offset_of!(MandrillCmsMediaPickerQuery, limit) == 64);
    assert!(offset_of!(MandrillCmsMediaPickerQuery, offset) == 72);
};
