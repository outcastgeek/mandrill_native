//! C-ABI structs, status codes, flags, and FNV-1a extension IDs for `effect_server_web_bridge`.
//!
//! Every `#[repr(C)]` struct matches `include/effect_server_web_bridge.h` and
//! `effect_server_web/ffi.mojo` 1-for-1 with zero implicit padding.

use core::mem::{align_of, offset_of, size_of};
use effect::memory::MemoryError;
use effect_server_web::WebError;
use mojo_effect_bridge::abi::{MojoRegionUsage, MojoSlice};

/// FNV-1a 64-bit extension ID reused from `mojo_effect_bridge::allocator::extension_id_fnv1a`.
pub use mojo_effect_bridge::allocator::extension_id_fnv1a;

/// Exact ASCII hex byte length of a 128-bit CSP Level 3 §4.2 `ResponseNonce`.
pub const WEB_HEX_NONCE_BYTES: usize = effect_server_web::csp::ResponseNonce::HEX_NONCE_BYTES;

/// Exact extension ID matching `asgi.EXT_WEB_FORWARDED = extension_id("effect.web.forwarded")`.
pub const EXT_WEB_FORWARDED: u64 = extension_id_fnv1a(b"effect.web.forwarded");
/// Exact extension ID matching `asgi.EXT_WEB_NONCE = extension_id("effect.web.nonce")`.
pub const EXT_WEB_NONCE: u64 = extension_id_fnv1a(b"effect.web.nonce");
/// Exact extension ID matching `asgi.EXT_WEB_LOCALE = extension_id("effect.web.locale")`.
pub const EXT_WEB_LOCALE: u64 = extension_id_fnv1a(b"effect.web.locale");

/// Compression bitflag enabling gzip response compression.
pub const COMPRESS_GZIP: u8 = 1 << 0;
/// Compression bitflag enabling Brotli response compression.
pub const COMPRESS_BR: u8 = 1 << 1;
/// Compression bitflag enabling deflate response compression.
pub const COMPRESS_DEFLATE: u8 = 1 << 2;
/// Compression bitflag enabling zstd response compression (routed through Rust allocator).
pub const COMPRESS_ZSTD: u8 = 1 << 3;

/// CSP directive identifier for `default-src`.
pub const CSP_DIR_DEFAULT_SRC: u8 = 0;
/// CSP directive identifier for `script-src`.
pub const CSP_DIR_SCRIPT_SRC: u8 = 1;
/// CSP directive identifier for `style-src`.
pub const CSP_DIR_STYLE_SRC: u8 = 2;
/// CSP directive identifier for `img-src`.
pub const CSP_DIR_IMG_SRC: u8 = 3;
/// CSP directive identifier for `font-src`.
pub const CSP_DIR_FONT_SRC: u8 = 4;
/// CSP directive identifier for `connect-src`.
pub const CSP_DIR_CONNECT_SRC: u8 = 5;
/// CSP directive identifier for `media-src`.
pub const CSP_DIR_MEDIA_SRC: u8 = 6;
/// CSP directive identifier for `object-src`.
pub const CSP_DIR_OBJECT_SRC: u8 = 7;
/// CSP directive identifier for `frame-src`.
pub const CSP_DIR_FRAME_SRC: u8 = 8;
/// CSP directive identifier for `worker-src`.
pub const CSP_DIR_WORKER_SRC: u8 = 9;
/// CSP directive identifier for `frame-ancestors`.
pub const CSP_DIR_FRAME_ANCESTORS: u8 = 10;
/// CSP directive identifier for `base-uri`.
pub const CSP_DIR_BASE_URI: u8 = 11;
/// CSP directive identifier for `form-action`.
pub const CSP_DIR_FORM_ACTION: u8 = 12;
/// CSP directive identifier for `upgrade-insecure-requests`.
pub const CSP_DIR_UPGRADE_INSECURE_REQUESTS: u8 = 13;
/// CSP directive identifier for `block-all-mixed-content`.
pub const CSP_DIR_BLOCK_ALL_MIXED_CONTENT: u8 = 14;
/// CSP directive identifier for `sandbox`.
pub const CSP_DIR_SANDBOX: u8 = 15;
/// CSP directive identifier for `report-uri`.
pub const CSP_DIR_REPORT_URI: u8 = 16;
/// CSP directive identifier for `report-to`.
pub const CSP_DIR_REPORT_TO: u8 = 17;

