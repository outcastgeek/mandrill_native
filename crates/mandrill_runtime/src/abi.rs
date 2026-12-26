//! Complete zero-JSON `#[repr(C)]` C-ABI definitions for `libmandrill_runtime`.
//!
//! Every struct layout, alignment, and discriminant mirrors `cl/mandrill_ffi/structs.lisp`
//! and is verified at compile time below and at load time via `mandrill_runtime_abi_info()`.

use core::mem::{align_of, offset_of, size_of};
use native_interop::BorrowedSlice;

pub const MANDRILL_ABI_VERSION: u32 = 2;

pub type MandrillBorrowedSlice = BorrowedSlice<u8>;

// Route, response, web-security, CMS, EventRing, and OTel wire flag bitmasks.
pub const MANDRILL_EVENT_FLAG_NONE: u32 = 0;
pub const MANDRILL_EVENT_FLAG_SQL_ROWSET: u32 = 1;
pub const MANDRILL_EVENT_FLAG_SQL_TX: u32 = 2;
pub const MANDRILL_EVENT_FLAG_SQL_EXEC_SUMMARY: u32 = 3;
pub const MANDRILL_EVENT_FLAG_SQL_MIGRATION_PLAN: u32 = 4;
pub const MANDRILL_ROUTE_FLAG_TRAVERSE: u32 = 1;
pub const MANDRILL_ROUTE_FLAG_WEBSOCKET: u32 = 2;
pub const MANDRILL_RESPONSE_FLAG_STREAM: u16 = 1;
pub const MANDRILL_RESPONSE_FLAG_SSE: u16 = 2;
pub const MANDRILL_RESPONSE_FLAG_WS_CUSTOM_PING: u16 = 4;
pub const MANDRILL_WEB_FLAG_CSP_NONCE: u32 = 1;
pub const MANDRILL_WEB_FLAG_HSTS: u32 = 2;
pub const MANDRILL_WEB_FLAG_COMPRESSION: u32 = 4;
pub const MANDRILL_WEB_FLAG_CORS: u32 = 8;
pub const MANDRILL_WEB_FLAG_ETAG: u32 = 16;
pub const MANDRILL_WEB_FLAG_OUTPUT_CACHE: u32 = 32;
pub const MANDRILL_CMS_FLAG_LOCALIZED: u32 = 1;
pub const MANDRILL_CMS_FLAG_ATTACHMENTS: u32 = 2;
pub const MANDRILL_CMS_FLAG_PUBLIC_SEO: u32 = 4;
pub const MANDRILL_CMS_PAGE_LIST: u32 = 0;
pub const MANDRILL_CMS_PAGE_DETAIL: u32 = 1;
pub const MANDRILL_CMS_PAGE_FORM: u32 = 2;
pub const MANDRILL_CMS_PAGE_DASHBOARD: u32 = 3;

#[repr(C)]
pub struct MandrillRuntime {
    _opaque: [u8; 0],
}

#[repr(i32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillStatus {
    Ok = 0,
    InvalidArg = 1,
    InvalidConfig = 2,
    MemoryUnderbudget = 3,
    NoSlot = 4,
    Closed = 5,
    Timeout = 6,
    Cancelled = 7,
    NotFound = 8,
    Conflict = 9,
    Unauthorized = 10,
    Forbidden = 11,
    CommitOutcomeUnknown = 12,
    IoError = 13,
    ProtocolError = 14,
    InternalDefect = 15,
    AbiMismatch = 16,
    SubsystemDisabled = 17,
}

