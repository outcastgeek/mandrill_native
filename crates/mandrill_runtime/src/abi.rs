//! Zero-JSON `#[repr(C)]` C-ABI definitions and compile-time layout assertions.
//!
//! Every struct exported across `libmandrill_runtime.{dylib,so,a}` has fixed, verified
//! size, alignment, and field offsets checked at compile time in Rust and verified again
//! at load time in `cl/mandrill_ffi/abi-check.lisp` via [`MandrillAbiInfo`].

use core::mem::{align_of, offset_of, size_of};
use native_interop::BorrowedSlice;

/// Current wire ABI version checked by `mandrill_runtime_abi_info`.
pub const MANDRILL_ABI_VERSION: u32 = 2;

/// Zero-copy borrowed byte slice across the C ABI (`native_interop::BorrowedSlice<u8>`).
pub type MandrillBorrowedSlice = BorrowedSlice<u8>;

/// Opaque runtime instance pointer exposed across the C ABI.
#[repr(C)]
pub struct MandrillRuntime {
    _opaque: [u8; 0],
}

/// Stable status codes returned by every `mandrill_runtime_*` C-ABI entrypoint.
#[repr(i32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillStatus {
    /// Operation completed successfully.
    Ok = 0,
    /// Caller supplied a null pointer, zero length, or invalid parameter.
    InvalidArg = 1,
    /// Caller supplied an invalid configuration (for example, zero workers or zero capacity).
    InvalidConfig = 2,
    /// Caller-supplied partition byte budget is smaller than exact mathematical demand.
    MemoryUnderbudget = 3,
    /// Prepared pool or queue had no free slot available.
    NoSlot = 4,
    /// Runtime, queue, or handle is already closed or shutting down.
    Closed = 5,
    /// Operation timed out before completion.
    Timeout = 6,
    /// Operation was interrupted via cooperative cancellation.
    Cancelled = 7,
    /// Requested resource, route, or record was not found.
    NotFound = 8,
    /// Concurrency, MVCC write conflict, or registration conflict occurred.
    Conflict = 9,
    /// Caller lacks valid authentication proof.
    Unauthorized = 10,
    /// Caller is authenticated but lacks required authorization grant.
    Forbidden = 11,
    /// SQL commit outcome is unknown and MUST NOT be silently retried.
    CommitOutcomeUnknown = 12,
    /// External I/O or network failure occurred.
    IoError = 13,
    /// Wire protocol, SQL, HTML, or serialization contract violation.
    ProtocolError = 14,
    /// Unexpected internal defect or caught Rust panic.
    InternalDefect = 15,
    /// Load-time C-ABI version or struct layout mismatch.
    AbiMismatch = 16,
    /// Requested optional subsystem was not budgeted/enabled at startup.
    SubsystemDisabled = 17,
}

impl MandrillStatus {
    /// Convert status to its stable `i32` C-ABI representation.
    #[must_use]
    pub const fn as_i32(self) -> i32 {
        self as i32
    }
}

/// Subsystem identifier attached to [`MandrillErrorDetail`].
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillSubsystem {
    /// Runtime lifecycle, ABI, or event ring.
    Runtime = 0,
    /// Regional memory planning, activation, or teardown accounting.
    Memory = 1,
    /// `crates/effect` core utilities (schema, cron, cache, pool, outbound HTTP/WS).
    EffectCore = 2,
    /// `crates/effect_tokio` tasks, blocking, and prepared clock.
    Tokio = 3,
    /// `crates/effect_rayon` regional CPU pool.
    Rayon = 4,
    /// `crates/effect_server` HTTP/1.1, H2C, WebSocket, SSE, Route, Pipeline.
    Server = 5,
    /// `crates/effect_html` sink, streaming, DSD Suspense, Datastar SSE.
    Html = 6,
    /// `crates/effect_sql` + `sqlx_turso` MVCC engine.
    Sql = 7,
    /// `crates/effect_server_identity` + `identity_rs`.
    Identity = 8,
    /// `crates/effect_server_web` security, Vite, localization, `OutputCache`.
    Web = 9,
    /// `crates/effect_cms` resource pages, forms, media, SEO.
    Cms = 10,
    /// `crates/effect_otel` and `crates/effect_tracing`.
    Telemetry = 11,
}