/// CSP source kind identifier for `'none'`.
pub const CSP_SRC_NONE: u8 = 0;
/// CSP source kind identifier for `'self'`.
pub const CSP_SRC_SELF: u8 = 1;
/// CSP source kind identifier for per-response `'nonce-<value>'`.
pub const CSP_SRC_NONCE: u8 = 2;
/// CSP source kind identifier for `'unsafe-inline'`.
pub const CSP_SRC_UNSAFE_INLINE: u8 = 3;
/// CSP source kind identifier for `'unsafe-eval'`.
pub const CSP_SRC_UNSAFE_EVAL: u8 = 4;
/// CSP source kind identifier for `'strict-dynamic'`.
pub const CSP_SRC_STRICT_DYNAMIC: u8 = 5;
/// CSP source kind identifier for a validated native scheme/host/hash/token source.
pub const CSP_SRC_NATIVE: u8 = 6;

/// Stable C-ABI status codes across `effect_server_web_bridge`.
#[repr(i32)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum WebStatus {
    /// Operation succeeded.
    Ok = 0,
    /// Invalid pointer, UTF-8 slice, or ABI contract violation.
    Invalid = 1,
    /// Invalid or conflicting Web/security/Prometheus configuration.
    Configuration = 2,
    /// Malformed HTTP/forwarding metadata.
    Metadata = 3,
    /// Policy stage rejected the operation.
    Rejected = 4,
    /// Prepared slot/collector/owner capacity exhausted.
    MemoryNoSlot = 5,
    /// Requested value exceeds admitted storage capacity or overflows arithmetic.
    MemoryTooLarge = 6,
    /// Regional partition budget exceeded or backing allocation refused.
    MemoryBudget = 7,
    /// Regional memory pool or handle is closed/sealed.
    MemoryClosed = 8,
    /// Regional resource is currently busy.
    MemoryBusy = 9,
    /// Localization catalog or selection error.
    Localization = 10,
    /// Operational availability probe error.
    Availability = 11,
    /// Finite response exceeded configured byte bound.
    ResponseLimit = 12,
    /// Underlying OS/native I/O error.
    NativeIo = 13,
    /// SQL readiness or sync observation failed.
    SqlFailed = 14,
    /// Isolated Prometheus listener or registry operation failed.
    PrometheusFailed = 15,
    /// Optional Cargo feature required for this entrypoint is not enabled.
    UnsupportedFeature = 16,
    /// Unexpected Effect defect, interruption, or FFI unwind boundary catch.
    Defect = 17,
}

impl WebStatus {
    /// Convert this status code into its raw `i32` C-ABI representation.
    #[must_use]
    pub const fn as_i32(self) -> i32 {
        self as i32
    }

    /// Map an exact `effect::memory::MemoryError` into its C-ABI `WebStatus`.
    #[must_use]
    pub const fn from_memory(err: MemoryError) -> Self {
        match err {
            MemoryError::NoSlot
            | MemoryError::CapacityExceeded { .. }
            | MemoryError::CollectionReservationFailed
            | MemoryError::OwnerLimit => Self::MemoryNoSlot,
            MemoryError::ValueTooLarge { .. } | MemoryError::ArithmeticOverflow => {
                Self::MemoryTooLarge
            }
            MemoryError::BudgetExceeded { .. }
            | MemoryError::Exhausted { .. }
            | MemoryError::BackingAllocationFailed
            | MemoryError::BackingExceedsBudget { .. } => Self::MemoryBudget,
            MemoryError::Closed | MemoryError::Sealed | MemoryError::PreparedOnly => {
                Self::MemoryClosed
            }
            MemoryError::Busy => Self::MemoryBusy,
            MemoryError::InvalidLayout
            | MemoryError::UnknownRegion(_)
            | MemoryError::DuplicateRegion(_)
            | MemoryError::UnsupportedAlignment { .. }
            | MemoryError::NotSealed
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
            | MemoryError::ControlPoolAlias => Self::Invalid,
        }
    }

    /// Map an exact `effect_server_web::WebError` into its C-ABI `WebStatus`.
    #[must_use]
    pub const fn from_web_error(err: &WebError) -> Self {
        match err {
            WebError::Configuration(_) => Self::Configuration,
            WebError::Memory(m) => Self::from_memory(*m),
            WebError::Metadata(_) => Self::Metadata,
            WebError::Localization(_) => Self::Localization,
            WebError::Rejected(_) => Self::Rejected,
            WebError::Availability(_) => Self::Availability,
            WebError::ResponseLimit { .. } => Self::ResponseLimit,
        }
    }
}

