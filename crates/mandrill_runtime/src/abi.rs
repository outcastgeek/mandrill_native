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
pub const MANDRILL_EVENT_FLAG_SQL_CURSOR: u32 = 5;

// Phase R13: SQL pool/connect option bitmasks (1:1 with ACL2 Domain 20 `sql-config-kernel.lisp`).
pub const MANDRILL_SQL_FLAG_MVCC: u32 = 1 << 0;
pub const MANDRILL_SQL_FLAG_READ_ONLY: u32 = 1 << 1;
pub const MANDRILL_SQL_FLAG_CREATE_IF_MISSING: u32 = 1 << 2;
pub const MANDRILL_SQL_FLAG_SHARED_CACHE: u32 = 1 << 3;
pub const MANDRILL_SQL_FLAG_IMMUTABLE: u32 = 1 << 4;
pub const MANDRILL_SQL_FLAG_TEST_BEFORE_ACQUIRE: u32 = 1 << 5;
pub const MANDRILL_SQL_FLAG_FOREIGN_KEYS: u32 = 1 << 6;
pub const MANDRILL_SQL_FLAG_LOG_STATEMENTS: u32 = 1 << 7;
pub const MANDRILL_SQL_FLAG_LOG_SLOW_STATEMENTS: u32 = 1 << 8;
pub const MANDRILL_SQL_FLAGS_VALID_MASK: u32 = 511;

pub const MANDRILL_SQL_EXP_ATTACH: u32 = 1 << 0;
pub const MANDRILL_SQL_EXP_CUSTOM_TYPES: u32 = 1 << 1;
pub const MANDRILL_SQL_EXP_GENERATED_COLUMNS: u32 = 1 << 2;
pub const MANDRILL_SQL_EXP_INDEX_METHOD: u32 = 1 << 3;
pub const MANDRILL_SQL_EXP_MATERIALIZED_VIEWS: u32 = 1 << 4;
pub const MANDRILL_SQL_EXP_MULTIPROCESS_WAL: u32 = 1 << 5;
pub const MANDRILL_SQL_EXP_MVCC_PASSIVE_CHECKPOINT: u32 = 1 << 6;
pub const MANDRILL_SQL_EXP_VACUUM: u32 = 1 << 7;
pub const MANDRILL_SQL_EXP_WITHOUT_ROWID: u32 = 1 << 8;
pub const MANDRILL_SQL_EXP_VALID_MASK: u32 = 511;

pub const MANDRILL_SQL_SYNC_FLAG_BOOTSTRAP_IF_EMPTY: u32 = 1 << 0;
pub const MANDRILL_SQL_SYNC_FLAG_LOGICAL_MVCC_PULL: u32 = 1 << 1;
pub const MANDRILL_SQL_SYNC_FLAG_PAGE_STREAM_PULL: u32 = 1 << 2;
pub const MANDRILL_SQL_SYNC_FLAGS_VALID_MASK: u32 = 15;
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