/// Event kind delivered from Rust into SBCL `sb-thread` workers via `mandrill_runtime_wait_batch`.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillEventKind {
    /// Empty sentinel slot.
    None = 0,
    /// Server startup lifespan notification.
    LifespanStartup = 1,
    /// Graceful server shutdown lifespan notification.
    LifespanShutdown = 2,
    /// Inbound HTTP request ready for `cl/mer` dispatch.
    HttpRequest = 3,
    /// Inbound HTTP request body chunk ready.
    HttpBodyChunk = 4,
    /// Client disconnected or request deadline fired (triggers cooperative fiber cancellation).
    HttpClientDisconnect = 5,
    /// Inbound WebSocket upgrade accepted.
    WsConnect = 6,
    /// Inbound WebSocket UTF-8 text frame.
    WsMessageText = 7,
    /// Inbound WebSocket binary frame.
    WsMessageBytes = 8,
    /// Inbound WebSocket close notification.
    WsDisconnect = 9,
    /// `PreparedTokioClock` timer/sleep completion.
    TimerFired = 10,
    /// `TokioBlocking` offload job completion.
    BlockingOpComplete = 11,
    /// `RayonCpu` parallel CPU job completion.
    RayonCpuComplete = 12,
    /// Outbound `effect::http` client request completion.
    HttpClientComplete = 13,
    /// Outbound `effect::websocket` client event.
    WsClientEvent = 14,
    /// Regional `Cache` / `Pool` async operation completion.
    CacheOpComplete = 15,
    /// Async Turso MVCC SQL operation completion.
    SqlOpComplete = 16,
    /// Async `identity_rs` operation completion.
    IdentityOpComplete = 17,
    /// `effect_html::HtmlRuntime` Suspense slot completion notification.
    HtmlSuspenseSlotReady = 18,
    /// `effect_cms` page/action reply completion.
    CmsReplyComplete = 19,
    /// Reverse CMS consumer-capability call awaiting SBCL worker completion.
    CmsCapabilityCall = 20,
    /// `effect_otel` flush completion.
    OtelFlushComplete = 21,
    /// Round-trip diagnostic ping completion on the regional event ring.
    PingComplete = 22,
}

/// Load-time ABI verification metadata returned by `mandrill_runtime_abi_info`.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MandrillAbiInfo {
    /// Wire ABI version (`MANDRILL_ABI_VERSION`).
    pub abi_version: u32,
    /// Target pointer size in bytes (`size_of::<usize>()`).
    pub pointer_size: u32,
    /// Exact `size_of::<MandrillAbiInfo>()`.
    pub abi_info_size: u32,
    /// Exact `align_of::<MandrillAbiInfo>()`.
    pub abi_info_align: u32,
    /// Exact `size_of::<MandrillBudgetConfig>()`.
    pub budget_config_size: u32,
    /// Exact `align_of::<MandrillBudgetConfig>()`.
    pub budget_config_align: u32,
    /// Exact `size_of::<MandrillDemandReport>()`.
    pub demand_report_size: u32,
    /// Exact `align_of::<MandrillDemandReport>()`.
    pub demand_report_align: u32,
    /// Exact `size_of::<MandrillEvent>()`.
    pub event_size: u32,
    /// Exact `align_of::<MandrillEvent>()`.
    pub event_align: u32,
    /// Exact `size_of::<MandrillErrorDetail>()`.
    pub error_detail_size: u32,
    /// Exact `align_of::<MandrillErrorDetail>()`.
    pub error_detail_align: u32,
    /// Exact `size_of::<MandrillMemoryStats>()`.
    pub memory_stats_size: u32,
    /// Exact `align_of::<MandrillMemoryStats>()`.
    pub memory_stats_align: u32,
    /// Exact `size_of::<MandrillShutdownReport>()`.
    pub shutdown_report_size: u32,
    /// Exact `align_of::<MandrillShutdownReport>()`.
    pub shutdown_report_align: u32,
    /// Exact `size_of::<MandrillHeaderPair>()`.
    pub header_pair_size: u32,
    /// Exact `size_of::<MandrillHttpRequestHead>()`.
    pub http_request_head_size: u32,
    /// Exact `size_of::<MandrillHttpResponseHead>()`.
    pub http_response_head_size: u32,
    /// Exact `size_of::<MandrillSqlParam>()`.
    pub sql_param_size: u32,
    /// Exact `size_of::<MandrillSqlCell>()`.
    pub sql_cell_size: u32,
    /// Exact `size_of::<MandrillIdentityAuthCtx>()`.
    pub identity_auth_ctx_size: u32,
    /// Exact `size_of::<MandrillWebSecurityConfig>()`.
    pub web_security_config_size: u32,
    /// Exact `size_of::<MandrillOtelSpanSpec>()`.
    pub otel_span_spec_size: u32,
}