/// Consumer-configured admission bounds for `WebAsgiHook` security stages
/// (`authentication`, `authorization`, `antiforgery`).
///
/// - `auth_max_in_flight == 0`: disables admission bounding (requires `auth_queue_limit == 0`).
/// - `auth_max_in_flight > 0`: provisions a regional `PreparedProviderAdmission` inside
///   `Region[WebSegment]` (`web.host_ext`) and bounds security stages via
///   `effect_server_web::identity::admitted_stage` (plus an optional bounded `PreparedSemaphore`
///   waiter queue when `auth_queue_limit > 0`), returning `503 Service Unavailable` cleanly on
///   exhaustion without unbounded queue growth.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct WebAuthAdmissionConfig {
    /// Maximum concurrent in-flight security stage executions (`0` disables admission bounding).
    pub auth_max_in_flight: u32,
    /// Maximum bounded queued waiters behind the in-flight permits (`0` = immediate try-admit
    /// returning `503` on saturation; `> 0` requires `auth_max_in_flight > 0`).
    pub auth_queue_limit: u32,
}

impl WebAuthAdmissionConfig {
    /// Report whether security-stage admission bounding is enabled.
    #[must_use]
    pub const fn is_enabled(self) -> bool {
        self.auth_max_in_flight > 0
    }
}

/// Consumer-supplied explicit capacities for computing exact checked `WebDemand`
/// (zero hidden library defaults, zero silent clamps).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct WebCapacities {
    /// Maximum URL-encoded body bytes for method-override form fallback (`0` disables).
    pub method_override_form_bytes: u32,
    /// Maximum form fields for method-override form fallback (required `> 0` when form bytes `> 0`).
    pub method_override_form_fields: u32,
    /// Maximum concurrent scrapes on the isolated Prometheus listener (required `> 0` when enabled).
    pub prometheus_max_scrapes: u32,
    /// Maximum encoded Prometheus exposition bytes per scrape (required `> 0` when enabled).
    pub prometheus_output_bytes: u32,
    /// Explicit bounded collector capacity per metric family (counters, gauges, histograms).
    pub prometheus_collector_capacity: u32,
    /// Explicit maximum UTF-8 byte length per registered Prometheus metric name.
    pub prometheus_metric_name_bytes: u32,
    /// Explicit prepared body frame slots per management scrape request (`BodyPolicy.frames`).
    pub prometheus_body_frames: u32,
    /// Explicit maximum HTTP body chunk bytes on the management listener (`BodyPolicy.chunk_bytes`).
    pub prometheus_body_chunk_bytes: u32,
    /// Explicit graceful drain deadline in milliseconds for the Prometheus listener (`HostPolicy.drain`).
    pub prometheus_host_drain_timeout_ms: u32,
    /// Explicit UTF-8 byte limit per panic message in Prometheus `PreparedPanicPool`.
    pub prometheus_panic_message_bytes: u32,
    /// Maximum CSP header bytes budgeted by consumer (`0` if unused).
    pub max_csp_header_bytes: u32,
    /// Maximum concurrent HTTP requests budgeted by consumer.
    pub max_concurrent_requests: u32,
    /// Maximum concurrent `effect_web_diagnostics_process` calls executing against `WebRuntimeHandle`.
    pub diagnostics_concurrency: u32,
    /// Maximum concurrent `effect_web_sql_*` probes executing against `WebRuntimeHandle`.
    pub sql_probe_concurrency: u32,
    /// Non-zero enables isolated loopback Prometheus management host budgeting.
    pub prometheus_enabled: u8,
    /// Explicit zero padding preserving 4-byte alignment.
    pub pad0: [u8; 3],
    /// Reserved flags (must be `0`).
    pub reserved_flags: u32,
    /// Maximum concurrent in-flight security stage executions budgeted in `Region[WebSegment]`
    /// (`0` disables `PreparedProviderAdmission` budgeting; requires `auth_queue_limit == 0`).
    pub auth_max_in_flight: u32,
    /// Maximum bounded queued waiters behind security-stage permits (`0` = immediate try-admit).
    pub auth_queue_limit: u32,
}

