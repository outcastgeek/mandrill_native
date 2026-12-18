"""C-ABI structs, comptime layout locks, and thin `external_call` bindings for `effect_server_web_bridge`.

Mirrors `mpkgs/effect_server_web/include/effect_server_web_bridge.h` and
`mpkgs/effect_server_web/rust/src/abi.rs` 1-for-1. `assert_web_c_abi_layouts()`
enforces exact size and alignment at compile time so ABI drift cannot compile.
"""

from std.collections import Array
from std.collections.string import StringSpan
from std.ffi import c_size_t, external_call
from std.sys import align_of, size_of

# Comptime demand bridge selector matching `crates/mandrill_comptime/src/demand.rs::BRIDGE_WEB`.
comptime BRIDGE_ID_WEB = UInt64(6)

# Status codes matching Rust `WebStatus`
comptime WEB_OK = Int32(0)
comptime WEB_ERR_STATUS_INVALID = Int32(1)
comptime WEB_ERR_STATUS_CONFIGURATION = Int32(2)
comptime WEB_ERR_STATUS_METADATA = Int32(3)
comptime WEB_ERR_STATUS_REJECTED = Int32(4)
comptime WEB_ERR_STATUS_MEMORY_NO_SLOT = Int32(5)
comptime WEB_ERR_STATUS_MEMORY_TOO_LARGE = Int32(6)
comptime WEB_ERR_STATUS_MEMORY_BUDGET = Int32(7)
comptime WEB_ERR_STATUS_MEMORY_CLOSED = Int32(8)
comptime WEB_ERR_STATUS_MEMORY_BUSY = Int32(9)
comptime WEB_ERR_STATUS_LOCALIZATION = Int32(10)
comptime WEB_ERR_STATUS_AVAILABILITY = Int32(11)
comptime WEB_ERR_STATUS_RESPONSE_LIMIT = Int32(12)
comptime WEB_ERR_STATUS_NATIVE_IO = Int32(13)
comptime WEB_ERR_STATUS_SQL_FAILED = Int32(14)
comptime WEB_ERR_STATUS_PROMETHEUS_FAILED = Int32(15)
comptime WEB_ERR_STATUS_UNSUPPORTED_FEATURE = Int32(16)
comptime WEB_ERR_STATUS_DEFECT = Int32(17)

# Compression flags
comptime COMPRESS_NONE = UInt8(0)
comptime COMPRESS_GZIP = UInt8(1) << 0
comptime COMPRESS_BR = UInt8(1) << 1
comptime COMPRESS_DEFLATE = UInt8(1) << 2
comptime COMPRESS_ZSTD = UInt8(1) << 3

# CSP directive IDs
comptime CSP_DIR_DEFAULT_SRC = UInt8(0)
comptime CSP_DIR_SCRIPT_SRC = UInt8(1)
comptime CSP_DIR_STYLE_SRC = UInt8(2)
comptime CSP_DIR_IMG_SRC = UInt8(3)
comptime CSP_DIR_FONT_SRC = UInt8(4)
comptime CSP_DIR_CONNECT_SRC = UInt8(5)
comptime CSP_DIR_MEDIA_SRC = UInt8(6)
comptime CSP_DIR_OBJECT_SRC = UInt8(7)
comptime CSP_DIR_FRAME_SRC = UInt8(8)
comptime CSP_DIR_WORKER_SRC = UInt8(9)
comptime CSP_DIR_FRAME_ANCESTORS = UInt8(10)
comptime CSP_DIR_BASE_URI = UInt8(11)
comptime CSP_DIR_FORM_ACTION = UInt8(12)
comptime CSP_DIR_UPGRADE_INSECURE_REQUESTS = UInt8(13)
comptime CSP_DIR_BLOCK_ALL_MIXED_CONTENT = UInt8(14)
comptime CSP_DIR_SANDBOX = UInt8(15)
comptime CSP_DIR_REPORT_URI = UInt8(16)
comptime CSP_DIR_REPORT_TO = UInt8(17)

# CSP Level 3 §4.2 128-bit hexadecimal ResponseNonce byte length
comptime WEB_HEX_NONCE_BYTES = 32