/// Convert a compile-time `usize` layout metric to `u32` without truncation.
const fn usize_to_u32(val: usize) -> u32 {
    assert!(val <= u32::MAX as usize);
    let bytes = val.to_le_bytes();
    u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]])
}

impl MandrillAbiInfo {
    /// Construct compile-time-verified ABI metadata for the current target.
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

/// Caller-supplied whole-program budget and capacity configuration.
///
/// Zero magic numbers and zero silent clamps: every required capacity MUST be
/// explicitly specified by the consumer (typically checked at macroexpansion time via
/// `libmandrill_comptime_v1` and validated again inside `mandrill_runtime_create`).
/// Optional subsystems whose byte budget is `0` remain disabled and consume `0` bytes.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillBudgetConfig {
    /// Total process-region budget backing `ProgramAllocator` + AWS-LC + zstd.
    pub process_bytes: u64,
    /// Physical payload slots in the regional `PreparedQueue<MandrillEvent>` event ring.
    pub event_ring_capacity: u32,
    /// Maximum simultaneous producers pushing into the event ring.
    pub event_ring_producers: u32,
    /// Maximum simultaneous SBCL `sb-thread` takers pulling from the event ring.
    pub event_ring_takers: u32,
    /// Diagnostic byte budget per prepared panic slot in the event ring.
    pub panic_message_bytes: u32,
    /// Caller-supplied byte budget for `REGION_EVENT_RING`.
    pub event_ring_bytes: u64,
    /// Multithreaded Tokio worker threads (MUST be `>= 2` per `effect_tokio`).
    pub tokio_workers: u32,
    /// Maximum admitted concurrent Tokio tasks.
    pub tokio_task_admission: u32,
    /// Maximum admitted concurrent Tokio blocking jobs.
    pub tokio_blocking_admission: u32,
    /// Prepared timer slots in `PreparedTokioClock`.
    pub tokio_timers: u32,
    /// Caller-supplied byte budget for `REGION_TOKIO`.
    pub tokio_bytes: u64,
    /// Rayon worker threads (`0` disables the Rayon CPU pool with `0` bytes).
    pub rayon_workers: u32,
    /// Maximum admitted concurrent Rayon CPU jobs (`0` when `rayon_workers == 0`).
    pub rayon_admission: u32,
    /// Caller-supplied byte budget for `REGION_RAYON`.
    pub rayon_bytes: u64,
    /// Byte budget for `REGION_SERVER` (`0` disables HTTP/WS server subsystem).
    pub server_bytes: u64,
    /// Byte budget for `REGION_HTML` (`0` disables `effect_html` runtime).
    pub html_bytes: u64,
    /// Byte budget for `REGION_CMS` (`0` disables `effect_cms` extension).
    pub cms_bytes: u64,
    /// Byte budget for `REGION_SQL` (`0` disables `effect_sql` / Turso).
    pub sql_bytes: u64,
    /// Byte budget for `REGION_IDENTITY` (`0` disables `effect_server_identity`).
    pub identity_bytes: u64,
    /// Byte budget for `REGION_WEB` (`0` disables `effect_server_web`).
    pub web_bytes: u64,
    /// Byte budget for `REGION_OTEL` (`0` disables `effect_otel`).
    pub otel_bytes: u64,
    /// Byte budget for `REGION_TRACING` (`0` disables `effect_tracing`).
    pub tracing_bytes: u64,
    /// Capacity of the regional error-detail UTF-8 diagnostic buffer (must be `> 0`).
    pub error_detail_bytes: u32,
    /// Capacity of the `effect::Diagnostics` sink (must be `> 0`).
    pub diagnostic_capacity: u32,
}

/// Exact mathematical minimum byte budgets computed by `mandrill_runtime_compute_demand`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillDemandReport {
    /// Minimum bytes for `REGION_PROCESS` (control + alignment + minimum usable storage).
    pub min_process_bytes: u64,
    /// Exact minimum bytes for `REGION_EVENT_RING`.
    pub min_event_ring_bytes: u64,
    /// Exact minimum bytes for `REGION_TOKIO`.
    pub min_tokio_bytes: u64,
    /// Exact minimum bytes for `REGION_RAYON` (`0` when `rayon_workers == 0`).
    pub min_rayon_bytes: u64,
    /// Exact root `MemoryPlan` total bytes covering control + metadata + all enabled partitions.
    pub min_total_root_bytes: u64,
    /// Required alignment in bytes for the root `PreparedMemory` backing.
    pub required_alignment: u64,
}