/// Explicit consumer-supplied Prometheus host startup configuration passed to
/// `effect_web_prometheus_start` (zero library defaults or heuristics).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct WebPrometheusConfig {
    /// Loopback bind socket address string (e.g. `"127.0.0.1:0"` or `"[::1]:0"`).
    pub bind_addr: MojoSlice,
    /// Exact literal scrape route path (e.g. `"/metrics"`).
    pub scrape_path: MojoSlice,
    /// Maximum concurrent scrapes (must be `>= 1`).
    pub max_scrapes: usize,
    /// Maximum encoded exposition bytes per scrape (must be `>= 1`).
    pub max_output_bytes: usize,
    /// Bounded collector capacity per metric family (counters, gauges, histograms; must be `>= 1`).
    pub collector_capacity: usize,
    /// Maximum UTF-8 byte length per registered metric name (must be `>= 1`).
    pub max_metric_name_bytes: usize,
    /// Prepared body frame slots per management scrape request (`BodyPolicy.frames`; must be `>= 1`).
    pub body_frames: usize,
    /// Maximum HTTP body chunk bytes on the management listener (`BodyPolicy.chunk_bytes`; must be `>= 1`).
    pub body_chunk_bytes: usize,
    /// Graceful drain deadline in milliseconds (`HostPolicy.drain`; must be `>= 1`).
    pub host_drain_timeout_ms: u64,
    /// UTF-8 byte limit per panic diagnostic message in `PreparedPanicPool` (must be `>= 1`).
    pub panic_message_bytes: usize,
}

impl Default for WebPrometheusConfig {
    fn default() -> Self {
        let empty = MojoSlice::empty();
        Self {
            bind_addr: empty,
            scrape_path: empty,
            max_scrapes: 0,
            max_output_bytes: 0,
            collector_capacity: 0,
            max_metric_name_bytes: 0,
            body_frames: 0,
            body_chunk_bytes: 0,
            host_drain_timeout_ms: 0,
            panic_message_bytes: 0,
        }
    }
}

/// Checked minimum physical byte floors for the consumer's `Region[WebSegment]`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct WebDemand {
    /// Exact minimum total segment backing bytes required for `Region[WebSegment]`.
    pub min_total_segment_bytes: usize,
    /// Exact minimum power-of-two segment alignment required by all partitions and control headers.
    pub required_alignment: usize,
    /// Exact minimum byte floor for partition `web.host_ext`.
    pub min_host_ext_bytes: usize,
    /// Exact minimum byte floor for partition `web.prometheus_out`.
    pub min_prometheus_out_bytes: usize,
    /// Exact `MethodOverride::prepared_form_storage_bytes()` reported for ASGI decoded byte pools.
    pub method_override_form_bytes: usize,
    /// Exact `PreparedMetricsOutput::storage_bytes()` payload demand before allocator headers.
    pub prometheus_metrics_bytes: usize,
    /// Exact `Web::prepared_hook_demand().startup_recipe_frames`.
    pub hook_startup_recipe_frames: usize,
    /// Exact `Web::prepared_hook_demand().per_request_recipe_frames`.
    pub hook_per_request_recipe_frames: usize,
    /// Exact `Web::prepared_hook_demand().recipe_frame_layout.size()`.
    pub hook_recipe_frame_bytes: usize,
    /// Exact `Web::prepared_hook_demand().recipe_frame_layout.align()`.
    pub hook_recipe_frame_align: usize,
    /// Exact `Web::prepared_hook_demand().work_frame_layout.size()`.
    pub hook_work_frame_bytes: usize,
    /// Exact `Web::prepared_hook_demand().work_frame_layout.align()`.
    pub hook_work_frame_align: usize,
    /// Exact per-request CSP response-header buffer bytes requested by consumer (`0` if unused).
    pub csp_response_header_bytes: usize,
    /// Exact `REGION_BODIES` backing bytes for `PreparedEndpointBytePools` response-header buffers
    /// sized for `max_concurrent_requests` x `max_csp_header_bytes` (`0` if unused).
    pub csp_response_header_pool_bytes: usize,
    /// Exact `Region[WebSegment]` (`web.host_ext`) bytes reserved for `PreparedProviderAdmission`
    /// (plus optional bounded `PreparedSemaphore` waiter queue and regional `EffectConstruction`
    /// recipe frame pool; `0` when admission bounding is disabled).
    pub auth_admission_bytes: usize,
}

/// Consumer-supplied physical byte budget for the 2 disjoint Rust partitions in `Region[WebSegment]`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct WebSegmentBudget {
    /// Total consumer-committed segment backing bytes.
    pub total_segment_bytes: usize,
    /// Power-of-two alignment of the consumer's segment backing.
    pub alignment: usize,
    /// Partition byte budget assigned to `web.host_ext`.
    pub host_ext_bytes: usize,
    /// Partition byte budget assigned to `web.prometheus_out`.
    pub prometheus_out_bytes: usize,
}