impl MandrillStatus {
    #[must_use]
    pub const fn as_i32(self) -> i32 {
        self as i32
    }
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillSubsystem {
    Runtime = 0,
    Memory = 1,
    EffectCore = 2,
    Tokio = 3,
    Rayon = 4,
    Server = 5,
    Html = 6,
    Sql = 7,
    Identity = 8,
    Web = 9,
    Cms = 10,
    Telemetry = 11,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillEventKind {
    None = 0,
    LifespanStartup = 1,
    LifespanShutdown = 2,
    HttpRequest = 3,
    HttpBodyChunk = 4,
    HttpClientDisconnect = 5,
    WsConnect = 6,
    WsMessageText = 7,
    WsMessageBytes = 8,
    WsDisconnect = 9,
    TimerFired = 10,
    BlockingOpComplete = 11,
    RayonCpuComplete = 12,
    HttpClientComplete = 13,
    WsClientEvent = 14,
    CacheOpComplete = 15,
    SqlOpComplete = 16,
    IdentityOpComplete = 17,
    HtmlSuspenseSlotReady = 18,
    CmsReplyComplete = 19,
    CmsCapabilityCall = 20,
    OtelFlushComplete = 21,
    PingComplete = 22,
    WsPing = 23,
    WsPong = 24,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillSqlTxMode {
    Concurrent = 0,
    Deferred = 1,
    Immediate = 2,
    Exclusive = 3,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillSqlParamKind {
    Null = 0,
    Int64 = 1,
    Float64 = 2,
    Bool = 3,
    Text = 4,
    Blob = 5,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillDatastarMode {
    Outer = 0,
    Inner = 1,
    Replace = 2,
    Prepend = 3,
    Append = 4,
    Before = 5,
    After = 6,
    Remove = 7,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillRayonJobKind {
    Sha256 = 0,
    ZstdCompress = 1,
    ZstdDecompress = 2,
    ParallelHashBatch = 3,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillPipelinePhase {
    Before = 0,
    Preconditions = 1,
    After = 2,
    OnExit = 3,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillIdentityGrantKind {
    SelfGrant = 0,
    RecentSelfGrant = 1,
    ProtectedRequest = 2,
    Permission = 3,
    Role = 4,
    Scope = 5,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillCmsCapabilityKind {
    QueryList = 0,
    QueryDetail = 1,
    ExecuteCommand = 2,
    MediaStore = 3,
    TranslateKey = 4,
}

const fn usize_to_u32(val: usize) -> u32 {
    assert!(val <= u32::MAX as usize);
    let bytes = val.to_le_bytes();
    u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]])
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MandrillAbiInfo {
    pub abi_version: u32,
    pub pointer_size: u32,
    pub abi_info_size: u32,
    pub abi_info_align: u32,
    pub budget_config_size: u32,
    pub budget_config_align: u32,
    pub demand_report_size: u32,
    pub demand_report_align: u32,
    pub event_size: u32,
    pub event_align: u32,
    pub error_detail_size: u32,
    pub error_detail_align: u32,
    pub memory_stats_size: u32,
    pub memory_stats_align: u32,
    pub shutdown_report_size: u32,
    pub shutdown_report_align: u32,
    pub header_pair_size: u32,
    pub http_request_head_size: u32,
    pub http_response_head_size: u32,
    pub sql_param_size: u32,
    pub sql_cell_size: u32,
    pub identity_auth_ctx_size: u32,
    pub web_security_config_size: u32,
    pub otel_span_spec_size: u32,
}

impl MandrillAbiInfo {
    #[must_use]
    pub const fn current() -> Self {
        Self {
            abi_version: MANDRILL_ABI_VERSION,
            pointer_size: usize_to_u32(size_of::<usize>()),
            abi_info_size: usize_to_u32(size_of::<Self>()),
            abi_info_align: usize_to_u32(align_of::<Self>()),
            budget_config_size: usize_to_u32(size_of::<MandrillBudgetConfig>()),
            budget_config_align: usize_to_u32(align_of::<MandrillBudgetConfig>()),
            demand_report_size: usize_to_u32(size_of::<MandrillDemandReport>()),
            demand_report_align: usize_to_u32(align_of::<MandrillDemandReport>()),
            event_size: usize_to_u32(size_of::<MandrillEvent>()),
            event_align: usize_to_u32(align_of::<MandrillEvent>()),
            error_detail_size: usize_to_u32(size_of::<MandrillErrorDetail>()),
            error_detail_align: usize_to_u32(align_of::<MandrillErrorDetail>()),
            memory_stats_size: usize_to_u32(size_of::<MandrillMemoryStats>()),
            memory_stats_align: usize_to_u32(align_of::<MandrillMemoryStats>()),
            shutdown_report_size: usize_to_u32(size_of::<MandrillShutdownReport>()),
            shutdown_report_align: usize_to_u32(align_of::<MandrillShutdownReport>()),
            header_pair_size: usize_to_u32(size_of::<MandrillHeaderPair>()),
            http_request_head_size: usize_to_u32(size_of::<MandrillHttpRequestHead>()),
            http_response_head_size: usize_to_u32(size_of::<MandrillHttpResponseHead>()),
            sql_param_size: usize_to_u32(size_of::<MandrillSqlParam>()),
            sql_cell_size: usize_to_u32(size_of::<MandrillSqlCell>()),
            identity_auth_ctx_size: usize_to_u32(size_of::<MandrillIdentityAuthCtx>()),
            web_security_config_size: usize_to_u32(size_of::<MandrillWebSecurityConfig>()),
            otel_span_spec_size: usize_to_u32(size_of::<MandrillOtelSpanSpec>()),
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillBudgetConfig {
    pub process_bytes: u64,
    pub event_ring_capacity: u32,
    pub event_ring_producers: u32,
    pub event_ring_takers: u32,
    pub panic_message_bytes: u32,
    pub event_ring_bytes: u64,
    pub tokio_workers: u32,
    pub tokio_task_admission: u32,
    pub tokio_blocking_admission: u32,
    pub tokio_timers: u32,
    pub tokio_bytes: u64,
    pub rayon_workers: u32,
    pub rayon_admission: u32,
    pub rayon_bytes: u64,
    pub server_bytes: u64,
    pub html_bytes: u64,
    pub cms_bytes: u64,
    pub sql_bytes: u64,
    pub identity_bytes: u64,
    pub web_bytes: u64,
    pub otel_bytes: u64,
    pub tracing_bytes: u64,
    pub error_detail_bytes: u32,
    pub diagnostic_capacity: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillDemandReport {
    pub min_process_bytes: u64,
    pub min_event_ring_bytes: u64,
    pub min_tokio_bytes: u64,
    pub min_rayon_bytes: u64,
    pub min_total_root_bytes: u64,
    pub required_alignment: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MandrillEvent {
    pub kind: u32,
    pub status: i32,
    pub op_id: u64,
    pub resource_id: u64,
    pub aux_id: u64,
    pub flags: u32,
    pub payload_len: u32,
    pub payload_ptr: *const u8,
    pub trace_id_hi: u64,
    pub trace_id_lo: u64,
}

// SAFETY: `MandrillEvent` is plain wire data moved through regional `PreparedQueue`;
// non-null `payload_ptr` refers strictly to immutable regional storage until released.
unsafe impl Send for MandrillEvent {}
// SAFETY: `payload_ptr` is strictly immutable regional storage.
unsafe impl Sync for MandrillEvent {}

impl MandrillEvent {
    #[must_use]
    pub const fn empty() -> Self {
        Self {
            kind: MandrillEventKind::None as u32,
            status: MandrillStatus::Ok as i32,
            op_id: 0,
            resource_id: 0,
            aux_id: 0,
            flags: 0,
            payload_len: 0,
            payload_ptr: core::ptr::null(),
            trace_id_hi: 0,
            trace_id_lo: 0,
        }
    }
}

impl Default for MandrillEvent {
    fn default() -> Self {
        Self::empty()
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillErrorDetail {
    pub subsystem: u32,
    pub status: i32,
    pub trace_id_hi: u64,
    pub trace_id_lo: u64,
    pub span_id: u64,
    pub message: BorrowedSlice<u8>,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillMemoryStats {
    pub root_committed_bytes: u64,
    pub active_payload_bytes: u64,
    pub active_backing_bytes: u64,
    pub active_allocations: u64,
    pub rejected_allocations: u64,
    pub program_live_payload_bytes: u64,
    pub aws_lc_allocation_calls: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillShutdownReport {
    pub leaked_bytes: u64,
    pub unsettled_handles: u64,
    pub audited_partitions: u32,
    pub status: i32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillHeaderPair {
    pub name: BorrowedSlice<u8>,
    pub value: BorrowedSlice<u8>,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillHttpRequestHead {
    pub request_id: u64,
    pub route_id: u32,
    pub header_count: u32,
    pub method: BorrowedSlice<u8>,
    pub path: BorrowedSlice<u8>,
    pub query: BorrowedSlice<u8>,
    pub csp_nonce: BorrowedSlice<u8>,
    pub locale_tag: BorrowedSlice<u8>,
    pub trace_id_hi: u64,
    pub trace_id_lo: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillHttpResponseHead {
    pub status_code: u16,
    pub flags: u16,
    pub header_count: u32,
    pub headers_ptr: *const MandrillHeaderPair,
    pub content_type: BorrowedSlice<u8>,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillHttpClientRequest {
    pub method: BorrowedSlice<u8>,
    pub url: BorrowedSlice<u8>,
    pub headers_ptr: *const MandrillHeaderPair,
    pub header_count: u32,
    pub timeout_ms: u32,
    pub body: BorrowedSlice<u8>,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillRouteSpec {
    pub route_id: u32,
    pub flags: u32,
    pub name: BorrowedSlice<u8>,
    pub pattern: BorrowedSlice<u8>,
    pub method: BorrowedSlice<u8>,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillPipelineStageSpec {
    pub phase: u32,
    pub order: u32,
    pub stage_name: BorrowedSlice<u8>,
    pub key: BorrowedSlice<u8>,
    pub value: BorrowedSlice<u8>,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillSqlParam {
    pub kind: u32,
    pub bool_val: u32,
    pub int_val: i64,
    pub float_val: f64,
    pub bytes: BorrowedSlice<u8>,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillSqlCell {
    pub kind: u32,
    pub bool_val: u32,
    pub int_val: i64,
    pub float_val: f64,
    pub bytes: BorrowedSlice<u8>,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillSqlMigrationSpec {
    pub version: i64,
    pub reversible: u32,
    pub pad: u32,
    pub description: BorrowedSlice<u8>,
    pub up_sql: BorrowedSlice<u8>,
    pub down_sql: BorrowedSlice<u8>,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillCookieSameSite {
    Lax = 0,
    Strict = 1,
    None = 2,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillIdentityConfig {
    pub auth_cookie_name: BorrowedSlice<u8>,
    pub flash_cookie_name: BorrowedSlice<u8>,
    pub cookie_path: BorrowedSlice<u8>,
    pub session_ttl_secs: i64,
    pub recent_auth_window_secs: i64,
    pub pbkdf2_iterations: u32,
    pub cookie_same_site: u32,
    pub cookie_secure: u32,
    pub lockout_on_failure: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillIdentityAuthCtx {
    pub is_authenticated: u32,
    pub grant_mask: u32,
    pub policy_revision: u64,
    pub user_id: BorrowedSlice<u8>,
    pub concurrency_stamp: BorrowedSlice<u8>,
    pub csrf_token: BorrowedSlice<u8>,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillWebSecurityConfig {
    pub feature_flags: u32,
    pub hsts_max_age_secs: u32,
    pub max_body_bytes: u64,
    pub csp_policy: BorrowedSlice<u8>,
    pub cors_origin: BorrowedSlice<u8>,
    pub static_dir: BorrowedSlice<u8>,
    pub default_locale: BorrowedSlice<u8>,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillCmsResourceSpec {
    pub kind: BorrowedSlice<u8>,
    pub singular_label: BorrowedSlice<u8>,
    pub plural_label: BorrowedSlice<u8>,
    pub permission_prefix: BorrowedSlice<u8>,
    pub default_page_size: u32,
    pub flags: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillCmsFormFieldSpec {
    pub section_key: BorrowedSlice<u8>,
    pub section_title: BorrowedSlice<u8>,
    pub section_description: BorrowedSlice<u8>,
    pub key: BorrowedSlice<u8>,
    pub field_kind: BorrowedSlice<u8>,
    pub name: BorrowedSlice<u8>,
    pub input_id: BorrowedSlice<u8>,
    pub label: BorrowedSlice<u8>,
    pub placeholder: BorrowedSlice<u8>,
    pub help_text: BorrowedSlice<u8>,
    pub description: BorrowedSlice<u8>,
    pub secondary_name: BorrowedSlice<u8>,
    pub secondary_id: BorrowedSlice<u8>,
    pub default_value: BorrowedSlice<u8>,
    pub secondary_value: BorrowedSlice<u8>,
    pub options_ptr: *const MandrillHeaderPair,
    pub options_len: usize,
    pub rows: i64,
    pub required: u32,
    pub reserved: u32,
    pub editor_sink_id: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillOtelSpanSpec {
    pub name: BorrowedSlice<u8>,
    pub traceparent: BorrowedSlice<u8>,
    pub span_kind: u32,
    pub log_level: u32,
}

// Compile-time ABI layout contract mirrored by `cl/mandrill_ffi/abi-check.lisp`.
#[cfg(target_pointer_width = "64")]
const _: () = {
    assert!(size_of::<BorrowedSlice<u8>>() == 16 && align_of::<BorrowedSlice<u8>>() == 8);
    assert!(size_of::<MandrillAbiInfo>() == 96 && align_of::<MandrillAbiInfo>() == 4);
    assert!(size_of::<MandrillHttpClientRequest>() == 64);
    assert!(size_of::<MandrillIdentityConfig>() == 80 && align_of::<MandrillIdentityConfig>() == 8);
    assert!(size_of::<MandrillRouteSpec>() == 56);
    assert!(size_of::<MandrillPipelineStageSpec>() == 56);
    assert!(size_of::<MandrillSqlMigrationSpec>() == 64);
    assert!(size_of::<MandrillCmsResourceSpec>() == 72);
    assert!(size_of::<MandrillCmsFormFieldSpec>() == 280);
    assert!(offset_of!(MandrillBudgetConfig, process_bytes) == 0);
    assert!(offset_of!(MandrillBudgetConfig, event_ring_bytes) == 24);
    assert!(offset_of!(MandrillBudgetConfig, tokio_bytes) == 48);
    assert!(offset_of!(MandrillBudgetConfig, rayon_bytes) == 64);
    assert!(offset_of!(MandrillEvent, kind) == 0);
    assert!(offset_of!(MandrillEvent, op_id) == 8);
    assert!(offset_of!(MandrillEvent, payload_ptr) == 40);
    assert!(offset_of!(MandrillEvent, trace_id_hi) == 48);
};