/// Fixed-size zero-JSON event record transferred across `mandrill_runtime_wait_batch`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MandrillEvent {
    /// Discriminant from [`MandrillEventKind`].
    pub kind: u32,
    /// Status code from [`MandrillStatus`].
    pub status: i32,
    /// Operation correlation ID (`0` for unsolicited inbound transport events).
    pub op_id: u64,
    /// Primary handle/request/connection/transaction ID.
    pub resource_id: u64,
    /// Secondary ID (route ID, Suspense slot index, capability kind, etc.).
    pub aux_id: u64,
    /// Bitflags specific to `kind`.
    pub flags: u32,
    /// Byte length of borrowed regional payload at `payload_ptr` (`0` if absent).
    pub payload_len: u32,
    /// Optional borrowed pointer into Rust regional storage (valid until handle release).
    pub payload_ptr: *const u8,
    /// Upper 64 bits of W3C trace ID (for correlation across Rust & CL).
    pub trace_id_hi: u64,
    /// Lower 64 bits of W3C trace ID.
    pub trace_id_lo: u64,
}

// SAFETY: `MandrillEvent` is a plain-data value transferred across the regional `PreparedQueue`.
// Any non-null `payload_ptr` refers strictly to immutable Rust regional memory whose lifetime
// outlives the event until the SBCL worker explicitly settles/releases the associated handle.
unsafe impl Send for MandrillEvent {}
// SAFETY: `payload_ptr` is strictly read-only immutable regional storage with no interior mutability.
unsafe impl Sync for MandrillEvent {}

impl Default for MandrillEvent {
    fn default() -> Self {
        Self::empty()
    }
}

impl MandrillEvent {
    /// Construct an empty sentinel event slot.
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

/// Structured cross-boundary error diagnostic backed by the runtime's regional error buffer.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillErrorDetail {
    /// Originating subsystem ([`MandrillSubsystem`]).
    pub subsystem: u32,
    /// Stable status code ([`MandrillStatus`]).
    pub status: i32,
    /// Upper 64 bits of correlated W3C trace ID (`0` if none).
    pub trace_id_hi: u64,
    /// Lower 64 bits of correlated W3C trace ID (`0` if none).
    pub trace_id_lo: u64,
    /// Correlated 64-bit span ID (`0` if none).
    pub span_id: u64,
    /// Borrowed UTF-8 diagnostic slice inside regional storage.
    pub message: BorrowedSlice<u8>,
}

/// Live regional memory accounting snapshot for a running runtime.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillMemoryStats {
    /// Total root backing bytes committed in `PreparedMemory`.
    pub root_committed_bytes: u64,
    /// Sum of active payload bytes across all runtime partitions.
    pub active_payload_bytes: u64,
    /// Sum of active backing bytes across all runtime partitions.
    pub active_backing_bytes: u64,
    /// Sum of live allocation counts across all runtime partitions.
    pub active_allocations: u64,
    /// Sum of refused allocations across all runtime partitions.
    pub rejected_allocations: u64,
    /// Live requested payload bytes inside the process-wide `ProgramAllocator`.
    pub program_live_payload_bytes: u64,
    /// Native AWS-LC callback allocations admitted through `ProgramAllocator`.
    pub aws_lc_allocation_calls: u64,
}

/// Deterministic teardown report populated by `mandrill_runtime_destroy`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillShutdownReport {
    /// Non-zero if any runtime partition retained live bytes after deterministic drain.
    pub leaked_bytes: u64,
    /// Non-zero if any runtime partition retained live allocation/handle owners after drain.
    pub unsettled_handles: u64,
    /// Number of runtime partitions audited during teardown.
    pub audited_partitions: u32,
    /// Final teardown status (`MandrillStatus::Ok` iff `leaked_bytes == 0 && unsettled_handles == 0`).
    pub status: i32,
}

/// Typed Turso MVCC transaction mode mirroring `crates/effect_sql::SqlTransactionMode`.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillSqlTxMode {
    /// Turso native optimistic MVCC concurrent transaction (`BEGIN CONCURRENT`).
    Concurrent = 0,
    /// Deferred read/write transaction (`BEGIN DEFERRED`).
    Deferred = 1,
    /// Immediate transaction (`BEGIN IMMEDIATE`).
    Immediate = 2,
    /// Exclusive transaction (`BEGIN EXCLUSIVE`).
    Exclusive = 3,
}