impl WebSegmentBudget {
    /// Checked sum of all sub-partition byte budgets.
    #[must_use]
    pub const fn sub_partition_sum(&self) -> Option<usize> {
        self.host_ext_bytes.checked_add(self.prometheus_out_bytes)
    }
}

/// Live telemetry snapshot across both Rust partitions in `Region[WebSegment]`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct WebMemoryReport {
    /// Total allocator-visible committed backing bytes.
    pub committed_bytes: usize,
    /// Bytes occupied by root `MemoryPlan` control tables.
    pub root_control_bytes: usize,
    /// Bytes assigned to partition storage spans.
    pub partition_storage_bytes: usize,
    /// Live usage telemetry for `web.host_ext`.
    pub host_ext: MojoRegionUsage,
    /// Live usage telemetry for `web.prometheus_out`.
    pub prometheus_out: MojoRegionUsage,
}

/// Native POSIX process diagnostic snapshot returned by `effect_web_diagnostics_process`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct WebProcessDiagnostics {
    /// Accumulated process CPU time in microseconds (user + system reported by `RuntimeSnapshot`).
    pub user_cpu_micros: u64,
    /// Reserved system CPU microseconds field (set to `0` since `RuntimeSnapshot` reports combined CPU).
    pub system_cpu_micros: u64,
    /// Peak resident set size in bytes when reported by OS diagnostics.
    pub peak_resident_bytes: u64,
    /// Voluntary context switches (set to `0` when unreported by `RuntimeSnapshot`).
    pub voluntary_ctx_switches: u64,
    /// Involuntary context switches (set to `0` when unreported by `RuntimeSnapshot`).
    pub involuntary_ctx_switches: u64,
    /// Observation wall-clock Unix epoch timestamp in milliseconds.
    pub unix_timestamp_ms: u64,
    /// Native OS process identifier.
    pub process_id: u32,
    /// Non-zero when `user_cpu_micros` is an available OS measurement.
    pub cpu_available: u8,
    /// Non-zero when `peak_resident_bytes` is an available OS measurement.
    pub rss_available: u8,
    /// Explicit zero padding preserving 8-byte alignment.
    pub pad0: [u8; 2],
}

/// Safe SQL sync observation projected from untouched `effect_server_web::database::SyncObservation`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct WebSqlSyncObservation {
    /// Native signed change-data-capture operation count.
    pub cdc_operations: i64,
    /// Native main write-ahead-log size in bytes.
    pub main_wal_bytes: u64,
    /// Native revert write-ahead-log size in bytes.
    pub revert_wal_bytes: u64,
    /// Native total network bytes sent.
    pub network_sent_bytes: usize,
    /// Native total network bytes received.
    pub network_received_bytes: usize,
    /// Native last pull acknowledgment timestamp in Unix seconds (valid when `has_last_pull != 0`).
    pub last_pull_unix_seconds: i64,
    /// Native last push acknowledgment timestamp in Unix seconds (valid when `has_last_push != 0`).
    pub last_push_unix_seconds: i64,
    /// Non-zero when `last_pull_unix_seconds` was reported by the SQL sync provider.
    pub has_last_pull: u8,
    /// Non-zero when `last_push_unix_seconds` was reported by the SQL sync provider.
    pub has_last_push: u8,
    /// Explicit zero padding preserving 8-byte alignment.
    pub pad0: [u8; 6],
}

/// One HTTP header name/value pair passed across C-ABI.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct WebHeaderPair {
    /// HTTP header name slice.
    pub name: MojoSlice,
    /// HTTP header value slice.
    pub value: MojoSlice,
}

/// One typed CSP source passed across C-ABI.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct WebCspSource {
    /// Native token slice (used when `kind == CSP_SRC_NATIVE`).
    pub value: MojoSlice,
    /// Source kind discriminant (`CSP_SRC_*`).
    pub kind: u8,
    /// Explicit zero padding preserving 8-byte alignment.
    pub pad0: [u8; 7],
}

/// One typed CSP directive with its source list passed across C-ABI.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct WebCspDirective {
    /// Pointer to `source_count` initialized `WebCspSource` entries (`null` allowed when `source_count == 0`).
    pub sources: *const WebCspSource,
    /// Number of sources in this directive (`0` for valueless flag directives).
    pub source_count: usize,
    /// Directive discriminant (`CSP_DIR_*`).
    pub directive_id: u8,
    /// Explicit zero padding preserving 8-byte alignment.
    pub pad0: [u8; 7],
}