// Canonical regional partition indices for `mandrill_runtime_region_usage`.
pub const MANDRILL_REGION_EVENT_RING: u32 = 0;
pub const MANDRILL_REGION_TOKIO: u32 = 1;
pub const MANDRILL_REGION_RAYON: u32 = 2;
pub const MANDRILL_REGION_SERVER: u32 = 3;
pub const MANDRILL_REGION_HTML: u32 = 4;
pub const MANDRILL_REGION_CMS: u32 = 5;
pub const MANDRILL_REGION_SQL: u32 = 6;
pub const MANDRILL_REGION_IDENTITY: u32 = 7;
pub const MANDRILL_REGION_WEB: u32 = 8;
pub const MANDRILL_REGION_OTEL: u32 = 9;
pub const MANDRILL_REGION_TRACING: u32 = 10;
pub const MANDRILL_REGION_PROCESS: u32 = 11;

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
    RowLimit = 18,
    MaintenanceRequired = 19,
    ReplicaNotAuthoritative = 20,
    RequiresTwoFactor = 21,
    MissingCapability = 22,
    StaleGrant = 23,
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
    OtelExportRequest = 25,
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

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillMemoryPolicy {
    BoundedAllocation = 0,
    PreparedReuse = 1,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillPanicOverflow {
    Utf8Prefix = 0,
    Summary = 1,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillDiagnosticOverflow {
    DiscardOldest = 0,
    DiscardNewest = 1,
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

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillRuntimePolicyConfig {
    pub memory_policy: u32,
    pub custom_alignment: u64,
    pub provider_drain_observers: u32,
    pub event_ring_cleanup_entries: u32,
    pub run_frames_cancellation_listeners: u32,
    pub run_frames_child_groups: u32,
    pub panic_message_overflow: u32,
    pub inflight_capacity: u32,
    pub teardown_task_abort_ms: u32,
    pub teardown_drain_timeout_ms: u32,
    pub diagnostic_overflow: u32,
    pub tokio_max_blocking_threads: u32,
    pub tokio_worker_stack_bytes: u64,
    pub tokio_thread_keep_alive_ms: u32,
    pub install_os_signal_cancel: u32,
    pub rayon_stack_bytes: u64,
    pub rayon_thread_name_prefix: MandrillBorrowedSlice,
}

impl MandrillRuntimePolicyConfig {
    /// Construct a policy config populated with exact canonical runtime defaults.
    #[must_use]
    pub const fn defaults() -> Self {
        Self {
            memory_policy: MandrillMemoryPolicy::BoundedAllocation as u32,
            custom_alignment: 0,
            provider_drain_observers: 2,
            event_ring_cleanup_entries: 4,
            run_frames_cancellation_listeners: 4,
            run_frames_child_groups: 0,
            panic_message_overflow: MandrillPanicOverflow::Utf8Prefix as u32,
            inflight_capacity: 0,
            teardown_task_abort_ms: 250,
            teardown_drain_timeout_ms: 5000,
            diagnostic_overflow: MandrillDiagnosticOverflow::DiscardOldest as u32,
            tokio_max_blocking_threads: 0,
            tokio_worker_stack_bytes: 0,
            tokio_thread_keep_alive_ms: 0,
            install_os_signal_cancel: 0,
            rayon_stack_bytes: 0,
            rayon_thread_name_prefix: BorrowedSlice::from_slice(&[]),
        }
    }
}

impl Default for MandrillRuntimePolicyConfig {
    fn default() -> Self {
        Self::defaults()
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillRegionUsage {
    pub reserved: u64,
    pub committed: u64,
    pub retained_backing: u64,
    pub high_water_retained: u64,
    pub active_payload: u64,
    pub active_backing: u64,
    pub high_water_backing: u64,
    pub active_allocations: u64,
    pub rejected_allocations: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillMemoryReportFull {
    pub reserved: u64,
    pub committed: u64,
    pub backing: u64,
    pub control: u64,
    pub partition_storage: u64,
    pub padding: u64,
    pub unassigned: u64,
    pub alignment: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillSlotPoolUsage {
    pub capacity: u64,
    pub active: u64,
    pub high_water_active: u64,
    pub retired: u64,
    pub closed: u64,
    pub attempts: u64,
    pub refusals: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillRunFramesUsage {
    pub work: MandrillSlotPoolUsage,
    pub cleanup: MandrillSlotPoolUsage,
    pub cancellations: MandrillSlotPoolUsage,
    pub child_cancellations: MandrillSlotPoolUsage,
    pub has_cancellations: u32,
    pub has_child_cancellations: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillProgramAllocatorUsage {
    pub allocation_calls: u64,
    pub refused_calls: u64,
    pub deallocation_calls: u64,
    pub live_payload: u64,
    pub high_water_payload: u64,
    pub bootstrap_reserved: u64,
    pub process_reserved: u64,
    pub bootstrap_allocation_calls: u64,
    pub bootstrap_refused_calls: u64,
    pub bootstrap_live_payload: u64,
    pub process_allocation_calls: u64,
    pub process_refused_calls: u64,
    pub process_live_payload: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MandrillServerConfig {
    pub protocols: u32,
    pub has_http1_limits: u32,
    pub http1_max_headers: usize,
    pub http1_read_buffer_bytes: usize,
    pub has_http1_header_timeout: u32,
    pub http1_header_timeout_ms: u64,
    pub has_http2_limits: u32,
    pub http2_max_header_list_bytes: u32,
    pub http2_max_frame_bytes: u32,
    pub http2_stream_window_bytes: u32,
    pub http2_connection_window_bytes: u32,
    pub http2_max_send_buffer_bytes: usize,
    pub has_http2_reset_limits: u32,
    pub http2_pending_accept_resets: usize,
    pub http2_local_error_resets: usize,
    pub has_first_head_timeout: u32,
    pub first_head_timeout_ms: u64,
    pub has_idle_timeout: u32,
    pub idle_timeout_ms: u64,
    pub body_frames: usize,
    pub body_chunk_bytes: usize,
    pub drain_timeout_ms: u64,
    pub has_response_limits: u32,
    pub resp_head_fields: usize,
    pub resp_head_bytes: usize,
    pub resp_data_frame_bytes: usize,
    pub resp_trailer_fields: usize,
    pub resp_trailer_bytes: usize,
    pub has_overload_reply: u32,
    pub overload_status: u16,
    pub pad0: u16,
    pub overload_body_preset: u32,
    pub has_host_capacity: u32,
    pub max_connections: usize,
    pub requests_per_connection: usize,
    pub children_per_connection: usize,
    pub terminal_origins: usize,
    pub has_request_queue: u32,
    pub queue_capacity: usize,
    pub queue_waiters: usize,
    pub queue_wait_ms: u64,
    pub enable_body_channels: u32,
    pub enable_native_bytes_pool: u32,
    pub enable_json_writer_pool: u32,
    pub pad1: u32,
}

impl MandrillServerConfig {
    /// Construct a server configuration populated with canonical defaults.
    #[must_use]
    pub const fn defaults() -> Self {
        Self {
            protocols: 2,
            has_http1_limits: 0,
            http1_max_headers: 0,
            http1_read_buffer_bytes: 0,
            has_http1_header_timeout: 0,
            http1_header_timeout_ms: 0,
            has_http2_limits: 0,
            http2_max_header_list_bytes: 0,
            http2_max_frame_bytes: 0,
            http2_stream_window_bytes: 0,
            http2_connection_window_bytes: 0,
            http2_max_send_buffer_bytes: 0,
            has_http2_reset_limits: 0,
            http2_pending_accept_resets: 0,
            http2_local_error_resets: 0,
            has_first_head_timeout: 0,
            first_head_timeout_ms: 0,
            has_idle_timeout: 0,
            idle_timeout_ms: 0,
            body_frames: 64,
            body_chunk_bytes: 65_536,
            drain_timeout_ms: 2_000,
            has_response_limits: 0,
            resp_head_fields: 0,
            resp_head_bytes: 0,
            resp_data_frame_bytes: 0,
            resp_trailer_fields: 0,
            resp_trailer_bytes: 0,
            has_overload_reply: 0,
            overload_status: 503,
            pad0: 0,
            overload_body_preset: 0,
            has_host_capacity: 0,
            max_connections: 0,
            requests_per_connection: 0,
            children_per_connection: 0,
            terminal_origins: 0,
            has_request_queue: 0,
            queue_capacity: 0,
            queue_waiters: 0,
            queue_wait_ms: 0,
            enable_body_channels: 0,
            enable_native_bytes_pool: 0,
            enable_json_writer_pool: 0,
            pad1: 0,
        }
    }
}

impl Default for MandrillServerConfig {
    fn default() -> Self {
        Self::defaults()
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillWsOptions {
    pub read_buffer_bytes: usize,
    pub write_buffer_bytes: usize,
    pub max_write_buffer_bytes: usize,
    pub max_frame_bytes: usize,
    pub max_message_bytes: usize,
    pub receive_buffer_bytes: usize,
    pub close_timeout_ms: u64,
    pub accept_unmasked_frames: u32,
    pub protocol_count: u32,
    pub protocols_ptr: *const MandrillBorrowedSlice,
}

impl MandrillWsOptions {
    /// Construct WebSocket options populated with canonical defaults.
    #[must_use]
    pub const fn defaults() -> Self {
        Self {
            read_buffer_bytes: 65_536,
            write_buffer_bytes: 65_536,
            max_write_buffer_bytes: 262_144,
            max_frame_bytes: 65_536,
            max_message_bytes: 65_536,
            receive_buffer_bytes: 65_536,
            close_timeout_ms: 2_000,
            accept_unmasked_frames: 0,
            protocol_count: 0,
            protocols_ptr: core::ptr::null(),
        }
    }
}

impl Default for MandrillWsOptions {
    fn default() -> Self {
        Self::defaults()
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MandrillMultipartPolicy {
    pub body_bytes: usize,
    pub part_bytes: usize,
    pub header_bytes: usize,
    pub max_headers: usize,
    pub parts: usize,
    pub field_bytes: usize,
    pub memory_bytes: usize,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MandrillSsePolicy {
    pub frame_bytes: usize,
    pub cursor_bytes: usize,
}

// ---------------------------------------------------------------------------
// Phase R12: Full `crates/effect_server_web` ABI Enums & Structs
// ---------------------------------------------------------------------------

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillForwardedHeaderKind {
    None = 0,
    Standard = 1,
    Legacy = 2,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillMissingMessagePolicy {
    Fail = 0,
    Key = 1,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillMaintenanceMode {
    Open = 0,
    ReadOnly = 1,
    Draining = 2,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillAdmissionClass {
    Read = 0,
    Mutation = 1,
    NewSession = 2,
    Operational = 3,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillProbeRole {
    Health = 0,
    Readiness = 1,
    Liveness = 2,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillSignalState {
    Available = 0,
    Unavailable = 1,
    TimedOut = 2,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillWebPolicyConfig {
    pub feature_flags: u32,
    pub hsts_include_subdomains: u32,
    pub hsts_preload: u32,
    pub cors_credentials: u32,
    pub hsts_max_age_secs: u64,
    pub max_body_bytes: u64,
    pub cors_max_age_secs: u64,
    pub forwarded_header_kind: u32,
    pub forwarded_max_hops: u32,
    pub method_override_form_max_bytes: u64,
    pub static_append_index: u32,
    pub compression_level: i32,
    pub csp_policy: BorrowedSlice<u8>,
    pub referrer_policy: BorrowedSlice<u8>,
    pub frame_options: BorrowedSlice<u8>,
    pub cors_origins: BorrowedSlice<u8>,
    pub cors_methods: BorrowedSlice<u8>,
    pub cors_headers: BorrowedSlice<u8>,
    pub cors_expose_headers: BorrowedSlice<u8>,
    pub forwarded_peers: BorrowedSlice<u8>,
    pub method_override_methods: BorrowedSlice<u8>,
    pub method_override_header: BorrowedSlice<u8>,
    pub method_override_form_field: BorrowedSlice<u8>,
    pub static_prefix: BorrowedSlice<u8>,
    pub static_dir: BorrowedSlice<u8>,
    pub default_locale: BorrowedSlice<u8>,
}

impl MandrillWebPolicyConfig {
    /// Construct a Layer-1 web security policy configuration with empty defaults.
    #[must_use]
    pub const fn defaults() -> Self {
        let empty = BorrowedSlice::from_slice(&[]);
        Self {
            feature_flags: 0,
            hsts_include_subdomains: 0,
            hsts_preload: 0,
            cors_credentials: 0,
            hsts_max_age_secs: 0,
            max_body_bytes: 0,
            cors_max_age_secs: 0,
            forwarded_header_kind: MandrillForwardedHeaderKind::None as u32,
            forwarded_max_hops: 0,
            method_override_form_max_bytes: 0,
            static_append_index: 0,
            compression_level: 0,
            csp_policy: empty,
            referrer_policy: empty,
            frame_options: empty,
            cors_origins: empty,
            cors_methods: empty,
            cors_headers: empty,
            cors_expose_headers: empty,
            forwarded_peers: empty,
            method_override_methods: empty,
            method_override_header: empty,
            method_override_form_field: empty,
            static_prefix: empty,
            static_dir: empty,
            default_locale: empty,
        }
    }
}

impl Default for MandrillWebPolicyConfig {
    fn default() -> Self {
        Self::defaults()
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MandrillI18nLimitsConfig {
    pub max_resource_bytes: u64,
    pub max_depth: u32,
    pub max_keys: u32,
    pub max_key_bytes: u32,
    pub max_value_bytes: u32,
    pub max_message_bytes: u32,
    pub missing_policy: u32,
    pub max_generations: u32,
    pub max_resources: u32,
}

impl MandrillI18nLimitsConfig {
    /// Construct canonical bounded i18n catalog limits.
    #[must_use]
    pub const fn defaults() -> Self {
        Self {
            max_resource_bytes: 256 * 1024,
            max_depth: 16,
            max_keys: 2048,
            max_key_bytes: 256,
            max_value_bytes: 4096,
            max_message_bytes: 64 * 1024,
            missing_policy: MandrillMissingMessagePolicy::Fail as u32,
            max_generations: 4,
            max_resources: 16,
        }
    }
}

impl Default for MandrillI18nLimitsConfig {
    fn default() -> Self {
        Self::defaults()
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillOutputCacheConfig {
    pub name: BorrowedSlice<u8>,
    pub vary_headers: BorrowedSlice<u8>,
    pub response_bytes: u64,
    pub key_bytes: u64,
    pub entries: u32,
    pub maximum_active: u32,
    pub retain_ms: u64,
    pub vary_query: u32,
    pub max_dependencies: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillOutputCacheStats {
    pub hits: u64,
    pub misses: u64,
    pub bypasses: u64,
    pub invalidations: u64,
    pub entries: u64,
    pub generation: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillAvailabilityProbeSpec {
    pub name: BorrowedSlice<u8>,
    pub role: u32,
    pub required: u32,
    pub initial_state: u32,
    pub simulated_delay_ms: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillAvailabilityConfig {
    pub service: BorrowedSlice<u8>,
    pub probes_ptr: *const MandrillAvailabilityProbeSpec,
    pub probes_len: usize,
    pub per_probe_timeout_ms: u64,
    pub overall_timeout_ms: u64,
    pub parallelism: u32,
    pub use_maintenance_traffic_ready: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillDiagnosticsSnapshot {
    pub timestamp_unix_ms: u64,
    pub process_id: u32,
    pub cpu_available: u32,
    pub cpu_us: u64,
    pub peak_rss_available: u32,
    pub working_set_available: u32,
    pub peak_rss_bytes: u64,
    pub working_set_bytes: u64,
    pub active_operations: u64,
    pub gc_collections_available: u32,
    pub managed_thread_pool_available: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillPrometheusHostConfig {
    pub bind_addr: BorrowedSlice<u8>,
    pub scrape_path: BorrowedSlice<u8>,
    pub max_output_bytes: u64,
    pub concurrent_scrapes: u32,
    pub protocols: u32,
}

// ---------------------------------------------------------------------------
// Phase R13: Full `crates/effect_sql` ABI Enums & Structs
// ---------------------------------------------------------------------------

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillSqlMigrationDirection {
    Up = 0,
    Down = 1,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillSqlOperationKind {
    Execute = 0,
    Query = 1,
    First = 2,
    Scalar = 3,
    Fold = 4,
    Batch = 5,
    Transaction = 6,
    Savepoint = 7,
    Migration = 8,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillSqlPoolOpenConfig {
    pub url: BorrowedSlice<u8>,
    pub vfs: BorrowedSlice<u8>,
    pub encryption_cipher: BorrowedSlice<u8>,
    pub encryption_hexkey: BorrowedSlice<u8>,
    pub sync_remote_url: BorrowedSlice<u8>,
    pub sync_auth_token: BorrowedSlice<u8>,
    pub sync_client_name: BorrowedSlice<u8>,
    pub pragmas_ptr: *const MandrillHeaderPair,
    pub pragmas_len: usize,
    pub busy_timeout_ms: u64,
    pub acquire_timeout_ms: u64,
    pub idle_timeout_ms: u64,
    pub max_lifetime_ms: u64,
    pub sync_long_poll_timeout_ms: u64,
    pub max_connections: u32,
    pub min_connections: u32,
    pub flags: u32,
    pub experimental_features_mask: u32,
    pub statement_cache_capacity: u32,
    pub sync_flags: u32,
    pub prepared_sessions: u32,
    pub prepared_row_lanes: u32,
    pub prepared_rows_per_lane: u32,
    pub max_rows_limit: u32,
}

impl MandrillSqlPoolOpenConfig {
    /// Construct a SQL pool configuration populated with canonical defaults.
    #[must_use]
    pub const fn defaults() -> Self {
        let empty = BorrowedSlice::from_slice(&[]);
        Self {
            url: empty,
            vfs: empty,
            encryption_cipher: empty,
            encryption_hexkey: empty,
            sync_remote_url: empty,
            sync_auth_token: empty,
            sync_client_name: empty,
            pragmas_ptr: core::ptr::null(),
            pragmas_len: 0,
            busy_timeout_ms: 5_000,
            acquire_timeout_ms: 0,
            idle_timeout_ms: 0,
            max_lifetime_ms: 0,
            sync_long_poll_timeout_ms: 0,
            max_connections: 4,
            min_connections: 0,
            flags: MANDRILL_SQL_FLAG_CREATE_IF_MISSING | MANDRILL_SQL_FLAG_FOREIGN_KEYS,
            experimental_features_mask: 0,
            statement_cache_capacity: 100,
            sync_flags: 0,
            prepared_sessions: 0,
            prepared_row_lanes: 0,
            prepared_rows_per_lane: 0,
            max_rows_limit: 0,
        }
    }
}

impl Default for MandrillSqlPoolOpenConfig {
    fn default() -> Self {
        Self::defaults()
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillSqlCursorOpenSpec {
    pub pool_id: u64,
    pub tx_id: u64,
    pub sql: BorrowedSlice<u8>,
    pub params_ptr: *const MandrillSqlParam,
    pub param_count: usize,
    pub max_rows: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillSqlMigrationSpecV2 {
    pub version: i64,
    pub reversible: u32,
    pub no_tx: u32,
    pub description: BorrowedSlice<u8>,
    pub up_sql: BorrowedSlice<u8>,
    pub down_sql: BorrowedSlice<u8>,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillSqlMigrateRequest {
    pub pool_id: u64,
    pub journal: BorrowedSlice<u8>,
    pub migrations_ptr: *const MandrillSqlMigrationSpecV2,
    pub migration_count: usize,
    pub count: usize,
    pub allow_maintenance: u32,
    pub step_applied: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MandrillSqlDirtyMigrationInfo {
    pub has_dirty: u32,
    pub direction: u32,
    pub version: i64,
    pub name_len: u32,
    pub checksum_len: u32,
    pub name: [u8; 256],
    pub checksum: [u8; 64],
}

impl MandrillSqlDirtyMigrationInfo {
    /// Construct an empty dirty-migration record (`has_dirty == 0`).
    #[must_use]
    pub const fn empty() -> Self {
        Self {
            has_dirty: 0,
            direction: MandrillSqlMigrationDirection::Up as u32,
            version: 0,
            name_len: 0,
            checksum_len: 0,
            name: [0; 256],
            checksum: [0; 64],
        }
    }
}

impl Default for MandrillSqlDirtyMigrationInfo {
    fn default() -> Self {
        Self::empty()
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillSqlObservationSnapshot {
    pub completed: u64,
    pub succeeded: u64,
    pub failed: u64,
    pub defected: u64,
    pub interrupted: u64,
    pub cleanup_failed: u64,
    pub diagnostics_recorded: u64,
    pub last_duration_ns: u64,
    pub last_result_count: u64,
    pub has_last_result_count: u32,
    pub last_operation: u32,
    pub op_counts: [u64; 9],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillSqlVerificationQuerySpec {
    pub name: BorrowedSlice<u8>,
    pub sql: BorrowedSlice<u8>,
    pub check_expected_params: u32,
    pub expected_params: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillSqlVerifyCatalogRequest {
    pub journal: BorrowedSlice<u8>,
    pub migrations_ptr: *const MandrillSqlMigrationSpecV2,
    pub migration_count: usize,
    pub queries_ptr: *const MandrillSqlVerificationQuerySpec,
    pub query_count: usize,
    pub verify_reversibility: u32,
    pub pad: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillSqlVerificationReport {
    pub migrations_applied: u64,
    pub queries_verified: u64,
    pub reversibility_verified: u32,
    pub pad: u32,
}

// ---------------------------------------------------------------------------
// Phase R14: Full `crates/effect_server_identity` ABI Enums & Structs
// ---------------------------------------------------------------------------

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillIdentityUiPage {
    Register = 0,
    Login = 1,
    Logout = 2,
    ForgotPassword = 3,
    ResetPassword = 4,
    ResendConfirmationEmail = 5,
    ConfirmEmail = 6,
    ManageInfo = 7,
    ManageTwoFactor = 8,
    ManagePasskeys = 9,
    ManageExternalLogins = 10,
    ManagePersonalData = 11,
    Lockout = 12,
    AccessDenied = 13,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillIdentityConfigV2 {
    pub base: MandrillIdentityConfig,
    pub password_min_length: u32,
    pub password_require_digit: u32,
    pub password_require_lower: u32,
    pub password_require_upper: u32,
    pub password_require_non_alnum: u32,
    pub password_required_unique_chars: u32,
    pub lockout_max_failed_attempts: u32,
    pub lockout_allowed_for_new_users: u32,
    pub lockout_default_secs: i64,
    pub require_confirmed_email: u32,
    pub require_confirmed_phone: u32,
    pub require_unique_email: u32,
    pub challenge_capacity: u32,
    pub admission_limit: u32,
    pub crypto_workers: u32,
    pub cookie_http_only: u32,
    pub enable_durable_sessions: u32,
    pub role_claim_type: BorrowedSlice<u8>,
    pub name_claim_type: BorrowedSlice<u8>,
    pub user_id_claim_type: BorrowedSlice<u8>,
    pub permission_claim_type: BorrowedSlice<u8>,
}

impl MandrillIdentityConfigV2 {
    /// Construct a V2 identity configuration populated with canonical fail-closed defaults.
    #[must_use]
    pub const fn defaults() -> Self {
        let empty = BorrowedSlice::from_slice(&[]);
        Self {
            base: MandrillIdentityConfig {
                auth_cookie_name: empty,
                flash_cookie_name: empty,
                cookie_path: empty,
                session_ttl_secs: 86_400,
                recent_auth_window_secs: 900,
                pbkdf2_iterations: 10_000,
                cookie_same_site: MandrillCookieSameSite::Lax as u32,
                cookie_secure: 0,
                lockout_on_failure: 1,
            },
            password_min_length: 6,
            password_require_digit: 1,
            password_require_lower: 1,
            password_require_upper: 1,
            password_require_non_alnum: 1,
            password_required_unique_chars: 1,
            lockout_max_failed_attempts: 5,
            lockout_allowed_for_new_users: 1,
            lockout_default_secs: 300,
            require_confirmed_email: 0,
            require_confirmed_phone: 0,
            require_unique_email: 0,
            challenge_capacity: 32,
            admission_limit: 32,
            crypto_workers: 4,
            cookie_http_only: 1,
            enable_durable_sessions: 1,
            role_claim_type: empty,
            name_claim_type: empty,
            user_id_claim_type: empty,
            permission_claim_type: empty,
        }
    }
}

impl Default for MandrillIdentityConfigV2 {
    fn default() -> Self {
        Self::defaults()
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MandrillIdentityKeyringStatus {
    pub active_key_id: [u8; 36],
    pub active_key_id_len: u32,
    pub active_count: u32,
    pub decrypt_only_count: u32,
    pub revoked_count: u32,
    pub pad: u32,
    pub total_rotations: u64,
}

impl MandrillIdentityKeyringStatus {
    /// Construct an empty keyring status record.
    #[must_use]
    pub const fn empty() -> Self {
        Self {
            active_key_id: [0; 36],
            active_key_id_len: 0,
            active_count: 0,
            decrypt_only_count: 0,
            revoked_count: 0,
            pad: 0,
            total_rotations: 0,
        }
    }
}

impl Default for MandrillIdentityKeyringStatus {
    fn default() -> Self {
        Self::empty()
    }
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
    // Phase R9 policy & telemetry struct layout checks.
    assert!(
        size_of::<MandrillRuntimePolicyConfig>() == 96
            && align_of::<MandrillRuntimePolicyConfig>() == 8
    );
    assert!(offset_of!(MandrillRuntimePolicyConfig, memory_policy) == 0);
    assert!(offset_of!(MandrillRuntimePolicyConfig, custom_alignment) == 8);
    assert!(offset_of!(MandrillRuntimePolicyConfig, provider_drain_observers) == 16);
    assert!(offset_of!(MandrillRuntimePolicyConfig, panic_message_overflow) == 32);
    assert!(offset_of!(MandrillRuntimePolicyConfig, diagnostic_overflow) == 48);
    assert!(offset_of!(MandrillRuntimePolicyConfig, tokio_worker_stack_bytes) == 56);
    assert!(offset_of!(MandrillRuntimePolicyConfig, tokio_thread_keep_alive_ms) == 64);
    assert!(offset_of!(MandrillRuntimePolicyConfig, rayon_stack_bytes) == 72);
    assert!(offset_of!(MandrillRuntimePolicyConfig, rayon_thread_name_prefix) == 80);
    assert!(size_of::<MandrillRegionUsage>() == 72 && align_of::<MandrillRegionUsage>() == 8);
    assert!(
        size_of::<MandrillMemoryReportFull>() == 64
            && align_of::<MandrillMemoryReportFull>() == 8
    );
    assert!(size_of::<MandrillSlotPoolUsage>() == 56 && align_of::<MandrillSlotPoolUsage>() == 8);
    assert!(
        size_of::<MandrillRunFramesUsage>() == 232 && align_of::<MandrillRunFramesUsage>() == 8
    );
    assert!(offset_of!(MandrillRunFramesUsage, has_cancellations) == 224);
    assert!(offset_of!(MandrillRunFramesUsage, has_child_cancellations) == 228);
    assert!(
        size_of::<MandrillProgramAllocatorUsage>() == 104
            && align_of::<MandrillProgramAllocatorUsage>() == 8
    );
    // Phase R11 server, WebSocket, multipart, & SSE policy layout checks.
    assert!(size_of::<MandrillServerConfig>() == 296 && align_of::<MandrillServerConfig>() == 8);
    assert!(offset_of!(MandrillServerConfig, protocols) == 0);
    assert!(offset_of!(MandrillServerConfig, has_http1_limits) == 4);
    assert!(offset_of!(MandrillServerConfig, http1_max_headers) == 8);
    assert!(offset_of!(MandrillServerConfig, http1_header_timeout_ms) == 32);
    assert!(offset_of!(MandrillServerConfig, has_http2_limits) == 40);
    assert!(offset_of!(MandrillServerConfig, http2_max_send_buffer_bytes) == 64);
    assert!(offset_of!(MandrillServerConfig, http2_pending_accept_resets) == 80);
    assert!(offset_of!(MandrillServerConfig, first_head_timeout_ms) == 104);
    assert!(offset_of!(MandrillServerConfig, idle_timeout_ms) == 120);
    assert!(offset_of!(MandrillServerConfig, body_frames) == 128);
    assert!(offset_of!(MandrillServerConfig, drain_timeout_ms) == 144);
    assert!(offset_of!(MandrillServerConfig, resp_head_fields) == 160);
    assert!(offset_of!(MandrillServerConfig, has_overload_reply) == 200);
    assert!(offset_of!(MandrillServerConfig, overload_status) == 204);
    assert!(offset_of!(MandrillServerConfig, overload_body_preset) == 208);
    assert!(offset_of!(MandrillServerConfig, has_host_capacity) == 212);
    assert!(offset_of!(MandrillServerConfig, max_connections) == 216);
    assert!(offset_of!(MandrillServerConfig, has_request_queue) == 248);
    assert!(offset_of!(MandrillServerConfig, queue_capacity) == 256);
    assert!(offset_of!(MandrillServerConfig, enable_body_channels) == 280);
    assert!(offset_of!(MandrillServerConfig, enable_native_bytes_pool) == 284);
    assert!(offset_of!(MandrillServerConfig, enable_json_writer_pool) == 288);
    assert!(size_of::<MandrillWsOptions>() == 72 && align_of::<MandrillWsOptions>() == 8);
    assert!(offset_of!(MandrillWsOptions, read_buffer_bytes) == 0);
    assert!(offset_of!(MandrillWsOptions, close_timeout_ms) == 48);
    assert!(offset_of!(MandrillWsOptions, accept_unmasked_frames) == 56);
    assert!(offset_of!(MandrillWsOptions, protocol_count) == 60);
    assert!(offset_of!(MandrillWsOptions, protocols_ptr) == 64);
    assert!(
        size_of::<MandrillMultipartPolicy>() == 56 && align_of::<MandrillMultipartPolicy>() == 8
    );
    assert!(size_of::<MandrillSsePolicy>() == 16 && align_of::<MandrillSsePolicy>() == 8);
    // Phase R12 `effect_server_web` policy, i18n, output-cache, availability, diagnostics, & prometheus layout checks.
    assert!(
        size_of::<MandrillWebSecurityConfig>() == 80
            && align_of::<MandrillWebSecurityConfig>() == 8
    );
    assert!(
        size_of::<MandrillWebPolicyConfig>() == 288 && align_of::<MandrillWebPolicyConfig>() == 8
    );
    assert!(offset_of!(MandrillWebPolicyConfig, feature_flags) == 0);
    assert!(offset_of!(MandrillWebPolicyConfig, hsts_include_subdomains) == 4);
    assert!(offset_of!(MandrillWebPolicyConfig, hsts_preload) == 8);
    assert!(offset_of!(MandrillWebPolicyConfig, cors_credentials) == 12);
    assert!(offset_of!(MandrillWebPolicyConfig, hsts_max_age_secs) == 16);
    assert!(offset_of!(MandrillWebPolicyConfig, max_body_bytes) == 24);
    assert!(offset_of!(MandrillWebPolicyConfig, cors_max_age_secs) == 32);
    assert!(offset_of!(MandrillWebPolicyConfig, forwarded_header_kind) == 40);
    assert!(offset_of!(MandrillWebPolicyConfig, forwarded_max_hops) == 44);
    assert!(offset_of!(MandrillWebPolicyConfig, method_override_form_max_bytes) == 48);
    assert!(offset_of!(MandrillWebPolicyConfig, static_append_index) == 56);
    assert!(offset_of!(MandrillWebPolicyConfig, compression_level) == 60);
    assert!(offset_of!(MandrillWebPolicyConfig, csp_policy) == 64);
    assert!(offset_of!(MandrillWebPolicyConfig, referrer_policy) == 80);
    assert!(offset_of!(MandrillWebPolicyConfig, frame_options) == 96);
    assert!(offset_of!(MandrillWebPolicyConfig, cors_origins) == 112);
    assert!(offset_of!(MandrillWebPolicyConfig, cors_methods) == 128);
    assert!(offset_of!(MandrillWebPolicyConfig, cors_headers) == 144);
    assert!(offset_of!(MandrillWebPolicyConfig, cors_expose_headers) == 160);
    assert!(offset_of!(MandrillWebPolicyConfig, forwarded_peers) == 176);
    assert!(offset_of!(MandrillWebPolicyConfig, method_override_methods) == 192);
    assert!(offset_of!(MandrillWebPolicyConfig, method_override_header) == 208);
    assert!(offset_of!(MandrillWebPolicyConfig, method_override_form_field) == 224);
    assert!(offset_of!(MandrillWebPolicyConfig, static_prefix) == 240);
    assert!(offset_of!(MandrillWebPolicyConfig, static_dir) == 256);
    assert!(offset_of!(MandrillWebPolicyConfig, default_locale) == 272);
    assert!(
        size_of::<MandrillI18nLimitsConfig>() == 40 && align_of::<MandrillI18nLimitsConfig>() == 8
    );
    assert!(offset_of!(MandrillI18nLimitsConfig, max_resource_bytes) == 0);
    assert!(offset_of!(MandrillI18nLimitsConfig, max_depth) == 8);
    assert!(offset_of!(MandrillI18nLimitsConfig, max_keys) == 12);
    assert!(offset_of!(MandrillI18nLimitsConfig, max_key_bytes) == 16);
    assert!(offset_of!(MandrillI18nLimitsConfig, max_value_bytes) == 20);
    assert!(offset_of!(MandrillI18nLimitsConfig, max_message_bytes) == 24);
    assert!(offset_of!(MandrillI18nLimitsConfig, missing_policy) == 28);
    assert!(offset_of!(MandrillI18nLimitsConfig, max_generations) == 32);
    assert!(offset_of!(MandrillI18nLimitsConfig, max_resources) == 36);
    assert!(
        size_of::<MandrillOutputCacheConfig>() == 72
            && align_of::<MandrillOutputCacheConfig>() == 8
    );
    assert!(offset_of!(MandrillOutputCacheConfig, name) == 0);
    assert!(offset_of!(MandrillOutputCacheConfig, vary_headers) == 16);
    assert!(offset_of!(MandrillOutputCacheConfig, response_bytes) == 32);
    assert!(offset_of!(MandrillOutputCacheConfig, key_bytes) == 40);
    assert!(offset_of!(MandrillOutputCacheConfig, entries) == 48);
    assert!(offset_of!(MandrillOutputCacheConfig, maximum_active) == 52);
    assert!(offset_of!(MandrillOutputCacheConfig, retain_ms) == 56);
    assert!(offset_of!(MandrillOutputCacheConfig, vary_query) == 64);
    assert!(offset_of!(MandrillOutputCacheConfig, max_dependencies) == 68);
    assert!(
        size_of::<MandrillOutputCacheStats>() == 48 && align_of::<MandrillOutputCacheStats>() == 8
    );
    assert!(offset_of!(MandrillOutputCacheStats, hits) == 0);
    assert!(offset_of!(MandrillOutputCacheStats, misses) == 8);
    assert!(offset_of!(MandrillOutputCacheStats, bypasses) == 16);
    assert!(offset_of!(MandrillOutputCacheStats, invalidations) == 24);
    assert!(offset_of!(MandrillOutputCacheStats, entries) == 32);
    assert!(offset_of!(MandrillOutputCacheStats, generation) == 40);
    assert!(
        size_of::<MandrillAvailabilityProbeSpec>() == 32
            && align_of::<MandrillAvailabilityProbeSpec>() == 8
    );
    assert!(offset_of!(MandrillAvailabilityProbeSpec, name) == 0);
    assert!(offset_of!(MandrillAvailabilityProbeSpec, role) == 16);
    assert!(offset_of!(MandrillAvailabilityProbeSpec, required) == 20);
    assert!(offset_of!(MandrillAvailabilityProbeSpec, initial_state) == 24);
    assert!(offset_of!(MandrillAvailabilityProbeSpec, simulated_delay_ms) == 28);
    assert!(
        size_of::<MandrillAvailabilityConfig>() == 56
            && align_of::<MandrillAvailabilityConfig>() == 8
    );
    assert!(offset_of!(MandrillAvailabilityConfig, service) == 0);
    assert!(offset_of!(MandrillAvailabilityConfig, probes_ptr) == 16);
    assert!(offset_of!(MandrillAvailabilityConfig, probes_len) == 24);
    assert!(offset_of!(MandrillAvailabilityConfig, per_probe_timeout_ms) == 32);
    assert!(offset_of!(MandrillAvailabilityConfig, overall_timeout_ms) == 40);
    assert!(offset_of!(MandrillAvailabilityConfig, parallelism) == 48);
    assert!(offset_of!(MandrillAvailabilityConfig, use_maintenance_traffic_ready) == 52);
    assert!(
        size_of::<MandrillDiagnosticsSnapshot>() == 64
            && align_of::<MandrillDiagnosticsSnapshot>() == 8
    );
    assert!(offset_of!(MandrillDiagnosticsSnapshot, timestamp_unix_ms) == 0);
    assert!(offset_of!(MandrillDiagnosticsSnapshot, process_id) == 8);
    assert!(offset_of!(MandrillDiagnosticsSnapshot, cpu_available) == 12);
    assert!(offset_of!(MandrillDiagnosticsSnapshot, cpu_us) == 16);
    assert!(offset_of!(MandrillDiagnosticsSnapshot, peak_rss_available) == 24);
    assert!(offset_of!(MandrillDiagnosticsSnapshot, working_set_available) == 28);
    assert!(offset_of!(MandrillDiagnosticsSnapshot, peak_rss_bytes) == 32);
    assert!(offset_of!(MandrillDiagnosticsSnapshot, working_set_bytes) == 40);
    assert!(offset_of!(MandrillDiagnosticsSnapshot, active_operations) == 48);
    assert!(offset_of!(MandrillDiagnosticsSnapshot, gc_collections_available) == 56);
    assert!(offset_of!(MandrillDiagnosticsSnapshot, managed_thread_pool_available) == 60);
    assert!(
        size_of::<MandrillPrometheusHostConfig>() == 48
            && align_of::<MandrillPrometheusHostConfig>() == 8
    );
    assert!(offset_of!(MandrillPrometheusHostConfig, bind_addr) == 0);
    assert!(offset_of!(MandrillPrometheusHostConfig, scrape_path) == 16);
    assert!(offset_of!(MandrillPrometheusHostConfig, max_output_bytes) == 32);
    assert!(offset_of!(MandrillPrometheusHostConfig, concurrent_scrapes) == 40);
    assert!(offset_of!(MandrillPrometheusHostConfig, protocols) == 44);
    // Phase R13 `effect_sql` pool config, cursor, migrator v2, observation, & verifier layout checks.
    assert!(
        size_of::<MandrillSqlPoolOpenConfig>() == 208
            && align_of::<MandrillSqlPoolOpenConfig>() == 8
    );
    assert!(offset_of!(MandrillSqlPoolOpenConfig, url) == 0);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, vfs) == 16);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, encryption_cipher) == 32);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, encryption_hexkey) == 48);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, sync_remote_url) == 64);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, sync_auth_token) == 80);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, sync_client_name) == 96);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, pragmas_ptr) == 112);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, pragmas_len) == 120);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, busy_timeout_ms) == 128);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, acquire_timeout_ms) == 136);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, idle_timeout_ms) == 144);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, max_lifetime_ms) == 152);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, sync_long_poll_timeout_ms) == 160);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, max_connections) == 168);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, min_connections) == 172);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, flags) == 176);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, experimental_features_mask) == 180);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, statement_cache_capacity) == 184);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, sync_flags) == 188);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, prepared_sessions) == 192);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, prepared_row_lanes) == 196);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, prepared_rows_per_lane) == 200);
    assert!(offset_of!(MandrillSqlPoolOpenConfig, max_rows_limit) == 204);
    assert!(
        size_of::<MandrillSqlCursorOpenSpec>() == 56
            && align_of::<MandrillSqlCursorOpenSpec>() == 8
    );
    assert!(offset_of!(MandrillSqlCursorOpenSpec, pool_id) == 0);
    assert!(offset_of!(MandrillSqlCursorOpenSpec, tx_id) == 8);
    assert!(offset_of!(MandrillSqlCursorOpenSpec, sql) == 16);
    assert!(offset_of!(MandrillSqlCursorOpenSpec, params_ptr) == 32);
    assert!(offset_of!(MandrillSqlCursorOpenSpec, param_count) == 40);
    assert!(offset_of!(MandrillSqlCursorOpenSpec, max_rows) == 48);
    assert!(
        size_of::<MandrillSqlMigrationSpecV2>() == 64
            && align_of::<MandrillSqlMigrationSpecV2>() == 8
    );
    assert!(offset_of!(MandrillSqlMigrationSpecV2, version) == 0);
    assert!(offset_of!(MandrillSqlMigrationSpecV2, reversible) == 8);
    assert!(offset_of!(MandrillSqlMigrationSpecV2, no_tx) == 12);
    assert!(offset_of!(MandrillSqlMigrationSpecV2, description) == 16);
    assert!(offset_of!(MandrillSqlMigrationSpecV2, up_sql) == 32);
    assert!(offset_of!(MandrillSqlMigrationSpecV2, down_sql) == 48);
    assert!(
        size_of::<MandrillSqlMigrateRequest>() == 56
            && align_of::<MandrillSqlMigrateRequest>() == 8
    );
    assert!(offset_of!(MandrillSqlMigrateRequest, pool_id) == 0);
    assert!(offset_of!(MandrillSqlMigrateRequest, journal) == 8);
    assert!(offset_of!(MandrillSqlMigrateRequest, migrations_ptr) == 24);
    assert!(offset_of!(MandrillSqlMigrateRequest, migration_count) == 32);
    assert!(offset_of!(MandrillSqlMigrateRequest, count) == 40);
    assert!(offset_of!(MandrillSqlMigrateRequest, allow_maintenance) == 48);
    assert!(offset_of!(MandrillSqlMigrateRequest, step_applied) == 52);
    assert!(
        size_of::<MandrillSqlDirtyMigrationInfo>() == 344
            && align_of::<MandrillSqlDirtyMigrationInfo>() == 8
    );
    assert!(offset_of!(MandrillSqlDirtyMigrationInfo, has_dirty) == 0);
    assert!(offset_of!(MandrillSqlDirtyMigrationInfo, direction) == 4);
    assert!(offset_of!(MandrillSqlDirtyMigrationInfo, version) == 8);
    assert!(offset_of!(MandrillSqlDirtyMigrationInfo, name_len) == 16);
    assert!(offset_of!(MandrillSqlDirtyMigrationInfo, checksum_len) == 20);
    assert!(offset_of!(MandrillSqlDirtyMigrationInfo, name) == 24);
    assert!(offset_of!(MandrillSqlDirtyMigrationInfo, checksum) == 280);
    assert!(
        size_of::<MandrillSqlObservationSnapshot>() == 152
            && align_of::<MandrillSqlObservationSnapshot>() == 8
    );
    assert!(offset_of!(MandrillSqlObservationSnapshot, completed) == 0);
    assert!(offset_of!(MandrillSqlObservationSnapshot, succeeded) == 8);
    assert!(offset_of!(MandrillSqlObservationSnapshot, failed) == 16);
    assert!(offset_of!(MandrillSqlObservationSnapshot, defected) == 24);
    assert!(offset_of!(MandrillSqlObservationSnapshot, interrupted) == 32);
    assert!(offset_of!(MandrillSqlObservationSnapshot, cleanup_failed) == 40);
    assert!(offset_of!(MandrillSqlObservationSnapshot, diagnostics_recorded) == 48);
    assert!(offset_of!(MandrillSqlObservationSnapshot, last_duration_ns) == 56);
    assert!(offset_of!(MandrillSqlObservationSnapshot, last_result_count) == 64);
    assert!(offset_of!(MandrillSqlObservationSnapshot, has_last_result_count) == 72);
    assert!(offset_of!(MandrillSqlObservationSnapshot, last_operation) == 76);
    assert!(offset_of!(MandrillSqlObservationSnapshot, op_counts) == 80);
    assert!(
        size_of::<MandrillSqlVerificationQuerySpec>() == 40
            && align_of::<MandrillSqlVerificationQuerySpec>() == 8
    );
    assert!(offset_of!(MandrillSqlVerificationQuerySpec, name) == 0);
    assert!(offset_of!(MandrillSqlVerificationQuerySpec, sql) == 16);
    assert!(offset_of!(MandrillSqlVerificationQuerySpec, check_expected_params) == 32);
    assert!(offset_of!(MandrillSqlVerificationQuerySpec, expected_params) == 36);
    assert!(
        size_of::<MandrillSqlVerifyCatalogRequest>() == 56
            && align_of::<MandrillSqlVerifyCatalogRequest>() == 8
    );
    assert!(offset_of!(MandrillSqlVerifyCatalogRequest, journal) == 0);
    assert!(offset_of!(MandrillSqlVerifyCatalogRequest, migrations_ptr) == 16);
    assert!(offset_of!(MandrillSqlVerifyCatalogRequest, migration_count) == 24);
    assert!(offset_of!(MandrillSqlVerifyCatalogRequest, queries_ptr) == 32);
    assert!(offset_of!(MandrillSqlVerifyCatalogRequest, query_count) == 40);
    assert!(offset_of!(MandrillSqlVerifyCatalogRequest, verify_reversibility) == 48);
    assert!(offset_of!(MandrillSqlVerifyCatalogRequest, pad) == 52);
    assert!(
        size_of::<MandrillSqlVerificationReport>() == 24
            && align_of::<MandrillSqlVerificationReport>() == 8
    );
    assert!(offset_of!(MandrillSqlVerificationReport, migrations_applied) == 0);
    assert!(offset_of!(MandrillSqlVerificationReport, queries_verified) == 8);
    assert!(offset_of!(MandrillSqlVerificationReport, reversibility_verified) == 16);
    assert!(offset_of!(MandrillSqlVerificationReport, pad) == 20);
    // Phase R14 `effect_server_identity` V2 config & keyring status layout checks.
    assert!(
        size_of::<MandrillIdentityConfigV2>() == 216
            && align_of::<MandrillIdentityConfigV2>() == 8
    );
    assert!(offset_of!(MandrillIdentityConfigV2, base) == 0);
    assert!(offset_of!(MandrillIdentityConfigV2, password_min_length) == 80);
    assert!(offset_of!(MandrillIdentityConfigV2, password_require_digit) == 84);
    assert!(offset_of!(MandrillIdentityConfigV2, password_require_lower) == 88);
    assert!(offset_of!(MandrillIdentityConfigV2, password_require_upper) == 92);
    assert!(offset_of!(MandrillIdentityConfigV2, password_require_non_alnum) == 96);
    assert!(offset_of!(MandrillIdentityConfigV2, password_required_unique_chars) == 100);
    assert!(offset_of!(MandrillIdentityConfigV2, lockout_max_failed_attempts) == 104);
    assert!(offset_of!(MandrillIdentityConfigV2, lockout_allowed_for_new_users) == 108);
    assert!(offset_of!(MandrillIdentityConfigV2, lockout_default_secs) == 112);
    assert!(offset_of!(MandrillIdentityConfigV2, require_confirmed_email) == 120);
    assert!(offset_of!(MandrillIdentityConfigV2, require_confirmed_phone) == 124);
    assert!(offset_of!(MandrillIdentityConfigV2, require_unique_email) == 128);
    assert!(offset_of!(MandrillIdentityConfigV2, challenge_capacity) == 132);
    assert!(offset_of!(MandrillIdentityConfigV2, admission_limit) == 136);
    assert!(offset_of!(MandrillIdentityConfigV2, crypto_workers) == 140);
    assert!(offset_of!(MandrillIdentityConfigV2, cookie_http_only) == 144);
    assert!(offset_of!(MandrillIdentityConfigV2, enable_durable_sessions) == 148);
    assert!(offset_of!(MandrillIdentityConfigV2, role_claim_type) == 152);
    assert!(offset_of!(MandrillIdentityConfigV2, name_claim_type) == 168);
    assert!(offset_of!(MandrillIdentityConfigV2, user_id_claim_type) == 184);
    assert!(offset_of!(MandrillIdentityConfigV2, permission_claim_type) == 200);
    assert!(
        size_of::<MandrillIdentityKeyringStatus>() == 64
            && align_of::<MandrillIdentityKeyringStatus>() == 8
    );
    assert!(offset_of!(MandrillIdentityKeyringStatus, active_key_id) == 0);
    assert!(offset_of!(MandrillIdentityKeyringStatus, active_key_id_len) == 36);
    assert!(offset_of!(MandrillIdentityKeyringStatus, active_count) == 40);
    assert!(offset_of!(MandrillIdentityKeyringStatus, decrypt_only_count) == 44);
    assert!(offset_of!(MandrillIdentityKeyringStatus, revoked_count) == 48);
    assert!(offset_of!(MandrillIdentityKeyringStatus, pad) == 52);
    assert!(offset_of!(MandrillIdentityKeyringStatus, total_rotations) == 56);
};