/// Typed SQL parameter / cell discriminant for zero-JSON binary SQL binding & decoding.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillSqlParamKind {
    /// SQL `NULL`.
    Null = 0,
    /// Signed 64-bit integer (`INTEGER`).
    Int64 = 1,
    /// IEEE-754 64-bit float (`REAL`).
    Float64 = 2,
    /// Boolean (`0` / `1`).
    Bool = 3,
    /// UTF-8 text slice (`TEXT`).
    Text = 4,
    /// Raw binary byte slice (`BLOB`).
    Blob = 5,
}

/// Typed Datastar v1 DOM patch mode mirroring `crates/effect_html::DatastarPatchMode`.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillDatastarMode {
    /// Morph outer HTML (`outer`).
    Outer = 0,
    /// Morph inner HTML (`inner`).
    Inner = 1,
    /// Replace target (`replace`).
    Replace = 2,
    /// Prepend inside target (`prepend`).
    Prepend = 3,
    /// Append inside target (`append`).
    Append = 4,
    /// Insert before target (`before`).
    Before = 5,
    /// Insert after target (`after`).
    After = 6,
    /// Remove target (`remove`).
    Remove = 7,
}

/// Typed Rust parallel CPU job kind executed on `crates/effect_rayon` (`RayonCpu`).
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillRayonJobKind {
    /// SHA-256 digest of input byte slice.
    Sha256 = 0,
    /// Zstd compression of input byte slice (using `zstd` with Rust `ProgramAllocator`).
    ZstdCompress = 1,
    /// Zstd decompression of input byte slice.
    ZstdDecompress = 2,
    /// Parallel batch SHA-256 over concatenated length-prefixed frames.
    ParallelHashBatch = 3,
}

/// Layer-1 `crates/effect_server::Pipeline` stage phase.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillPipelinePhase {
    /// Runs before route dispatch (`Pipeline::before`).
    Before = 0,
    /// Runs `ETag` / conditional preconditions (`endpoint preconditions`).
    Preconditions = 1,
    /// Runs after response generation (`Pipeline::after`).
    After = 2,
    /// Runs on request exit observation (`Pipeline::on_exit`).
    OnExit = 3,
}

/// `identity_rs` grant kind preserved strictly across the C ABI.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillIdentityGrantKind {
    /// Authenticated session self-grant (`SelfGrant`).
    SelfGrant = 0,
    /// Recently re-authenticated grant (`RecentSelfGrant`).
    RecentSelfGrant = 1,
    /// Method + URI bound antiforgery grant (`ProtectedRequestGrant`).
    ProtectedRequestGrant = 2,
    /// Named permission grant (`PermissionGrant`).
    PermissionGrant = 3,
    /// Named role grant (`RoleGrant`).
    RoleGrant = 4,
    /// Named scope grant (`ScopeGrant`).
    ScopeGrant = 5,
}

/// Reverse CMS consumer-capability call kind delivered over `PreparedQueue`.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillCmsCapabilityKind {
    /// Consumer DB list query for a CMS resource kind.
    QueryList = 0,
    /// Consumer DB single-item lookup by ID or slug.
    QueryDetail = 1,
    /// Consumer DB mutation command (create/update/delete).
    ExecuteCommand = 2,
    /// Consumer media asset lookup/upload.
    MediaStore = 3,
    /// Consumer translation key lookup.
    TranslateKey = 4,
}

/// Zero-copy borrowed HTTP header name/value pair.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillHeaderPair {
    /// UTF-8 header name slice.
    pub name: BorrowedSlice<u8>,
    /// Header value byte slice.
    pub value: BorrowedSlice<u8>,
}

/// Zero-JSON inbound HTTP request head descriptor borrowed from `effect_server::Request`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillHttpRequestHead {
    /// Unique request handle ID inside `crates/mandrill_runtime`.
    pub request_id: u64,
    /// Matched route ID registered via `mandrill_server_register_route` (`0` if unmatched).
    pub route_id: u32,
    /// Number of request headers accessible via `mandrill_http_request_header`.
    pub header_count: u32,
    /// HTTP method slice (`GET`, `POST`, etc.).
    pub method: BorrowedSlice<u8>,
    /// Normalized request path slice.
    pub path: BorrowedSlice<u8>,
    /// Raw query string slice (without leading `?`).
    pub query: BorrowedSlice<u8>,
    /// Request-scoped CSP nonce slice (empty if CSP nonce disabled).
    pub csp_nonce: BorrowedSlice<u8>,
    /// Negotiated locale/culture tag from `PinnedCatalog` (empty if localization disabled).
    pub locale_tag: BorrowedSlice<u8>,
    /// W3C trace ID upper 64 bits.
    pub trace_id_hi: u64,
    /// W3C trace ID lower 64 bits.
    pub trace_id_lo: u64,
}