/// Complete native security, transport, compression, static-assets, forwarding,
/// CSP, HSTS, and method-override configuration passed to `effect_web_install_asgi_hook`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct WebSecurityConfig {
    /// Static asset mount URL prefix (must not be `"/"`).
    pub static_prefix: MojoSlice,
    /// Filesystem directory served by `tower_http::services::ServeDir`.
    pub static_directory: MojoSlice,
    /// Explicit allowed CORS origin slices.
    pub cors_origins: *const MojoSlice,
    /// Number of explicit CORS origins.
    pub cors_origin_count: usize,
    /// Explicit allowed CORS HTTP method slices.
    pub cors_methods: *const MojoSlice,
    /// Number of explicit CORS methods.
    pub cors_method_count: usize,
    /// Explicit allowed CORS request header slices.
    pub cors_headers: *const MojoSlice,
    /// Number of explicit CORS request headers.
    pub cors_header_count: usize,
    /// Explicit exposed CORS response header slices.
    pub cors_expose_headers: *const MojoSlice,
    /// Number of exposed CORS response headers.
    pub cors_expose_header_count: usize,
    /// Preflight `Access-Control-Max-Age` in whole seconds (`0` omits header).
    pub cors_max_age_seconds: u64,
    /// Encoded request body limit in bytes (`0` disables body limit).
    pub body_limit_bytes: usize,
    /// Trusted forwarding proxy peer IP address slices.
    pub trusted_peers: *const MojoSlice,
    /// Number of trusted forwarding proxy peers.
    pub trusted_peer_count: usize,
    /// Maximum forwarded proxy hops validated from right to left.
    pub trusted_max_hops: usize,
    /// HTTP header checked first for POST method override.
    pub method_override_header: MojoSlice,
    /// URL-encoded form field checked when form fallback is enabled.
    pub method_override_form_field: MojoSlice,
    /// Allowlisted mutation HTTP method slices for method override.
    pub method_override_allowed: *const MojoSlice,
    /// Number of allowlisted mutation methods.
    pub method_override_allowed_count: usize,
    /// Maximum URL-encoded form body bytes for method-override fallback (`0` disables form fallback).
    pub method_override_form_body_bytes: usize,
    /// Maximum URL-encoded form fields for method-override fallback.
    pub method_override_form_max_fields: usize,
    /// Explicit `Referrer-Policy` header value when browser defaults are enabled.
    pub referrer_policy: MojoSlice,
    /// Explicit `X-Frame-Options` header value when browser defaults are enabled.
    pub frame_options: MojoSlice,
    /// Array of typed CSP directives.
    pub csp_directives: *const WebCspDirective,
    /// Number of CSP directives.
    pub csp_directive_count: usize,
    /// HSTS `max-age` in whole seconds when HSTS is enabled.
    pub hsts_max_age_seconds: u64,
    /// Array of custom response header pairs.
    pub custom_headers: *const WebHeaderPair,
    /// Number of custom response header pairs.
    pub custom_header_count: usize,
    /// Non-zero enables native static file serving.
    pub static_enabled: u8,
    /// Non-zero enables `index.html` resolution on directories.
    pub static_append_index: u8,
    /// Bitmask of `COMPRESS_*` flags enabling response compression codecs.
    pub compression_flags: u8,
    /// Non-zero enables native CORS policy enforcement.
    pub cors_enabled: u8,
    /// Non-zero allows wildcard CORS origin (`*`).
    pub cors_allow_any_origin: u8,
    /// Non-zero sets `Access-Control-Allow-Credentials: true`.
    pub cors_allow_credentials: u8,
    /// Non-zero enables trusted proxy forwarding resolution.
    pub forwarding_enabled: u8,
    /// Non-zero selects RFC 7239 `Forwarded`; `0` selects legacy `X-Forwarded-*`.
    pub forwarding_standard_header: u8,
    /// Non-zero forces per-request cryptographic CSP nonce generation.
    pub nonce_enabled: u8,
    /// Non-zero enables POST method override.
    pub method_override_enabled: u8,
    /// Non-zero enables explicit browser default headers (`nosniff`, `Referrer-Policy`, `X-Frame-Options`).
    pub browser_defaults_enabled: u8,
    /// Non-zero enables Content-Security-Policy emission.
    pub csp_enabled: u8,
    /// Non-zero emits CSP under `Content-Security-Policy-Report-Only`.
    pub csp_report_only: u8,
    /// Non-zero enables HSTS emission over verified HTTPS transport.
    pub hsts_enabled: u8,
    /// Non-zero appends `includeSubDomains` to HSTS.
    pub hsts_include_subdomains: u8,
    /// Non-zero appends `preload` to HSTS (requires `hsts_include_subdomains != 0`).
    pub hsts_preload: u8,
    /// Consumer-configured admission bounds for `authentication`, `authorization`, and
    /// `antiforgery` security stages (`0` = disabled).
    pub auth_admission: WebAuthAdmissionConfig,
}