# CSP source kind IDs
comptime CSP_SRC_NONE = UInt8(0)
comptime CSP_SRC_SELF = UInt8(1)
comptime CSP_SRC_NONCE = UInt8(2)
comptime CSP_SRC_UNSAFE_INLINE = UInt8(3)
comptime CSP_SRC_UNSAFE_EVAL = UInt8(4)
comptime CSP_SRC_STRICT_DYNAMIC = UInt8(5)
comptime CSP_SRC_NATIVE = UInt8(6)

# Thin C-ABI allocator callback aliases
comptime CWebAllocFn = def(
    c_size_t, c_size_t, c_size_t, Pointer[Int32, MutUnsafeUntrackedOrigin]
) abi(.c) thin -> c_size_t
comptime CWebDeallocFn = def(
    c_size_t, c_size_t, c_size_t, c_size_t
) abi(.c) thin -> None
comptime CWebDropCtxFn = def(c_size_t) abi(.c) thin -> None


@fieldwise_init
struct CWebSlice(Copyable, ImplicitlyCopyable, Movable):
    var data: c_size_t
    var len: c_size_t

    @staticmethod
    def empty() -> Self:
        return Self(c_size_t(0), c_size_t(0))

    @staticmethod
    def from_static(s: StaticString) -> Self:
        var raw = s.as_bytes()
        if len(raw) == 0:
            return Self.empty()
        return Self(c_size_t(Int(raw.unsafe_ptr())), c_size_t(len(raw)))

    @staticmethod
    def from_span[origin: ImmOrigin](span: Span[UInt8, origin]) -> Self:
        if len(span) == 0:
            return Self.empty()
        return Self(c_size_t(Int(span.unsafe_ptr())), c_size_t(len(span)))

    @staticmethod
    def from_string(s: String) -> Self:
        var raw = s.as_bytes()
        if len(raw) == 0:
            return Self.empty()
        return Self(c_size_t(Int(raw.unsafe_ptr())), c_size_t(len(raw)))


@fieldwise_init
struct CWebAllocatorVTable(Copyable, ImplicitlyCopyable, Movable):
    var ctx: c_size_t
    var allocate: CWebAllocFn
    var deallocate: CWebDeallocFn
    var drop_ctx: CWebDropCtxFn


@fieldwise_init
struct CWebRegionUsage(Copyable, ImplicitlyCopyable, Movable):
    var capacity_bytes: c_size_t
    var active_bytes: c_size_t
    var peak_bytes: c_size_t
    var refusals: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(c_size_t(0), c_size_t(0), c_size_t(0), c_size_t(0))


@fieldwise_init
struct CWebAuthAdmissionConfig(Copyable, ImplicitlyCopyable, Movable):
    var auth_max_in_flight: UInt32
    var auth_queue_limit: UInt32

    @staticmethod
    def disabled() -> Self:
        return Self(UInt32(0), UInt32(0))


@fieldwise_init
struct CWebCapacities(Copyable, ImplicitlyCopyable, Movable):
    var method_override_form_bytes: UInt32
    var method_override_form_fields: UInt32
    var prometheus_max_scrapes: UInt32
    var prometheus_output_bytes: UInt32
    var prometheus_collector_capacity: UInt32
    var prometheus_metric_name_bytes: UInt32
    var prometheus_body_frames: UInt32
    var prometheus_body_chunk_bytes: UInt32
    var prometheus_host_drain_timeout_ms: UInt32
    var prometheus_panic_message_bytes: UInt32
    var max_csp_header_bytes: UInt32
    var max_concurrent_requests: UInt32
    var diagnostics_concurrency: UInt32
    var sql_probe_concurrency: UInt32
    var prometheus_enabled: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var reserved_flags: UInt32
    var auth_max_in_flight: UInt32
    var auth_queue_limit: UInt32


@fieldwise_init
struct CWebPrometheusConfig(Copyable, ImplicitlyCopyable, Movable):
    var bind_addr: CWebSlice
    var scrape_path: CWebSlice
    var max_scrapes: c_size_t
    var max_output_bytes: c_size_t
    var collector_capacity: c_size_t
    var max_metric_name_bytes: c_size_t
    var body_frames: c_size_t
    var body_chunk_bytes: c_size_t
    var host_drain_timeout_ms: UInt64
    var panic_message_bytes: c_size_t