/// Zero-JSON outbound HTTP response head descriptor passed from CL into `effect_server`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillHttpResponseHead {
    /// HTTP status code (e.g., `200`, `201`, `302`, `403`, `404`).
    pub status_code: u16,
    /// Reserved flags (bit 0 = stream body, bit 1 = SSE).
    pub flags: u16,
    /// Number of header pairs at `headers_ptr`.
    pub header_count: u32,
    /// Pointer to `header_count` [`MandrillHeaderPair`] entries.
    pub headers_ptr: *const MandrillHeaderPair,
    /// Content-Type slice (empty uses default for reply kind).
    pub content_type: BorrowedSlice<u8>,
}

/// Zero-JSON outbound HTTP client request descriptor routed to `crates/effect::http`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillHttpClientRequest {
    /// HTTP method slice (`GET`, `POST`, etc.).
    pub method: BorrowedSlice<u8>,
    /// Target URL slice (`http://...` or `https://...`).
    pub url: BorrowedSlice<u8>,
    /// Optional request headers pointer.
    pub headers_ptr: *const MandrillHeaderPair,
    /// Number of request headers.
    pub header_count: u32,
    /// Timeout in milliseconds (`0` rejected — consumer must supply explicit timeout).
    pub timeout_ms: u32,
    /// Optional request body bytes.
    pub body: BorrowedSlice<u8>,
}

/// Declarative reversible route specification registered on `crates/effect_server::Route`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillRouteSpec {
    /// Caller-assigned unique numeric route ID (`>= 1`).
    pub route_id: u32,
    /// Flags (bit 0 = allows trailing traversal `*traverse`, bit 1 = WebSocket upgrade).
    pub flags: u32,
    /// Stable route name (e.g., `"menu-detail"`).
    pub name: BorrowedSlice<u8>,
    /// Pattern with `{param}` captures (e.g., `"/{lang}/menu/{slug}"`).
    pub pattern: BorrowedSlice<u8>,
    /// Allowed HTTP method (`"*"` for any, or `"GET"`, `"POST"`, etc.).
    pub method: BorrowedSlice<u8>,
}

/// Declarative Layer-1 `effect_server::Pipeline` stage registration.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillPipelineStageSpec {
    /// Stage phase ([`MandrillPipelinePhase`]).
    pub phase: u32,
    /// Execution priority order within phase.
    pub order: u32,
    /// Stage identifier (e.g., `"security_headers"`, `"etag_preconditions"`, `"compression"`).
    pub stage_name: BorrowedSlice<u8>,
    /// Optional static header name or stage parameter.
    pub key: BorrowedSlice<u8>,
    /// Optional static header value or stage parameter.
    pub value: BorrowedSlice<u8>,
}

/// Zero-JSON typed SQL bound parameter.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillSqlParam {
    /// Parameter kind ([`MandrillSqlParamKind`]).
    pub kind: u32,
    /// Padding / boolean payload (`0` or `1` when `kind == Bool`).
    pub bool_val: u32,
    /// Signed integer payload (`kind == Int64`).
    pub int_val: i64,
    /// 64-bit float payload (`kind == Float64`).
    pub float_val: f64,
    /// UTF-8 text or raw blob payload (`kind == Text | Blob`).
    pub bytes: BorrowedSlice<u8>,
}

/// Zero-JSON decoded SQL result cell borrowed from a regional `SqlRowSet`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillSqlCell {
    /// Cell kind ([`MandrillSqlParamKind`]).
    pub kind: u32,
    /// Boolean payload (`0` or `1`).
    pub bool_val: u32,
    /// Signed integer payload.
    pub int_val: i64,
    /// 64-bit float payload.
    pub float_val: f64,
    /// Borrowed UTF-8 text or blob bytes (valid while owning `SqlRowSet` is live).
    pub bytes: BorrowedSlice<u8>,
}

/// Zero-JSON reversible SQL migration descriptor passed to `effect_sql::SqlMigrator`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillSqlMigrationSpec {
    /// Monotonically increasing positive migration version.
    pub version: i64,
    /// `1` if reversible (requires non-empty `down_sql`), `0` if irreversible.
    pub reversible: u32,
    /// Reserved alignment padding.
    pub pad: u32,
    /// Migration description identifier.
    pub description: BorrowedSlice<u8>,
    /// Forward DDL/DML SQL slice.
    pub up_sql: BorrowedSlice<u8>,
    /// Reverse DDL/DML SQL slice (must be valid when `reversible == 1`).
    pub down_sql: BorrowedSlice<u8>,
}