impl Default for WebSecurityConfig {
    fn default() -> Self {
        let empty = MojoSlice::empty();
        Self {
            static_prefix: empty,
            static_directory: empty,
            cors_origins: core::ptr::null(),
            cors_origin_count: 0,
            cors_methods: core::ptr::null(),
            cors_method_count: 0,
            cors_headers: core::ptr::null(),
            cors_header_count: 0,
            cors_expose_headers: core::ptr::null(),
            cors_expose_header_count: 0,
            cors_max_age_seconds: 0,
            body_limit_bytes: 0,
            trusted_peers: core::ptr::null(),
            trusted_peer_count: 0,
            trusted_max_hops: 0,
            method_override_header: empty,
            method_override_form_field: empty,
            method_override_allowed: core::ptr::null(),
            method_override_allowed_count: 0,
            method_override_form_body_bytes: 0,
            method_override_form_max_fields: 0,
            referrer_policy: empty,
            frame_options: empty,
            csp_directives: core::ptr::null(),
            csp_directive_count: 0,
            hsts_max_age_seconds: 0,
            custom_headers: core::ptr::null(),
            custom_header_count: 0,
            static_enabled: 0,
            static_append_index: 0,
            compression_flags: 0,
            cors_enabled: 0,
            cors_allow_any_origin: 0,
            cors_allow_credentials: 0,
            forwarding_enabled: 0,
            forwarding_standard_header: 0,
            nonce_enabled: 0,
            method_override_enabled: 0,
            browser_defaults_enabled: 0,
            csp_enabled: 0,
            csp_report_only: 0,
            hsts_enabled: 0,
            hsts_include_subdomains: 0,
            hsts_preload: 0,
            auth_admission: WebAuthAdmissionConfig::default(),
        }
    }
}

/// Bound loopback address returned by `effect_web_prometheus_start`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct WebBoundAddr {
    /// IPv4 octets in `ip_bytes[0..4]` (when `is_ipv6 == 0`) or 16 IPv6 octets (when `is_ipv6 != 0`).
    pub ip_bytes: [u8; 16],
    /// Bound TCP port number in host byte order.
    pub port: u16,
    /// Non-zero for IPv6 loopback, `0` for IPv4 loopback.
    pub is_ipv6: u8,
    /// Explicit zero padding preserving 2-byte alignment.
    pub pad0: u8,
}