@fieldwise_init
struct CWebDemand(Copyable, ImplicitlyCopyable, Movable):
    var min_total_segment_bytes: c_size_t
    var required_alignment: c_size_t
    var min_host_ext_bytes: c_size_t
    var min_prometheus_out_bytes: c_size_t
    var method_override_form_bytes: c_size_t
    var prometheus_metrics_bytes: c_size_t
    var hook_startup_recipe_frames: c_size_t
    var hook_per_request_recipe_frames: c_size_t
    var hook_recipe_frame_bytes: c_size_t
    var hook_recipe_frame_align: c_size_t
    var hook_work_frame_bytes: c_size_t
    var hook_work_frame_align: c_size_t
    var csp_response_header_bytes: c_size_t
    var csp_response_header_pool_bytes: c_size_t
    var auth_admission_bytes: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
        )


@fieldwise_init
struct CWebSegmentBudget(Copyable, ImplicitlyCopyable, Movable):
    var total_segment_bytes: c_size_t
    var alignment: c_size_t
    var host_ext_bytes: c_size_t
    var prometheus_out_bytes: c_size_t


@fieldwise_init
struct CWebMemoryReport(Copyable, ImplicitlyCopyable, Movable):
    var committed_bytes: c_size_t
    var root_control_bytes: c_size_t
    var partition_storage_bytes: c_size_t
    var host_ext: CWebRegionUsage
    var prometheus_out: CWebRegionUsage

    @staticmethod
    def zeroed() -> Self:
        return Self(
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            CWebRegionUsage.zeroed(),
            CWebRegionUsage.zeroed(),
        )