/// Zero-JSON authenticated principal & live TOCTOU authorization context from `identity_rs`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillIdentityAuthCtx {
    /// `1` if authenticated with a verified `identity_rs` proof, `0` if anonymous.
    pub is_authenticated: u32,
    /// Bitmask of held grants (`1 << MandrillIdentityGrantKind`).
    pub grant_mask: u32,
    /// Live DB authorization revision checked against TOCTOU staleness.
    pub policy_revision: u64,
    /// Authenticated user ID slice (empty if anonymous).
    pub user_id: BorrowedSlice<u8>,
    /// Optimistic concurrency stamp slice (`ConcurrencyStamp`).
    pub concurrency_stamp: BorrowedSlice<u8>,
    /// Bound CSRF antiforgery token slice (`ProtectedRequestGrant`).
    pub csrf_token: BorrowedSlice<u8>,
}

/// Declarative Layer-1 `crates/effect_server_web` security & policy configuration.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillWebSecurityConfig {
    /// Bit 0 = enable CSP nonce, bit 1 = enable HSTS, bit 2 = enable compression (zstd/br),
    /// bit 3 = enable CORS, bit 4 = enable `ETag` preconditions, bit 5 = enable `OutputCache`.
    pub feature_flags: u32,
    /// HSTS max-age in seconds (must be > 0 when HSTS bit set).
    pub hsts_max_age_secs: u32,
    /// Max request body size in bytes (must be > 0).
    pub max_body_bytes: u64,
    /// Explicit CSP directive string (validated by `effect_server_web::csp`).
    pub csp_policy: BorrowedSlice<u8>,
    /// Explicit CORS allowed origin (empty if CORS disabled).
    pub cors_origin: BorrowedSlice<u8>,
    /// Static asset root directory (empty if static views disabled).
    pub static_dir: BorrowedSlice<u8>,
    /// Default fallback locale culture tag (e.g. `"en-US"`).
    pub default_locale: BorrowedSlice<u8>,
}

/// Declarative CMS resource specification registered on `crates/effect_cms`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillCmsResourceSpec {
    /// Stable resource kind key (e.g., `"articles"`).
    pub kind: BorrowedSlice<u8>,
    /// Singular display label.
    pub singular_label: BorrowedSlice<u8>,
    /// Plural display label.
    pub plural_label: BorrowedSlice<u8>,
    /// Required permission prefix synced into `identity_rs` (e.g., `"cms:articles"`).
    pub permission_prefix: BorrowedSlice<u8>,
    /// Default page size (must be > 0).
    pub default_page_size: u32,
    /// Bit 0 = localized authoring, bit 1 = attachments enabled, bit 2 = public SEO enabled.
    pub flags: u32,
}

/// Declarative per-field form widget specification for a CMS resource (`effect_cms::definitions`).
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillCmsFormFieldSpec {
    /// Section key (e.g., `"identity"`, `"content"`, `"metadata"`).
    pub section_key: BorrowedSlice<u8>,
    /// Section display title (optional).
    pub section_title: BorrowedSlice<u8>,
    /// Section description (optional).
    pub section_description: BorrowedSlice<u8>,
    /// Stable field key (`ResourceFieldKey`, e.g., `"title"`, `"body"`, `"status"`).
    pub key: BorrowedSlice<u8>,
    /// Chosen form widget kind (`ResourceFieldKind`: `"text"`, `"textarea"`, `"select"`,
    /// `"tags"`, `"datetime"`, `"date"`, `"time"`, `"password"`, `"checkbox"`, `"number"`,
    /// `"duration"`, `"url"`, `"hidden"`, `"collection"`, `"localized"`, `"media"`, `"typed_value"`).
    pub field_kind: BorrowedSlice<u8>,
    /// Submitted form field name (defaults to `key` when blank, per `resource_form_field_state_key`).
    pub name: BorrowedSlice<u8>,
    /// HTML element `id` (defaults to `field-<name>` when blank).
    pub input_id: BorrowedSlice<u8>,
    /// Human-readable field label.
    pub label: BorrowedSlice<u8>,
    /// Input placeholder text.
    pub placeholder: BorrowedSlice<u8>,
    /// Help text shown below the control.
    pub help_text: BorrowedSlice<u8>,
    /// Field description text.
    pub description: BorrowedSlice<u8>,
    /// Secondary submitted field name (e.g., `"time_zone"` for `"datetime"`).
    pub secondary_name: BorrowedSlice<u8>,
    /// Secondary HTML element `id`.
    pub secondary_id: BorrowedSlice<u8>,
    /// Default / initial field value.
    pub default_value: BorrowedSlice<u8>,
    /// Default / initial secondary value (e.g., IANA timezone for `"datetime"`).
    pub secondary_value: BorrowedSlice<u8>,
    /// Optional `(value, label)` pairs for `"select"` fields.
    pub options_ptr: *const MandrillHeaderPair,
    /// Number of entries at `options_ptr`.
    pub options_len: usize,
    /// Explicit row count for `"textarea"` / `"collection"` fields (must be > 0 for those kinds).
    pub rows: i64,
    /// Non-zero when the field is required.
    pub required: u32,
    /// Explicit alignment padding (must be 0).
    pub reserved: u32,
    /// Optional `HtmlSink` ID frozen as a `SharedHtml` editor for `"typed_value"` fields (`0` if unused).
    pub editor_sink_id: u64,
}