// Compile-time ABI size, alignment, and field-offset locks matching `include/effect_server_web_bridge.h`
// and Mojo `effect_server_web/ffi.mojo`.
const _: () = {
    assert!(size_of::<WebAuthAdmissionConfig>() == 8);
    assert!(align_of::<WebAuthAdmissionConfig>() == 4);
    assert!(offset_of!(WebAuthAdmissionConfig, auth_max_in_flight) == 0);
    assert!(offset_of!(WebAuthAdmissionConfig, auth_queue_limit) == 4);

    assert!(size_of::<WebCapacities>() == 72);
    assert!(align_of::<WebCapacities>() == 4);
    assert!(offset_of!(WebCapacities, method_override_form_bytes) == 0);
    assert!(offset_of!(WebCapacities, method_override_form_fields) == 4);
    assert!(offset_of!(WebCapacities, prometheus_max_scrapes) == 8);
    assert!(offset_of!(WebCapacities, prometheus_output_bytes) == 12);
    assert!(offset_of!(WebCapacities, prometheus_collector_capacity) == 16);
    assert!(offset_of!(WebCapacities, prometheus_metric_name_bytes) == 20);
    assert!(offset_of!(WebCapacities, prometheus_body_frames) == 24);
    assert!(offset_of!(WebCapacities, prometheus_body_chunk_bytes) == 28);
    assert!(offset_of!(WebCapacities, prometheus_host_drain_timeout_ms) == 32);
    assert!(offset_of!(WebCapacities, prometheus_panic_message_bytes) == 36);
    assert!(offset_of!(WebCapacities, max_csp_header_bytes) == 40);
    assert!(offset_of!(WebCapacities, max_concurrent_requests) == 44);
    assert!(offset_of!(WebCapacities, diagnostics_concurrency) == 48);
    assert!(offset_of!(WebCapacities, sql_probe_concurrency) == 52);
    assert!(offset_of!(WebCapacities, prometheus_enabled) == 56);
    assert!(offset_of!(WebCapacities, pad0) == 57);
    assert!(offset_of!(WebCapacities, reserved_flags) == 60);
    assert!(offset_of!(WebCapacities, auth_max_in_flight) == 64);
    assert!(offset_of!(WebCapacities, auth_queue_limit) == 68);

    assert!(size_of::<WebPrometheusConfig>() == 96);
    assert!(align_of::<WebPrometheusConfig>() == 8);
    assert!(offset_of!(WebPrometheusConfig, bind_addr) == 0);
    assert!(offset_of!(WebPrometheusConfig, scrape_path) == 16);
    assert!(offset_of!(WebPrometheusConfig, max_scrapes) == 32);
    assert!(offset_of!(WebPrometheusConfig, max_output_bytes) == 40);
    assert!(offset_of!(WebPrometheusConfig, collector_capacity) == 48);
    assert!(offset_of!(WebPrometheusConfig, max_metric_name_bytes) == 56);
    assert!(offset_of!(WebPrometheusConfig, body_frames) == 64);
    assert!(offset_of!(WebPrometheusConfig, body_chunk_bytes) == 72);
    assert!(offset_of!(WebPrometheusConfig, host_drain_timeout_ms) == 80);
    assert!(offset_of!(WebPrometheusConfig, panic_message_bytes) == 88);

    assert!(size_of::<WebDemand>() == 120);
    assert!(align_of::<WebDemand>() == 8);
    assert!(offset_of!(WebDemand, min_total_segment_bytes) == 0);
    assert!(offset_of!(WebDemand, required_alignment) == 8);
    assert!(offset_of!(WebDemand, min_host_ext_bytes) == 16);
    assert!(offset_of!(WebDemand, min_prometheus_out_bytes) == 24);
    assert!(offset_of!(WebDemand, method_override_form_bytes) == 32);
    assert!(offset_of!(WebDemand, prometheus_metrics_bytes) == 40);
    assert!(offset_of!(WebDemand, hook_startup_recipe_frames) == 48);
    assert!(offset_of!(WebDemand, hook_per_request_recipe_frames) == 56);
    assert!(offset_of!(WebDemand, hook_recipe_frame_bytes) == 64);
    assert!(offset_of!(WebDemand, hook_recipe_frame_align) == 72);
    assert!(offset_of!(WebDemand, hook_work_frame_bytes) == 80);
    assert!(offset_of!(WebDemand, hook_work_frame_align) == 88);
    assert!(offset_of!(WebDemand, csp_response_header_bytes) == 96);
    assert!(offset_of!(WebDemand, csp_response_header_pool_bytes) == 104);
    assert!(offset_of!(WebDemand, auth_admission_bytes) == 112);

    assert!(size_of::<WebSegmentBudget>() == 32);
    assert!(align_of::<WebSegmentBudget>() == 8);
    assert!(size_of::<WebMemoryReport>() == 88);
    assert!(align_of::<WebMemoryReport>() == 8);
    assert!(size_of::<WebProcessDiagnostics>() == 56);
    assert!(align_of::<WebProcessDiagnostics>() == 8);
    assert!(size_of::<WebSqlSyncObservation>() == 64);
    assert!(align_of::<WebSqlSyncObservation>() == 8);
    assert!(size_of::<WebHeaderPair>() == 32);
    assert!(align_of::<WebHeaderPair>() == 8);
    assert!(size_of::<WebCspSource>() == 24);
    assert!(align_of::<WebCspSource>() == 8);
    assert!(size_of::<WebCspDirective>() == 24);
    assert!(align_of::<WebCspDirective>() == 8);
    assert!(size_of::<WebSecurityConfig>() == 296);
    assert!(align_of::<WebSecurityConfig>() == 8);
    assert!(offset_of!(WebSecurityConfig, auth_admission) == 288);
    assert!(size_of::<WebBoundAddr>() == 20);
    assert!(align_of::<WebBoundAddr>() == 2);
};