@fieldwise_init
struct CWebProcessDiagnostics(Copyable, ImplicitlyCopyable, Movable):
    var user_cpu_micros: UInt64
    var system_cpu_micros: UInt64
    var peak_resident_bytes: UInt64
    var voluntary_ctx_switches: UInt64
    var involuntary_ctx_switches: UInt64
    var unix_timestamp_ms: UInt64
    var process_id: UInt32
    var cpu_available: UInt8
    var rss_available: UInt8
    var pad0: UInt8
    var pad1: UInt8

    @staticmethod
    def zeroed() -> Self:
        return Self(
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt64(0),
            UInt32(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
        )


@fieldwise_init
struct CWebSqlSyncObservation(Copyable, ImplicitlyCopyable, Movable):
    var cdc_operations: Int64
    var main_wal_bytes: UInt64
    var revert_wal_bytes: UInt64
    var network_sent_bytes: c_size_t
    var network_received_bytes: c_size_t
    var last_pull_unix_seconds: Int64
    var last_push_unix_seconds: Int64
    var has_last_pull: UInt8
    var has_last_push: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var pad5: UInt8

    @staticmethod
    def zeroed() -> Self:
        return Self(
            Int64(0),
            UInt64(0),
            UInt64(0),
            c_size_t(0),
            c_size_t(0),
            Int64(0),
            Int64(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
        )


@fieldwise_init
struct CWebHeaderPair(Copyable, ImplicitlyCopyable, Movable):
    var name: CWebSlice
    var value: CWebSlice


@fieldwise_init
struct CWebCspSource(Copyable, ImplicitlyCopyable, Movable):
    var value: CWebSlice
    var kind: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var pad5: UInt8
    var pad6: UInt8


@fieldwise_init
struct CWebCspDirective(Copyable, ImplicitlyCopyable, Movable):
    var sources: c_size_t
    var source_count: c_size_t
    var directive_id: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var pad5: UInt8
    var pad6: UInt8


@fieldwise_init
struct CWebSecurityConfig(Copyable, ImplicitlyCopyable, Movable):
    var static_prefix: CWebSlice
    var static_directory: CWebSlice
    var cors_origins: c_size_t
    var cors_origin_count: c_size_t
    var cors_methods: c_size_t
    var cors_method_count: c_size_t
    var cors_headers: c_size_t
    var cors_header_count: c_size_t
    var cors_expose_headers: c_size_t
    var cors_expose_header_count: c_size_t
    var cors_max_age_seconds: UInt64
    var body_limit_bytes: c_size_t
    var trusted_peers: c_size_t
    var trusted_peer_count: c_size_t
    var trusted_max_hops: c_size_t
    var method_override_header: CWebSlice
    var method_override_form_field: CWebSlice
    var method_override_allowed: c_size_t
    var method_override_allowed_count: c_size_t
    var method_override_form_body_bytes: c_size_t
    var method_override_form_max_fields: c_size_t
    var referrer_policy: CWebSlice
    var frame_options: CWebSlice
    var csp_directives: c_size_t
    var csp_directive_count: c_size_t
    var hsts_max_age_seconds: UInt64
    var custom_headers: c_size_t
    var custom_header_count: c_size_t
    var static_enabled: UInt8
    var static_append_index: UInt8
    var compression_flags: UInt8
    var cors_enabled: UInt8
    var cors_allow_any_origin: UInt8
    var cors_allow_credentials: UInt8
    var forwarding_enabled: UInt8
    var forwarding_standard_header: UInt8
    var nonce_enabled: UInt8
    var method_override_enabled: UInt8
    var browser_defaults_enabled: UInt8
    var csp_enabled: UInt8
    var csp_report_only: UInt8
    var hsts_enabled: UInt8
    var hsts_include_subdomains: UInt8
    var hsts_preload: UInt8
    var auth_admission: CWebAuthAdmissionConfig

    @staticmethod
    def empty() -> Self:
        var z = CWebSlice.empty()
        return Self(
            z,
            z,
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            UInt64(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            z,
            z,
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            z,
            z,
            c_size_t(0),
            c_size_t(0),
            UInt64(0),
            c_size_t(0),
            c_size_t(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            CWebAuthAdmissionConfig.disabled(),
        )


struct CWebBoundAddr(Copyable, Movable):
    var ip_bytes: Array[UInt8, 16]
    var port: UInt16
    var is_ipv6: UInt8
    var pad0: UInt8

    def __init__(
        out self,
        var ip_bytes: Array[UInt8, 16],
        port: UInt16,
        is_ipv6: UInt8,
        pad0: UInt8,
    ):
        self.ip_bytes = ip_bytes^
        self.port = port
        self.is_ipv6 = is_ipv6
        self.pad0 = pad0

    def __init__(out self, *, copy: Self):
        self.ip_bytes = copy.ip_bytes.copy()
        self.port = copy.port
        self.is_ipv6 = copy.is_ipv6
        self.pad0 = copy.pad0

    @staticmethod
    def zeroed() -> Self:
        return Self(
            Array[UInt8, 16](fill=UInt8(0)),
            UInt16(0),
            UInt8(0),
            UInt8(0),
        )


def assert_web_c_abi_layouts():
    """Compile-time ABI layout lock matching Rust `rust/src/abi.rs` and `effect_server_web_bridge.h`.
    """
    comptime assert size_of[CWebSlice]() == 16, "CWebSlice size mismatch"
    comptime assert align_of[CWebSlice]() == 8, "CWebSlice align mismatch"
    comptime assert (
        size_of[CWebAllocatorVTable]() == 32
    ), "CWebAllocatorVTable size mismatch"
    comptime assert (
        align_of[CWebAllocatorVTable]() == 8
    ), "CWebAllocatorVTable align mismatch"
    comptime assert (
        size_of[CWebRegionUsage]() == 32
    ), "CWebRegionUsage size mismatch"
    comptime assert (
        align_of[CWebRegionUsage]() == 8
    ), "CWebRegionUsage align mismatch"
    comptime assert (
        size_of[CWebAuthAdmissionConfig]() == 8
    ), "CWebAuthAdmissionConfig size mismatch"
    comptime assert (
        align_of[CWebAuthAdmissionConfig]() == 4
    ), "CWebAuthAdmissionConfig align mismatch"
    comptime assert (
        size_of[CWebCapacities]() == 72
    ), "CWebCapacities size mismatch"
    comptime assert (
        align_of[CWebCapacities]() == 4
    ), "CWebCapacities align mismatch"
    comptime assert (
        size_of[CWebPrometheusConfig]() == 96
    ), "CWebPrometheusConfig size mismatch"
    comptime assert (
        align_of[CWebPrometheusConfig]() == 8
    ), "CWebPrometheusConfig align mismatch"
    comptime assert size_of[CWebDemand]() == 120, "CWebDemand size mismatch"
    comptime assert align_of[CWebDemand]() == 8, "CWebDemand align mismatch"
    comptime assert (
        size_of[CWebSegmentBudget]() == 32
    ), "CWebSegmentBudget size mismatch"
    comptime assert (
        align_of[CWebSegmentBudget]() == 8
    ), "CWebSegmentBudget align mismatch"
    comptime assert (
        size_of[CWebMemoryReport]() == 88
    ), "CWebMemoryReport size mismatch"
    comptime assert (
        align_of[CWebMemoryReport]() == 8
    ), "CWebMemoryReport align mismatch"
    comptime assert (
        size_of[CWebProcessDiagnostics]() == 56
    ), "CWebProcessDiagnostics size mismatch"
    comptime assert (
        align_of[CWebProcessDiagnostics]() == 8
    ), "CWebProcessDiagnostics align mismatch"
    comptime assert (
        size_of[CWebSqlSyncObservation]() == 64
    ), "CWebSqlSyncObservation size mismatch"
    comptime assert (
        align_of[CWebSqlSyncObservation]() == 8
    ), "CWebSqlSyncObservation align mismatch"
    comptime assert (
        size_of[CWebHeaderPair]() == 32
    ), "CWebHeaderPair size mismatch"
    comptime assert (
        align_of[CWebHeaderPair]() == 8
    ), "CWebHeaderPair align mismatch"
    comptime assert (
        size_of[CWebCspSource]() == 24
    ), "CWebCspSource size mismatch"
    comptime assert (
        align_of[CWebCspSource]() == 8
    ), "CWebCspSource align mismatch"
    comptime assert (
        size_of[CWebCspDirective]() == 24
    ), "CWebCspDirective size mismatch"
    comptime assert (
        align_of[CWebCspDirective]() == 8
    ), "CWebCspDirective align mismatch"
    comptime assert (
        size_of[CWebSecurityConfig]() == 296
    ), "CWebSecurityConfig size mismatch"
    comptime assert (
        align_of[CWebSecurityConfig]() == 8
    ), "CWebSecurityConfig align mismatch"
    comptime assert (
        size_of[CWebBoundAddr]() == 20
    ), "CWebBoundAddr size mismatch"
    comptime assert (
        align_of[CWebBoundAddr]() == 2
    ), "CWebBoundAddr align mismatch"


# ---------------------------------------------------------------------------
# Thin Origin-Tracked `external_call` Wrappers (immune to LLVM `-O3` DSE)
# ---------------------------------------------------------------------------


def ffi_web_query_demand(
    capacities: CWebCapacities, mut out_demand: CWebDemand
) -> Int32:
    var cap_local = capacities
    return external_call["effect_web_query_demand", Int32](
        Pointer(to=cap_local), Pointer(to=out_demand)
    )


def ffi_web_runtime_create(
    vtable: CWebAllocatorVTable,
    capacities: CWebCapacities,
    budget: CWebSegmentBudget,
    mut out_status: Int32,
) -> c_size_t:
    var vt_local = vtable
    var cap_local = capacities
    var bdg_local = budget
    return external_call["effect_web_runtime_create", c_size_t](
        Pointer(to=vt_local),
        Pointer(to=cap_local),
        Pointer(to=bdg_local),
        Pointer(to=out_status),
    )


def ffi_web_memory_report(
    handle: c_size_t, mut out_report: CWebMemoryReport
) -> Int32:
    return external_call["effect_web_memory_report", Int32](
        handle, Pointer(to=out_report)
    )


def ffi_web_runtime_destroy(handle: c_size_t):
    external_call["effect_web_runtime_destroy", NoneType](handle)


def ffi_web_install_asgi_hook(
    extensions_ptr: c_size_t, config: CWebSecurityConfig
) -> Int32:
    var cfg_local = config
    return external_call["effect_web_install_asgi_hook", Int32](
        extensions_ptr, Pointer(to=cfg_local)
    )


def ffi_web_install_asgi_hook_with_runtime(
    runtime_handle: c_size_t,
    extensions_ptr: c_size_t,
    config: CWebSecurityConfig,
) -> Int32:
    var cfg_local = config
    return external_call["effect_web_install_asgi_hook_with_runtime", Int32](
        runtime_handle, extensions_ptr, Pointer(to=cfg_local)
    )


def ffi_web_csp_prepared_header_bytes(
    directives_ptr: c_size_t,
    directive_count: c_size_t,
    nonce_bytes: c_size_t,
    mut out_bytes: c_size_t,
) -> Int32:
    return external_call["effect_web_csp_prepared_header_bytes", Int32](
        directives_ptr,
        directive_count,
        nonce_bytes,
        Pointer(to=out_bytes),
    )


def ffi_web_ensure_otel_backend(
    runtime_handle: c_size_t, extensions_ptr: c_size_t
) -> Int32:
    return external_call["effect_web_ensure_otel_backend", Int32](
        runtime_handle, extensions_ptr
    )


def ffi_web_diagnostics_process(
    runtime_handle: c_size_t,
    mut out_diag: CWebProcessDiagnostics,
) -> Int32:
    return external_call["effect_web_diagnostics_process", Int32](
        runtime_handle, Pointer(to=out_diag)
    )


def ffi_web_prometheus_start(
    runtime_handle: c_size_t,
    shared_tokio_handle: c_size_t,
    config: CWebPrometheusConfig,
    mut out_bound: CWebBoundAddr,
    mut out_status: Int32,
) -> c_size_t:
    var cfg_local = config
    return external_call["effect_web_prometheus_start", c_size_t](
        runtime_handle,
        shared_tokio_handle,
        Pointer(to=cfg_local),
        Pointer(to=out_bound),
        Pointer(to=out_status),
    )


def ffi_web_prometheus_inc_counter(
    host: c_size_t, name: CWebSlice, help: CWebSlice, delta: UInt64
) -> Int32:
    var n_local = name
    var h_local = help
    return external_call["effect_web_prometheus_inc_counter", Int32](
        host, Pointer(to=n_local), Pointer(to=h_local), delta
    )


def ffi_web_prometheus_set_gauge(
    host: c_size_t, name: CWebSlice, help: CWebSlice, value: Float64
) -> Int32:
    var n_local = name
    var h_local = help
    return external_call["effect_web_prometheus_set_gauge", Int32](
        host, Pointer(to=n_local), Pointer(to=h_local), value
    )


def ffi_web_prometheus_observe_histogram(
    host: c_size_t, name: CWebSlice, help: CWebSlice, value: Float64
) -> Int32:
    var n_local = name
    var h_local = help
    return external_call["effect_web_prometheus_observe_histogram", Int32](
        host, Pointer(to=n_local), Pointer(to=h_local), value
    )


def ffi_web_prometheus_stop(host: c_size_t):
    external_call["effect_web_prometheus_stop", NoneType](host)


def ffi_web_prometheus_destroy(host: c_size_t):
    external_call["effect_web_prometheus_destroy", NoneType](host)


def ffi_web_sql_readiness(
    runtime_handle: c_size_t,
    shared_tokio: c_size_t,
    sql_client_ptr: c_size_t,
    mut out_ready: UInt8,
) -> Int32:
    return external_call["effect_web_sql_readiness", Int32](
        runtime_handle, shared_tokio, sql_client_ptr, Pointer(to=out_ready)
    )


def ffi_web_sql_readiness_kernel(
    runtime_handle: c_size_t,
    shared_tokio: c_size_t,
    sql_kernel_ptr: c_size_t,
    mut out_ready: UInt8,
) -> Int32:
    return external_call["effect_web_sql_readiness_kernel", Int32](
        runtime_handle, shared_tokio, sql_kernel_ptr, Pointer(to=out_ready)
    )


def ffi_web_sql_sync_observation(
    runtime_handle: c_size_t,
    shared_tokio: c_size_t,
    sql_client_ptr: c_size_t,
    mut out_obs: CWebSqlSyncObservation,
) -> Int32:
    return external_call["effect_web_sql_sync_observation", Int32](
        runtime_handle, shared_tokio, sql_client_ptr, Pointer(to=out_obs)
    )