/// Zero-JSON OpenTelemetry / tracing span specification.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillOtelSpanSpec {
    /// Span name slice.
    pub name: BorrowedSlice<u8>,
    /// Optional W3C `traceparent` header slice for parent extraction.
    pub traceparent: BorrowedSlice<u8>,
    /// Span kind (`0` = Internal, `1` = Server, `2` = Client, `3` = Producer, `4` = Consumer).
    pub span_kind: u32,
    /// Log level (`0` = Trace, `1` = Debug, `2` = Info, `3` = Warn, `4` = Error).
    pub log_level: u32,
}

// Compile-time ABI layout lock assertions on 64-bit platforms.
#[cfg(target_pointer_width = "64")]
const _: () = {
    assert!(size_of::<MandrillAbiInfo>() == 96);
    assert!(align_of::<MandrillAbiInfo>() == 4);
    assert!(size_of::<MandrillBudgetConfig>() == 144);
    assert!(align_of::<MandrillBudgetConfig>() == 8);
    assert!(offset_of!(MandrillBudgetConfig, process_bytes) == 0);
    assert!(offset_of!(MandrillBudgetConfig, event_ring_bytes) == 24);
    assert!(offset_of!(MandrillBudgetConfig, tokio_bytes) == 48);
    assert!(offset_of!(MandrillBudgetConfig, rayon_bytes) == 64);
    assert!(size_of::<MandrillDemandReport>() == 48);
    assert!(align_of::<MandrillDemandReport>() == 8);
    assert!(size_of::<MandrillEvent>() == 64);
    assert!(align_of::<MandrillEvent>() == 8);
    assert!(offset_of!(MandrillEvent, kind) == 0);
    assert!(offset_of!(MandrillEvent, op_id) == 8);
    assert!(offset_of!(MandrillEvent, payload_ptr) == 40);
    assert!(offset_of!(MandrillEvent, trace_id_hi) == 48);
    assert!(size_of::<MandrillErrorDetail>() == 48);
    assert!(align_of::<MandrillErrorDetail>() == 8);
    assert!(size_of::<MandrillMemoryStats>() == 56);
    assert!(align_of::<MandrillMemoryStats>() == 8);
    assert!(size_of::<MandrillShutdownReport>() == 24);
    assert!(align_of::<MandrillShutdownReport>() == 8);
    assert!(size_of::<MandrillHeaderPair>() == 32);
    assert!(size_of::<MandrillHttpRequestHead>() == 112);
    assert!(size_of::<MandrillHttpResponseHead>() == 32);
    assert!(size_of::<MandrillHttpClientRequest>() == 64);
    assert!(size_of::<MandrillRouteSpec>() == 56);
    assert!(size_of::<MandrillPipelineStageSpec>() == 56);
    assert!(size_of::<MandrillSqlParam>() == 40);
    assert!(size_of::<MandrillSqlCell>() == 40);
    assert!(size_of::<MandrillSqlMigrationSpec>() == 64);
    assert!(size_of::<MandrillIdentityAuthCtx>() == 64);
    assert!(size_of::<MandrillWebSecurityConfig>() == 80);
    assert!(size_of::<MandrillCmsResourceSpec>() == 72);
    assert!(size_of::<MandrillCmsFormFieldSpec>() == 280);
    assert!(align_of::<MandrillCmsFormFieldSpec>() == 8);
    assert!(size_of::<MandrillOtelSpanSpec>() == 40);
};
