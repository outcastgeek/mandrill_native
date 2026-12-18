"""C-ABI structs, comptime layout locks, and thin external_call bindings.

Every struct mirrors `mpkgs/asgi/include/asgi_bridge.h` and `mpkgs/asgi/rust/src/abi.rs`
1-for-1. `assert_c_abi_layouts()` enforces matching size/alignment at compile time so
ABI drift between Rust and Mojo cannot compile. All C calls pass scalars and pointers
only (zero by-value struct arguments) for identical ABI lowering across all targets.
"""

from std.collections import Array
from std.ffi import c_size_t, external_call
from std.sys import align_of, size_of
from .config import AsgiHostCapacities, AsgiRustSegmentBudget, AsgiTokioConfig

# Status codes matching `AsgiStatus` in `asgi_bridge.h`
comptime ASGI_OK = Int32(0)
comptime ASGI_PENDING = Int32(1)
comptime ASGI_ERR_INVALID = Int32(2)
comptime ASGI_ERR_MEMORY_NO_SLOT = Int32(3)
comptime ASGI_ERR_MEMORY_TOO_LARGE = Int32(4)
comptime ASGI_ERR_MEMORY_BUDGET = Int32(5)
comptime ASGI_ERR_MEMORY_CLOSED = Int32(6)
comptime ASGI_ERR_MEMORY_BUSY = Int32(7)
comptime ASGI_ERR_DISCONNECTED = Int32(8)
comptime ASGI_ERR_PROTOCOL = Int32(9)
comptime ASGI_ERR_OUTPUT_LIMIT = Int32(10)
comptime ASGI_ERR_CANCELLED = Int32(11)
comptime ASGI_ERR_DEFECT = Int32(12)
comptime ASGI_ERR_CONFIG = Int32(13)
comptime ASGI_DONE_QUICK_REPLY = Int32(14)

# Quick-reply body kinds (1-FFI synchronous HTTP fast path)
comptime ASGI_QUICK_BODY_NONE = UInt8(0)
comptime ASGI_QUICK_BODY_STATIC = UInt8(1)
comptime ASGI_QUICK_BODY_MOJO_OWNED = UInt8(2)
# Authoritative C-ABI array lengths from `mpkgs/asgi/include/asgi_bridge.h`
comptime ASGI_QUICK_MAX_HEADERS = 16
comptime ASGI_BOUND_ADDR_IP_BYTES = 64

# Optional executable-root AWS-LC allocator status codes (`asgi_rust_program_allocator`)
comptime ASGI_AWS_LC_OK = Int32(0)
comptime ASGI_AWS_LC_ERR_INVALID = Int32(2)
comptime ASGI_AWS_LC_ERR_UNSUPPORTED_TARGET = Int32(3)
comptime ASGI_AWS_LC_ERR_INSUFFICIENT_ALIGNMENT = Int32(4)
comptime ASGI_AWS_LC_ERR_MEMORY_BUDGET = Int32(5)
comptime ASGI_AWS_LC_ERR_ALREADY_ATTEMPTED = Int32(6)
comptime ASGI_AWS_LC_ERR_NATIVE_REFUSED = Int32(7)
comptime ASGI_AWS_LC_ERR_NOT_ACTIVATED = Int32(8)
comptime ASGI_AWS_LC_ERR_DEFECT = Int32(12)

# Scope kinds
comptime ASGI_SCOPE_HTTP = UInt8(1)
comptime ASGI_SCOPE_WEBSOCKET = UInt8(2)
comptime ASGI_SCOPE_LIFESPAN = UInt8(3)

# Receive event kinds
comptime ASGI_EVENT_NONE = UInt8(0)
comptime ASGI_EVENT_HTTP_REQUEST = UInt8(1)
comptime ASGI_EVENT_HTTP_DISCONNECT = UInt8(2)
comptime ASGI_EVENT_WS_CONNECT = UInt8(3)
comptime ASGI_EVENT_WS_RECEIVE_BYTES = UInt8(4)
comptime ASGI_EVENT_WS_RECEIVE_TEXT = UInt8(5)
comptime ASGI_EVENT_WS_DISCONNECT = UInt8(6)
comptime ASGI_EVENT_LIFESPAN_STARTUP = UInt8(7)
comptime ASGI_EVENT_LIFESPAN_SHUTDOWN = UInt8(8)

# Lifespan reply kinds
comptime ASGI_LIFESPAN_STARTUP_COMPLETE = UInt8(1)
comptime ASGI_LIFESPAN_STARTUP_FAILED = UInt8(2)
comptime ASGI_LIFESPAN_SHUTDOWN_COMPLETE = UInt8(3)
comptime ASGI_LIFESPAN_SHUTDOWN_FAILED = UInt8(4)

# Phase 0A: HTTP method bitmask bits for CAsgiRouteSpec
comptime ASGI_METHOD_GET = UInt32(1 << 0)
comptime ASGI_METHOD_HEAD = UInt32(1 << 1)
comptime ASGI_METHOD_POST = UInt32(1 << 2)
comptime ASGI_METHOD_PUT = UInt32(1 << 3)
comptime ASGI_METHOD_DELETE = UInt32(1 << 4)
comptime ASGI_METHOD_PATCH = UInt32(1 << 5)
comptime ASGI_METHOD_OPTIONS = UInt32(1 << 6)
comptime ASGI_METHOD_TRACE = UInt32(1 << 7)
comptime ASGI_METHOD_CONNECT = UInt32(1 << 8)
comptime ASGI_METHOD_ALL_STANDARD_MASK = UInt32((1 << 9) - 1)

# Phase 0A: Route segment kinds
comptime ASGI_ROUTE_SEG_LITERAL = UInt8(0)
comptime ASGI_ROUTE_SEG_SEGMENT = UInt8(1)
comptime ASGI_ROUTE_SEG_CAPTURE = UInt8(2)
comptime ASGI_ROUTE_SEG_OPTIONAL_CAPTURE = UInt8(3)
comptime ASGI_ROUTE_SEG_DEFAULT_CAPTURE = UInt8(4)
comptime ASGI_ROUTE_SEG_CATCH_ALL = UInt8(5)

# Phase 0A: Route scalar codecs
comptime ASGI_ROUTE_SCALAR_STRING = UInt8(0)
comptime ASGI_ROUTE_SCALAR_U64 = UInt8(1)
comptime ASGI_ROUTE_SCALAR_I64 = UInt8(2)
comptime ASGI_ROUTE_SCALAR_UUID = UInt8(3)
comptime ASGI_ROUTE_SCALAR_NON_EMPTY = UInt8(4)
comptime ASGI_ROUTE_SCALAR_ASCII_ALNUM = UInt8(5)

# Phase 0A: Text units, field sources, cardinalities, input detail codes
comptime ASGI_TEXT_UNIT_BYTES = UInt8(0)
comptime ASGI_TEXT_UNIT_SCALARS = UInt8(1)

comptime ASGI_FIELD_SOURCE_QUERY = UInt8(0)
comptime ASGI_FIELD_SOURCE_HEADER = UInt8(1)
comptime ASGI_FIELD_SOURCE_COOKIE = UInt8(2)

comptime ASGI_FIELD_REQUIRED = UInt8(0)
comptime ASGI_FIELD_OPTIONAL = UInt8(1)
comptime ASGI_FIELD_MANY = UInt8(2)
comptime ASGI_FIELD_NONEMPTY = UInt8(3)
comptime ASGI_FIELD_FLAG = UInt8(4)

comptime ASGI_INPUT_ERR_NONE = UInt8(0)
comptime ASGI_INPUT_ERR_MISSING = UInt8(1)
comptime ASGI_INPUT_ERR_DUPLICATE = UInt8(2)
comptime ASGI_INPUT_ERR_INVALID = UInt8(3)
comptime ASGI_INPUT_ERR_LIMIT = UInt8(4)
comptime ASGI_INPUT_ERR_BODY_CLAIMED = UInt8(5)
comptime ASGI_INPUT_ERR_FORM_POLICY_CONFLICT = UInt8(6)
comptime ASGI_INPUT_ERR_MULTIPART = UInt8(7)
comptime ASGI_INPUT_ERR_DISCONNECTED = UInt8(8)
comptime ASGI_INPUT_ERR_MEMORY = UInt8(9)
comptime ASGI_INPUT_ERR_CONFIG = UInt8(10)

comptime ASGI_MULTIPART_EVT_NONE = UInt8(0)
comptime ASGI_MULTIPART_EVT_PART_START = UInt8(1)
comptime ASGI_MULTIPART_EVT_CHUNK = UInt8(2)
comptime ASGI_MULTIPART_EVT_PART_END = UInt8(3)
comptime ASGI_MULTIPART_EVT_EOF = UInt8(4)

# Phase 0A: RFC 9110 conditional validator outcomes
comptime ASGI_COND_PROCEED = UInt8(0)
comptime ASGI_COND_NOT_MODIFIED = UInt8(1)
comptime ASGI_COND_PRECONDITION_FAILED = UInt8(2)

# Phase 0A: Cookie SameSite discriminators
comptime ASGI_SAMESITE_UNSET = UInt8(0)
comptime ASGI_SAMESITE_LAX = UInt8(1)
comptime ASGI_SAMESITE_STRICT = UInt8(2)
comptime ASGI_SAMESITE_NONE = UInt8(3)

# C function pointer aliases (pointer-sized, thin C ABI)
comptime CAsgiAllocFn = def(
    c_size_t, c_size_t, c_size_t, Pointer[Int32, MutUnsafeUntrackedOrigin]
) abi(.c) thin -> c_size_t
comptime CAsgiDeallocFn = def(
    c_size_t, c_size_t, c_size_t, c_size_t
) abi(.c) thin -> None
comptime CAsgiDropCtxFn = def(c_size_t) abi(.c) thin -> None
comptime CAsgiWakeFn = def(c_size_t) abi(.c) thin -> None
comptime CAsgiAppStartFn = def(
    c_size_t,
    c_size_t,
    UInt8,
    Pointer[CAsgiScopeHeaderView, ImmUnsafeUntrackedOrigin],
    c_size_t,
    CAsgiWakeFn,
    Pointer[CAsgiQuickReply, MutUnsafeUntrackedOrigin],
    Pointer[c_size_t, MutUnsafeUntrackedOrigin],
) abi(.c) thin -> Int32
comptime CAsgiAppFastSyncFn = def(
    c_size_t,
    c_size_t,
    Pointer[CAsgiScopeHeaderView, ImmUnsafeUntrackedOrigin],
    Pointer[CAsgiQuickReply, MutUnsafeUntrackedOrigin],
) abi(.c) thin -> Int32
comptime CAsgiDriverPollFn = def(c_size_t) abi(.c) thin -> Int32
comptime CAsgiDriverCancelFn = def(c_size_t) abi(.c) thin -> None
comptime CAsgiDriverDestroyFn = def(c_size_t) abi(.c) thin -> None
comptime CAsgiDriverInstallWakerFn = def(
    c_size_t, c_size_t, CAsgiWakeFn
) abi(.c) thin -> None
comptime CAsgiBlockingJobFn = def(c_size_t) abi(.c) thin -> Int32


@fieldwise_init
struct CAsgiSlice(Copyable, ImplicitlyCopyable, Movable):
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
    def from_span(span: Span[UInt8, _]) -> Self:
        if len(span) == 0:
            return Self.empty()
        return Self(c_size_t(Int(span.unsafe_ptr())), c_size_t(len(span)))


@fieldwise_init
struct CAsgiAllocatorVTable(Copyable, ImplicitlyCopyable, Movable):
    var ctx: c_size_t
    var allocate: CAsgiAllocFn
    var deallocate: CAsgiDeallocFn
    var drop_ctx: CAsgiDropCtxFn


@fieldwise_init
struct CAsgiTokioConfig(Copyable, ImplicitlyCopyable, Movable):
    var worker_threads: UInt32
    var max_blocking_threads: UInt32
    var task_admission_limit: UInt32
    var blocking_admission_limit: UInt32
    var prepared_timers: UInt32
    var install_os_signal_cancel: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var diag_entries: UInt32
    var diag_messages: UInt32
    var diag_bytes_per_message: UInt32
    var diag_snapshots: UInt32

    @staticmethod
    def from_config(cfg: AsgiTokioConfig) -> Self:
        return Self(
            cfg.worker_threads,
            cfg.max_blocking_threads,
            cfg.task_admission_limit,
            cfg.blocking_admission_limit,
            cfg.prepared_timers,
            UInt8(1) if cfg.install_os_signal_cancel else UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            cfg.diag_entries,
            cfg.diag_messages,
            cfg.diag_bytes_per_message,
            cfg.diag_snapshots,
        )


@fieldwise_init
struct CAsgiHostCapacities(Copyable, ImplicitlyCopyable, Movable):
    var max_connections: UInt32
    var max_concurrent_requests: UInt32
    var max_queued_requests: UInt32
    var queue_wait_ms: UInt32
    var body_frames_per_request: UInt32
    var max_body_chunk_bytes: UInt32
    var native_byte_buffers: UInt32
    var native_bytes_per_buffer: UInt32
    var max_response_header_fields: UInt32
    var max_response_header_bytes: UInt32
    var max_ws_connections: UInt32
    var ws_max_message_bytes: UInt32
    var ws_read_buffer_bytes: UInt32
    var ws_write_buffer_bytes: UInt32
    var ws_max_write_buffer_bytes: UInt32
    var ws_max_frame_bytes: UInt32
    var max_scope_extensions: UInt32
    var drain_timeout_ms: UInt32
    var http1_header_timeout_ms: UInt32
    var idle_timeout_ms: UInt32
    var protocols: UInt8
    var enable_websockets: UInt8
    var enable_lifespan: UInt8
    var pad: UInt8

    @staticmethod
    def from_config(cap: AsgiHostCapacities) -> Self:
        return Self(
            cap.max_connections,
            cap.max_concurrent_requests,
            cap.max_queued_requests,
            cap.queue_wait_ms,
            cap.body_frames_per_request,
            cap.max_body_chunk_bytes,
            cap.native_byte_buffers,
            cap.native_bytes_per_buffer,
            cap.max_response_header_fields,
            cap.max_response_header_bytes,
            cap.max_ws_connections,
            cap.ws_max_message_bytes,
            cap.ws_read_buffer_bytes,
            cap.ws_write_buffer_bytes,
            cap.ws_max_write_buffer_bytes,
            cap.ws_max_frame_bytes,
            cap.max_scope_extensions,
            cap.drain_timeout_ms,
            cap.http1_header_timeout_ms,
            cap.idle_timeout_ms,
            cap.protocols,
            UInt8(1) if cap.enable_websockets else UInt8(0),
            UInt8(1) if cap.enable_lifespan else UInt8(0),
            UInt8(0),
        )


@fieldwise_init
struct CAsgiComptimeDemandInput(Copyable, ImplicitlyCopyable, Movable):
    """Exact 124-byte C-ABI mirror of `mandrill_comptime::AsgiComptimeDemandInput`."""

    var tokio: CAsgiTokioConfig
    var host: CAsgiHostCapacities

    @staticmethod
    def from_configs(
        tokio_cfg: AsgiTokioConfig, host_caps: AsgiHostCapacities
    ) -> Self:
        return Self(
            CAsgiTokioConfig.from_config(tokio_cfg),
            CAsgiHostCapacities.from_config(host_caps),
        )


@fieldwise_init
struct CAsgiRustDemand(Copyable, ImplicitlyCopyable, Movable):
    var min_total_bytes: c_size_t
    var required_alignment: c_size_t
    var min_host_meta_bytes: c_size_t
    var min_tokio_bytes: c_size_t
    var min_requests_bytes: c_size_t
    var min_bodies_bytes: c_size_t
    var min_websocket_bytes: c_size_t
    var min_bridge_bytes: c_size_t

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
        )


@fieldwise_init
struct CAsgiRustSegmentBudget(Copyable, ImplicitlyCopyable, Movable):
    var total_segment_bytes: c_size_t
    var alignment: c_size_t
    var host_meta_bytes: c_size_t
    var tokio_bytes: c_size_t
    var requests_bytes: c_size_t
    var bodies_bytes: c_size_t
    var websocket_bytes: c_size_t
    var bridge_bytes: c_size_t
    var optional_process_bytes: c_size_t

    @staticmethod
    def from_config(budget: AsgiRustSegmentBudget) -> Self:
        return Self(
            c_size_t(budget.total_segment_bytes),
            c_size_t(budget.alignment),
            c_size_t(budget.host_meta_bytes),
            c_size_t(budget.tokio_bytes),
            c_size_t(budget.requests_bytes),
            c_size_t(budget.bodies_bytes),
            c_size_t(budget.websocket_bytes),
            c_size_t(budget.bridge_bytes),
            c_size_t(budget.optional_process_bytes),
        )


@fieldwise_init
struct CAsgiRegionUsage(Copyable, ImplicitlyCopyable, Movable):
    var capacity_bytes: c_size_t
    var active_bytes: c_size_t
    var peak_bytes: c_size_t
    var refusals: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(c_size_t(0), c_size_t(0), c_size_t(0), c_size_t(0))


@fieldwise_init
struct CAsgiRustMemoryReport(Copyable, ImplicitlyCopyable, Movable):
    var committed_bytes: c_size_t
    var root_control_bytes: c_size_t
    var partition_storage_bytes: c_size_t
    var host_meta: CAsgiRegionUsage
    var tokio: CAsgiRegionUsage
    var requests: CAsgiRegionUsage
    var bodies: CAsgiRegionUsage
    var websocket: CAsgiRegionUsage
    var bridge: CAsgiRegionUsage
    var process: CAsgiRegionUsage

    @staticmethod
    def zeroed() -> Self:
        return Self(
            c_size_t(0),
            c_size_t(0),
            c_size_t(0),
            CAsgiRegionUsage.zeroed(),
            CAsgiRegionUsage.zeroed(),
            CAsgiRegionUsage.zeroed(),
            CAsgiRegionUsage.zeroed(),
            CAsgiRegionUsage.zeroed(),
            CAsgiRegionUsage.zeroed(),
            CAsgiRegionUsage.zeroed(),
        )


@fieldwise_init
struct CAsgiMojoOwnedBytes(Copyable, ImplicitlyCopyable, Movable):
    var data: c_size_t
    var len: c_size_t
    var owner_ctx: c_size_t
    var release_fn: CAsgiDropCtxFn


@fieldwise_init
struct CAsgiForeignBytes(Copyable, ImplicitlyCopyable, Movable):
    var data: c_size_t
    var len: c_size_t
    var lease_handle: c_size_t

    @staticmethod
    def empty() -> Self:
        return Self(c_size_t(0), c_size_t(0), c_size_t(0))


@fieldwise_init
struct CAsgiHeaderPair(Copyable, ImplicitlyCopyable, Movable):
    var name: CAsgiSlice
    var value: CAsgiSlice

    @staticmethod
    def empty() -> Self:
        return Self(CAsgiSlice.empty(), CAsgiSlice.empty())


@fieldwise_init
struct CAsgiExtensionEntry(Copyable, ImplicitlyCopyable, Movable):
    var extension_id: UInt64
    var data: CAsgiSlice
    var opaque_handle: c_size_t

    @staticmethod
    def empty() -> Self:
        return Self(UInt64(0), CAsgiSlice.empty(), c_size_t(0))


def _noop_drop_ctx(ctx: c_size_t) abi(.c):
    pass


@fieldwise_init
struct CAsgiQuickReply(Copyable, Movable):
    var status: UInt16
    var body_kind: UInt8
    var header_count: UInt8
    var pad: UInt32
    var headers: Array[CAsgiHeaderPair, ASGI_QUICK_MAX_HEADERS]
    var static_body: CAsgiSlice
    var owned_body: CAsgiMojoOwnedBytes

    @staticmethod
    def empty() -> Self:
        return Self(
            UInt16(200),
            ASGI_QUICK_BODY_NONE,
            UInt8(0),
            UInt32(0),
            Array[CAsgiHeaderPair, ASGI_QUICK_MAX_HEADERS](
                fill=CAsgiHeaderPair.empty()
            ),
            CAsgiSlice.empty(),
            CAsgiMojoOwnedBytes(
                c_size_t(0), c_size_t(0), c_size_t(0), _noop_drop_ctx
            ),
        )


def fast_sync_fn_to_addr(fn_ptr: CAsgiAppFastSyncFn) -> c_size_t:
    """Convert a thin C-ABI `CAsgiAppFastSyncFn` pointer to its nullable `c_size_t` slot address.
    """
    var tmp = fn_ptr
    return Pointer(to=tmp).unsafe_bitcast[c_size_t]()[]


@fieldwise_init
struct CAsgiAppVTable(Copyable, ImplicitlyCopyable, Movable):
    var app_ctx: c_size_t
    var start: CAsgiAppStartFn
    var poll: CAsgiDriverPollFn
    var cancel: CAsgiDriverCancelFn
    var destroy: CAsgiDriverDestroyFn
    var fast_sync: c_size_t


@fieldwise_init
struct CAsgiBoundAddr(Copyable, Movable):
    var ip_bytes: Array[UInt8, ASGI_BOUND_ADDR_IP_BYTES]
    var ip_len: c_size_t
    var port: UInt16
    var pad0: UInt16
    var pad1: UInt16
    var pad2: UInt16

    @staticmethod
    def zeroed() -> Self:
        return Self(
            Array[UInt8, ASGI_BOUND_ADDR_IP_BYTES](fill=UInt8(0)),
            c_size_t(0),
            UInt16(0),
            UInt16(0),
            UInt16(0),
            UInt16(0),
        )


@fieldwise_init
struct CAsgiScopeHeaderView(Copyable, ImplicitlyCopyable, Movable):
    var kind: UInt8
    var http_version_code: UInt8
    var is_tls: UInt8
    var pad: UInt8
    var client_port: UInt16
    var server_port: UInt16
    var method: CAsgiSlice
    var scheme: CAsgiSlice
    var path: CAsgiSlice
    var raw_path: CAsgiSlice
    var root_path: CAsgiSlice
    var query_string: CAsgiSlice
    var client_host: CAsgiSlice
    var server_host: CAsgiSlice
    var header_count: c_size_t
    var extension_count: c_size_t

    @staticmethod
    def zeroed() -> Self:
        return Self(
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt16(0),
            UInt16(0),
            CAsgiSlice.empty(),
            CAsgiSlice.empty(),
            CAsgiSlice.empty(),
            CAsgiSlice.empty(),
            CAsgiSlice.empty(),
            CAsgiSlice.empty(),
            CAsgiSlice.empty(),
            CAsgiSlice.empty(),
            c_size_t(0),
            c_size_t(0),
        )


@fieldwise_init
struct CAsgiReceiveEvent(Copyable, ImplicitlyCopyable, Movable):
    var kind: UInt8
    var more_body: UInt8
    var close_code: UInt16
    var pad: UInt32
    var payload: CAsgiForeignBytes

    @staticmethod
    def empty() -> Self:
        return Self(
            ASGI_EVENT_NONE,
            UInt8(0),
            UInt16(0),
            UInt32(0),
            CAsgiForeignBytes.empty(),
        )


@fieldwise_init
struct CAsgiProgramAllocatorUsage(Copyable, ImplicitlyCopyable, Movable):
    """Exact C-ABI mirror of `AsgiProgramAllocatorUsage` (`asgi_bridge.h` §11).
    """

    var allocation_calls: c_size_t
    var refused_calls: c_size_t
    var deallocation_calls: c_size_t
    var live_payload_bytes: c_size_t
    var high_water_payload_bytes: c_size_t
    var bootstrap_reserved_bytes: c_size_t
    var process_reserved_bytes: c_size_t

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
        )


@fieldwise_init
struct CSqlAwsLcAllocatorUsage(Copyable, ImplicitlyCopyable, Movable):
    """Exact C-ABI mirror of `SqlAwsLcAllocatorUsage` (`rust_program_allocator`).
    """

    var allocation_calls: c_size_t
    var refused_calls: c_size_t
    var deallocation_calls: c_size_t
    var live_payload_bytes: c_size_t
    var high_water_payload_bytes: c_size_t
    var bootstrap_reserved_bytes: c_size_t
    var process_reserved_bytes: c_size_t
    var native_aws_lc_allocation_calls: c_size_t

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
        )


# ---------------------------------------------------------------------------
# Phase 0A C-ABI structs mirroring `mpkgs/asgi/rust/src/abi.rs` 1-for-1
# ---------------------------------------------------------------------------


@fieldwise_init
struct CAsgiRouteSegment(Copyable, ImplicitlyCopyable, Movable):
    var kind: UInt8
    var scalar_kind: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var pad5: UInt8
    var text: CAsgiSlice
    var pattern: CAsgiSlice
    var default_val: CAsgiSlice

    @staticmethod
    def empty() -> Self:
        return Self(
            ASGI_ROUTE_SEG_LITERAL,
            ASGI_ROUTE_SCALAR_STRING,
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            CAsgiSlice.empty(),
            CAsgiSlice.empty(),
            CAsgiSlice.empty(),
        )


@fieldwise_init
struct CAsgiRouteSpec(Copyable, ImplicitlyCopyable, Movable):
    var route_id: UInt32
    var method_mask: UInt32
    var segments: c_size_t
    var segment_count: c_size_t
    var custom_methods: c_size_t
    var custom_method_count: c_size_t
    var name: CAsgiSlice
    var authorization: CAsgiSlice
    var allow_anonymous: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var pad5: UInt8
    var pad6: UInt8


@fieldwise_init
struct CAsgiParamPair(Copyable, ImplicitlyCopyable, Movable):
    var name: CAsgiSlice
    var value: CAsgiSlice

    @staticmethod
    def empty() -> Self:
        return Self(CAsgiSlice.empty(), CAsgiSlice.empty())


@fieldwise_init
struct CAsgiFormPolicy(Copyable, ImplicitlyCopyable, Movable):
    var max_body_bytes: c_size_t
    var max_fields: c_size_t
    var max_values_per_field: c_size_t
    var max_value_len: c_size_t
    var text_unit: UInt8
    var reject_raw_semicolons: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var pad5: UInt8


@fieldwise_init
struct CAsgiMultipartPolicy(Copyable, ImplicitlyCopyable, Movable):
    var max_body_bytes: c_size_t
    var max_part_bytes: c_size_t
    var max_header_bytes: c_size_t
    var max_headers: c_size_t
    var max_parts: c_size_t
    var max_field_bytes: c_size_t
    var memory_bytes: c_size_t


@fieldwise_init
struct CAsgiAccountedMultipartPolicy(Copyable, ImplicitlyCopyable, Movable):
    var multipart: CAsgiMultipartPolicy
    var max_fields: c_size_t
    var max_values_per_field: c_size_t
    var max_value_bytes: c_size_t
    var file_memory_bytes: c_size_t


@fieldwise_init
struct CAsgiMultipartPartInfo(Copyable, ImplicitlyCopyable, Movable):
    var has_name: UInt8
    var has_file_name: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var pad5: UInt8
    var name: CAsgiSlice
    var file_name: CAsgiSlice

    @staticmethod
    def empty() -> Self:
        return Self(
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            CAsgiSlice.empty(),
            CAsgiSlice.empty(),
        )


@fieldwise_init
struct CAsgiValidators(Copyable, ImplicitlyCopyable, Movable):
    var exists: UInt8
    var has_etag: UInt8
    var has_last_modified: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var etag: CAsgiSlice
    var last_modified_unix_secs: Int64


@fieldwise_init
struct CAsgiMediaOffer(Copyable, ImplicitlyCopyable, Movable):
    var media: CAsgiSlice
    var language: CAsgiSlice

    @staticmethod
    def empty() -> Self:
        return Self(CAsgiSlice.empty(), CAsgiSlice.empty())


@fieldwise_init
struct CAsgiCookieSpec(Copyable, ImplicitlyCopyable, Movable):
    var name: CAsgiSlice
    var value: CAsgiSlice
    var path: CAsgiSlice
    var domain: CAsgiSlice
    var max_age_secs: Int64
    var expires_unix_secs: Int64
    var has_max_age: UInt8
    var has_expires: UInt8
    var secure: UInt8
    var http_only: UInt8
    var partitioned: UInt8
    var same_site: UInt8
    var is_deletion: UInt8
    var pad: UInt8


@fieldwise_init
struct CAsgiProblemSpec(Copyable, ImplicitlyCopyable, Movable):
    var status: UInt16
    var has_detail: UInt8
    var has_instance: UInt8
    var pad: UInt32
    var type_uri: CAsgiSlice
    var title: CAsgiSlice
    var detail: CAsgiSlice
    var instance: CAsgiSlice


@fieldwise_init
struct CAsgiValidationErrorEntry(Copyable, ImplicitlyCopyable, Movable):
    var field: CAsgiSlice
    var message: CAsgiSlice

    @staticmethod
    def empty() -> Self:
        return Self(CAsgiSlice.empty(), CAsgiSlice.empty())


@fieldwise_init
struct CAsgiValidationProblemSpec(Copyable, ImplicitlyCopyable, Movable):
    var status: UInt16
    var pad0: UInt16
    var pad1: UInt16
    var pad2: UInt16
    var title: CAsgiSlice
    var entries: c_size_t
    var entry_count: c_size_t


@fieldwise_init
struct CAsgiSsePolicy(Copyable, ImplicitlyCopyable, Movable):
    var frame_bytes: c_size_t
    var cursor_bytes: c_size_t


@fieldwise_init
struct CAsgiSseRecord(Copyable, ImplicitlyCopyable, Movable):
    var has_event: UInt8
    var has_id: UInt8
    var has_retry: UInt8
    var pad0: UInt8
    var pad1: UInt8
    var pad2: UInt8
    var pad3: UInt8
    var pad4: UInt8
    var retry_ms: UInt64
    var event: CAsgiSlice
    var id: CAsgiSlice
    var data: CAsgiSlice


@fieldwise_init
struct CAsgiFileRangeSpec(Copyable, ImplicitlyCopyable, Movable):
    var path: CAsgiSlice
    var content_type: CAsgiSlice
    var headers: c_size_t
    var header_count: c_size_t
    var validators: c_size_t


def assert_c_abi_layouts():
    """Compile-time C-ABI layout lock paired verbatim with `mpkgs/asgi/rust/src/abi.rs`.
    """
    comptime PTR = size_of[c_size_t]()
    comptime assert size_of[CAsgiSlice]() == 2 * PTR, "CAsgiSlice size drift"
    comptime assert (
        align_of[CAsgiSlice]() == align_of[c_size_t]()
    ), "CAsgiSlice align drift"
    comptime assert (
        size_of[CAsgiAllocatorVTable]() == 4 * PTR
    ), "CAsgiAllocatorVTable size drift"
    comptime assert (
        size_of[CAsgiTokioConfig]() == 40
    ), "CAsgiTokioConfig size drift"
    comptime assert (
        align_of[CAsgiTokioConfig]() == 4
    ), "CAsgiTokioConfig align drift"
    comptime assert (
        size_of[CAsgiHostCapacities]() == 84
    ), "CAsgiHostCapacities size drift"
    comptime assert (
        align_of[CAsgiHostCapacities]() == 4
    ), "CAsgiHostCapacities align drift"
    comptime assert (
        size_of[CAsgiComptimeDemandInput]() == 124
    ), "CAsgiComptimeDemandInput size drift"
    comptime assert (
        align_of[CAsgiComptimeDemandInput]() == 4
    ), "CAsgiComptimeDemandInput align drift"
    comptime assert (
        size_of[CAsgiRustDemand]() == 8 * PTR
    ), "CAsgiRustDemand size drift"
    comptime assert (
        size_of[CAsgiRustSegmentBudget]() == 9 * PTR
    ), "CAsgiRustSegmentBudget size drift"
    comptime assert (
        size_of[CAsgiRegionUsage]() == 4 * PTR
    ), "CAsgiRegionUsage size drift"
    comptime assert (
        size_of[CAsgiRustMemoryReport]() == 31 * PTR
    ), "CAsgiRustMemoryReport size drift"
    comptime assert (
        size_of[CAsgiMojoOwnedBytes]() == 4 * PTR
    ), "CAsgiMojoOwnedBytes size drift"
    comptime assert (
        size_of[CAsgiForeignBytes]() == 3 * PTR
    ), "CAsgiForeignBytes size drift"
    comptime assert (
        size_of[CAsgiHeaderPair]() == 4 * PTR
    ), "CAsgiHeaderPair size drift"
    comptime assert (
        size_of[CAsgiExtensionEntry]() == size_of[UInt64]() + 3 * PTR
    ), "CAsgiExtensionEntry size drift"
    comptime assert (
        size_of[CAsgiQuickReply]() == 8 + (6 + 4 * ASGI_QUICK_MAX_HEADERS) * PTR
    ), "CAsgiQuickReply size drift"
    comptime assert (
        align_of[CAsgiQuickReply]() == align_of[c_size_t]()
    ), "CAsgiQuickReply align drift"
    comptime assert (
        size_of[CAsgiAppVTable]() == 6 * PTR
    ), "CAsgiAppVTable size drift"
    comptime assert (
        size_of[CAsgiBoundAddr]() == ASGI_BOUND_ADDR_IP_BYTES + PTR + 8
    ), "CAsgiBoundAddr size drift"
    comptime assert (
        size_of[CAsgiScopeHeaderView]() == 8 + 18 * PTR
    ), "CAsgiScopeHeaderView size drift"
    comptime assert (
        size_of[CAsgiReceiveEvent]() == 8 + 3 * PTR
    ), "CAsgiReceiveEvent size drift"
    comptime assert (
        size_of[CAsgiProgramAllocatorUsage]() == 7 * PTR
    ), "CAsgiProgramAllocatorUsage size drift"
    comptime assert (
        align_of[CAsgiProgramAllocatorUsage]() == align_of[c_size_t]()
    ), "CAsgiProgramAllocatorUsage align drift"
    comptime assert (
        size_of[CSqlAwsLcAllocatorUsage]() == 8 * PTR
    ), "CSqlAwsLcAllocatorUsage size drift"
    comptime assert (
        align_of[CSqlAwsLcAllocatorUsage]() == align_of[c_size_t]()
    ), "CSqlAwsLcAllocatorUsage align drift"
    comptime assert (
        size_of[CAsgiRouteSegment]() == 8 + 6 * PTR
    ), "CAsgiRouteSegment size drift"
    comptime assert (
        align_of[CAsgiRouteSegment]() == align_of[c_size_t]()
    ), "CAsgiRouteSegment align drift"
    comptime assert (
        size_of[CAsgiRouteSpec]() == 16 + 8 * PTR
    ), "CAsgiRouteSpec size drift"
    comptime assert (
        align_of[CAsgiRouteSpec]() == align_of[c_size_t]()
    ), "CAsgiRouteSpec align drift"
    comptime assert (
        size_of[CAsgiParamPair]() == 4 * PTR
    ), "CAsgiParamPair size drift"
    comptime assert (
        size_of[CAsgiFormPolicy]() == 8 + 4 * PTR
    ), "CAsgiFormPolicy size drift"
    comptime assert (
        size_of[CAsgiMultipartPolicy]() == 7 * PTR
    ), "CAsgiMultipartPolicy size drift"
    comptime assert (
        size_of[CAsgiAccountedMultipartPolicy]() == 11 * PTR
    ), "CAsgiAccountedMultipartPolicy size drift"
    comptime assert (
        size_of[CAsgiMultipartPartInfo]() == 8 + 4 * PTR
    ), "CAsgiMultipartPartInfo size drift"
    comptime assert (
        size_of[CAsgiValidators]() == 16 + 2 * PTR
    ), "CAsgiValidators size drift"
    comptime assert (
        size_of[CAsgiMediaOffer]() == 4 * PTR
    ), "CAsgiMediaOffer size drift"
    comptime assert (
        size_of[CAsgiCookieSpec]() == 24 + 8 * PTR
    ), "CAsgiCookieSpec size drift"
    comptime assert (
        size_of[CAsgiProblemSpec]() == 8 + 8 * PTR
    ), "CAsgiProblemSpec size drift"
    comptime assert (
        size_of[CAsgiValidationErrorEntry]() == 4 * PTR
    ), "CAsgiValidationErrorEntry size drift"
    comptime assert (
        size_of[CAsgiValidationProblemSpec]() == 8 + 4 * PTR
    ), "CAsgiValidationProblemSpec size drift"
    comptime assert (
        size_of[CAsgiSsePolicy]() == 2 * PTR
    ), "CAsgiSsePolicy size drift"
    comptime assert (
        size_of[CAsgiSseRecord]() == 16 + 6 * PTR
    ), "CAsgiSseRecord size drift"
    comptime assert (
        size_of[CAsgiFileRangeSpec]() == 7 * PTR
    ), "CAsgiFileRangeSpec size drift"


# ---------------------------------------------------------------------------
# Thin external_call wrappers (pointer & scalar parameters only)
# ---------------------------------------------------------------------------


def ffi_rust_demand(
    tokio_cfg: CAsgiTokioConfig,
    cap: CAsgiHostCapacities,
    mut out_demand: CAsgiRustDemand,
) -> Int32:
    assert_c_abi_layouts()
    var tc = tokio_cfg
    var hc = cap
    return external_call["asgi_rust_demand", Int32](
        Pointer(to=tc),
        Pointer(to=hc),
        Pointer(to=out_demand),
    )


def ffi_tokio_runtime_create(
    vtable: CAsgiAllocatorVTable,
    budget: CAsgiRustSegmentBudget,
    tokio_cfg: CAsgiTokioConfig,
    mut out_status: Int32,
) -> c_size_t:
    assert_c_abi_layouts()
    var vt = vtable
    var bg = budget
    var tc = tokio_cfg
    return external_call["asgi_tokio_runtime_create", c_size_t](
        Pointer(to=vt),
        Pointer(to=bg),
        Pointer(to=tc),
        Pointer(to=out_status),
    )


@inline(.always)
def ffi_tokio_runtime_memory_report(
    rt: c_size_t, mut out_report: CAsgiRustMemoryReport
) -> Int32:
    return external_call["asgi_tokio_runtime_memory_report", Int32](
        rt, Pointer(to=out_report)
    )


@inline(.always)
def ffi_tokio_runtime_request_cancel(rt: c_size_t):
    external_call["asgi_tokio_runtime_request_cancel", NoneType](rt)


@inline(.always)
def ffi_tokio_runtime_is_cancelled(rt: c_size_t) -> Bool:
    return external_call["asgi_tokio_runtime_is_cancelled", Int32](rt) != 0


def ffi_tokio_runtime_destroy(rt: c_size_t):
    external_call["asgi_tokio_runtime_destroy", NoneType](rt)


def ffi_run_mojo_effect_blocking(
    rt: c_size_t,
    mojo_driver: c_size_t,
    poll_fn: CAsgiDriverPollFn,
    cancel_fn: CAsgiDriverCancelFn,
    destroy_fn: CAsgiDriverDestroyFn,
    install_waker_fn: CAsgiDriverInstallWakerFn,
) -> Int32:
    return external_call["asgi_run_mojo_effect_blocking", Int32](
        rt,
        mojo_driver,
        poll_fn,
        cancel_fn,
        destroy_fn,
        install_waker_fn,
    )


@inline(.always)
def ffi_tokio_sleep_start(
    rt: c_size_t,
    duration_ms: UInt64,
    mojo_wake_ctx: c_size_t,
    mojo_wake_fn: CAsgiWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["asgi_tokio_sleep_start", c_size_t](
        rt,
        duration_ms,
        mojo_wake_ctx,
        mojo_wake_fn,
        Pointer(to=out_status),
    )


@inline(.always)
def ffi_tokio_sleep_poll(timer: c_size_t) -> Int32:
    return external_call["asgi_tokio_sleep_poll", Int32](timer)


@inline(.always)
def ffi_tokio_sleep_cancel(timer: c_size_t):
    external_call["asgi_tokio_sleep_cancel", NoneType](timer)


@inline(.always)
def ffi_tokio_sleep_destroy(timer: c_size_t):
    external_call["asgi_tokio_sleep_destroy", NoneType](timer)


@inline(.always)
def ffi_tokio_blocking_start(
    rt: c_size_t,
    job_ctx: c_size_t,
    job_fn: CAsgiBlockingJobFn,
    mojo_wake_ctx: c_size_t,
    mojo_wake_fn: CAsgiWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    return external_call["asgi_tokio_blocking_start", c_size_t](
        rt,
        job_ctx,
        job_fn,
        mojo_wake_ctx,
        mojo_wake_fn,
        Pointer(to=out_status),
    )


@inline(.always)
def ffi_tokio_blocking_poll(job: c_size_t, mut out_job_result: Int32) -> Int32:
    return external_call["asgi_tokio_blocking_poll", Int32](
        job, Pointer(to=out_job_result)
    )


@inline(.always)
def ffi_tokio_blocking_destroy(job: c_size_t):
    external_call["asgi_tokio_blocking_destroy", NoneType](job)


def ffi_extensions_new() -> c_size_t:
    return external_call["asgi_extensions_new", c_size_t]()


def ffi_extensions_add_demo_tag(
    ext_list: c_size_t,
    extension_id: UInt64,
    header_name: CAsgiSlice,
    static_tag: CAsgiSlice,
):
    var hn = header_name
    var st = static_tag
    external_call["asgi_extensions_add_demo_tag", NoneType](
        ext_list, extension_id, Pointer(to=hn), Pointer(to=st)
    )


def ffi_extensions_destroy(ext_list: c_size_t):
    external_call["asgi_extensions_destroy", NoneType](ext_list)


def ffi_tokio_runtime_shared_handle(rt: c_size_t) -> c_size_t:
    return external_call["asgi_tokio_runtime_shared_handle", c_size_t](rt)


def ffi_extensions_enable_endpoint_byte_pools(
    ext_list: c_size_t,
    encoded_buffers: c_size_t,
    encoded_bytes: c_size_t,
    decoded_buffers: c_size_t,
    decoded_bytes: c_size_t,
    output_buffers: c_size_t,
    output_bytes: c_size_t,
    response_header_buffers: c_size_t,
    response_header_bytes: c_size_t,
):
    external_call["asgi_extensions_enable_endpoint_byte_pools", NoneType](
        ext_list,
        encoded_buffers,
        encoded_bytes,
        decoded_buffers,
        decoded_bytes,
        output_buffers,
        output_bytes,
        response_header_buffers,
        response_header_bytes,
    )


def ffi_host_start(
    rt: c_size_t,
    capacities: CAsgiHostCapacities,
    app: CAsgiAppVTable,
    bind_addr: CAsgiSlice,
    root_path: CAsgiSlice,
    extensions: c_size_t,
    mojo_wake_ctx: c_size_t,
    mojo_wake_fn: CAsgiWakeFn,
    mut out_status: Int32,
) -> c_size_t:
    var hc = capacities
    var vt = app
    var ba = bind_addr
    var rp = root_path
    return external_call["asgi_host_start", c_size_t](
        rt,
        Pointer(to=hc),
        Pointer(to=vt),
        Pointer(to=ba),
        Pointer(to=rp),
        extensions,
        mojo_wake_ctx,
        mojo_wake_fn,
        Pointer(to=out_status),
    )


def ffi_host_poll_ready(host: c_size_t, mut out_addr: CAsgiBoundAddr) -> Int32:
    return external_call["asgi_host_poll_ready", Int32](
        host, Pointer(to=out_addr)
    )


def ffi_host_request_shutdown(host: c_size_t):
    external_call["asgi_host_request_shutdown", NoneType](host)


def ffi_host_poll_shutdown(
    host: c_size_t, mojo_wake_ctx: c_size_t, mojo_wake_fn: CAsgiWakeFn
) -> Int32:
    return external_call["asgi_host_poll_shutdown", Int32](
        host, mojo_wake_ctx, mojo_wake_fn
    )


def ffi_host_destroy(host: c_size_t):
    external_call["asgi_host_destroy", NoneType](host)


@inline(.always)
def ffi_invocation_scope_info(
    inv: c_size_t, mut out_info: CAsgiScopeHeaderView
) -> Int32:
    return external_call["asgi_invocation_scope_info", Int32](
        inv, Pointer(to=out_info)
    )


@inline(.always)
def ffi_invocation_header_at(
    inv: c_size_t, idx: c_size_t, mut out_pair: CAsgiHeaderPair
) -> Int32:
    return external_call["asgi_invocation_header_at", Int32](
        inv, idx, Pointer(to=out_pair)
    )


@inline(.always)
def ffi_invocation_extension_find(
    inv: c_size_t, extension_id: UInt64, mut out_entry: CAsgiExtensionEntry
) -> Int32:
    return external_call["asgi_invocation_extension_find", Int32](
        inv, extension_id, Pointer(to=out_entry)
    )


@inline(.always)
def ffi_invocation_is_committed(inv: c_size_t) -> Bool:
    return external_call["asgi_invocation_is_committed", Int32](inv) != 0


@inline(.always)
def ffi_bridge_try_receive(
    inv: c_size_t, mut out_event: CAsgiReceiveEvent
) -> Int32:
    return external_call["asgi_bridge_try_receive", Int32](
        inv, Pointer(to=out_event)
    )


@inline(.always)
def ffi_bridge_send_http_start(
    inv: c_size_t,
    status: UInt16,
    headers_ptr: c_size_t,
    header_count: c_size_t,
    has_trailers: Bool,
) -> Int32:
    return external_call["asgi_bridge_send_http_start", Int32](
        inv,
        status,
        headers_ptr,
        header_count,
        UInt8(1) if has_trailers else UInt8(0),
    )


@inline(.always)
def ffi_bridge_send_http_body_owned(
    inv: c_size_t, bytes: CAsgiMojoOwnedBytes, more_body: Bool
) -> Int32:
    var b = bytes
    return external_call["asgi_bridge_send_http_body_owned", Int32](
        inv, Pointer(to=b), UInt8(1) if more_body else UInt8(0)
    )


@inline(.always)
def ffi_bridge_send_http_body_static(
    inv: c_size_t, static_bytes: CAsgiSlice, more_body: Bool
) -> Int32:
    var sb = static_bytes
    return external_call["asgi_bridge_send_http_body_static", Int32](
        inv, Pointer(to=sb), UInt8(1) if more_body else UInt8(0)
    )


@inline(.always)
def ffi_bridge_send_http_body_foreign(
    inv: c_size_t, foreign_bytes: CAsgiForeignBytes, more_body: Bool
) -> Int32:
    var fb = foreign_bytes
    return external_call["asgi_bridge_send_http_body_foreign", Int32](
        inv, Pointer(to=fb), UInt8(1) if more_body else UInt8(0)
    )


@inline(.always)
def ffi_bridge_send_http_trailers(
    inv: c_size_t,
    headers_ptr: c_size_t,
    header_count: c_size_t,
    more_trailers: Bool,
) -> Int32:
    return external_call["asgi_bridge_send_http_trailers", Int32](
        inv,
        headers_ptr,
        header_count,
        UInt8(1) if more_trailers else UInt8(0),
    )


@inline(.always)
def ffi_bridge_send_http_complete_owned(
    inv: c_size_t,
    status: UInt16,
    headers_ptr: c_size_t,
    header_count: c_size_t,
    bytes: CAsgiMojoOwnedBytes,
) -> Int32:
    var b = bytes
    return external_call["asgi_bridge_send_http_complete_owned", Int32](
        inv, status, headers_ptr, header_count, Pointer(to=b)
    )


@inline(.always)
def ffi_bridge_send_http_complete_static(
    inv: c_size_t,
    status: UInt16,
    headers_ptr: c_size_t,
    header_count: c_size_t,
    static_bytes: CAsgiSlice,
) -> Int32:
    var sb = static_bytes
    return external_call["asgi_bridge_send_http_complete_static", Int32](
        inv, status, headers_ptr, header_count, Pointer(to=sb)
    )


@inline(.always)
def ffi_bridge_send_ws_accept(
    inv: c_size_t,
    subprotocol: CAsgiSlice,
    headers_ptr: c_size_t,
    header_count: c_size_t,
) -> Int32:
    var sub = subprotocol
    return external_call["asgi_bridge_send_ws_accept", Int32](
        inv, Pointer(to=sub), headers_ptr, header_count
    )


@inline(.always)
def ffi_bridge_send_ws_frame_owned(
    inv: c_size_t, is_text: Bool, bytes: CAsgiMojoOwnedBytes
) -> Int32:
    var b = bytes
    return external_call["asgi_bridge_send_ws_frame_owned", Int32](
        inv, UInt8(1) if is_text else UInt8(0), Pointer(to=b)
    )


@inline(.always)
def ffi_bridge_send_ws_frame_static(
    inv: c_size_t, is_text: Bool, static_bytes: CAsgiSlice
) -> Int32:
    var sb = static_bytes
    return external_call["asgi_bridge_send_ws_frame_static", Int32](
        inv, UInt8(1) if is_text else UInt8(0), Pointer(to=sb)
    )


@inline(.always)
def ffi_bridge_send_ws_frame_foreign(
    inv: c_size_t, is_text: Bool, foreign_bytes: CAsgiForeignBytes
) -> Int32:
    var fb = foreign_bytes
    return external_call["asgi_bridge_send_ws_frame_foreign", Int32](
        inv, UInt8(1) if is_text else UInt8(0), Pointer(to=fb)
    )


@inline(.always)
def ffi_bridge_send_ws_close(
    inv: c_size_t, code: UInt16, reason: CAsgiSlice
) -> Int32:
    var r = reason
    return external_call["asgi_bridge_send_ws_close", Int32](
        inv, code, Pointer(to=r)
    )


@inline(.always)
def ffi_bridge_send_lifespan(
    inv: c_size_t, event_kind: UInt8, message: CAsgiSlice
) -> Int32:
    var m = message
    return external_call["asgi_bridge_send_lifespan", Int32](
        inv, event_kind, Pointer(to=m)
    )


@inline(.always)
def ffi_foreign_bytes_release(lease_handle: c_size_t):
    external_call["asgi_foreign_bytes_release", NoneType](lease_handle)


# ---------------------------------------------------------------------------
# Section 11: Optional executable-root ProgramAllocator + AWS-LC FFI bindings
# NEVER invoked by library code; only final consumer executables that link
# `libasgi_rust_program_allocator.a` call these entrypoints.
# ---------------------------------------------------------------------------


def ffi_activate_rust_global_allocator(
    vtable: CAsgiAllocatorVTable,
    total_bytes: c_size_t,
    alignment: c_size_t,
) -> Int32:
    assert_c_abi_layouts()
    var vt = vtable
    return external_call["asgi_activate_rust_global_allocator", Int32](
        Pointer(to=vt), total_bytes, alignment
    )


def ffi_rust_global_allocator_usage(
    mut out_usage: CAsgiProgramAllocatorUsage,
) -> Int32:
    assert_c_abi_layouts()
    return external_call["asgi_rust_global_allocator_usage", Int32](
        Pointer(to=out_usage)
    )


def ffi_install_aws_lc_on_active_allocator() -> Int32:
    assert_c_abi_layouts()
    return external_call["asgi_install_aws_lc_on_active_allocator", Int32]()


def ffi_sql_aws_lc_allocator_usage(
    mut out_usage: CSqlAwsLcAllocatorUsage,
) -> Int32:
    assert_c_abi_layouts()
    return external_call["effect_sql_aws_lc_allocator_usage", Int32](
        Pointer(to=out_usage)
    )


# ---------------------------------------------------------------------------
# Phase 0A FFI wrappers: Routing, Form/Field/Multipart, HTTP Extras
# ---------------------------------------------------------------------------


def ffi_route_table_new(enable_asgi_fallback: Bool) -> c_size_t:
    assert_c_abi_layouts()
    return external_call["asgi_route_table_new", c_size_t](
        UInt8(1) if enable_asgi_fallback else UInt8(0)
    )


def ffi_route_table_add(table: c_size_t, spec: CAsgiRouteSpec) -> Int32:
    assert_c_abi_layouts()
    var sp = spec
    return external_call["asgi_route_table_add", Int32](table, Pointer(to=sp))


def ffi_route_table_count(table: c_size_t) -> c_size_t:
    return external_call["asgi_route_table_count", c_size_t](table)


def ffi_route_table_destroy(table: c_size_t):
    external_call["asgi_route_table_destroy", NoneType](table)


def ffi_extensions_set_route_table(
    ext_list: c_size_t, table: c_size_t
) -> Int32:
    return external_call["asgi_extensions_set_route_table", Int32](
        ext_list, table
    )


def ffi_route_build_path(
    table: c_size_t,
    route_id: UInt32,
    params_ptr: c_size_t,
    params_len: c_size_t,
    out_ptr: c_size_t,
    out_cap: c_size_t,
    mut out_len: c_size_t,
) -> Int32:
    return external_call["asgi_route_build_path", Int32](
        table,
        route_id,
        params_ptr,
        params_len,
        out_ptr,
        out_cap,
        Pointer(to=out_len),
    )


def ffi_invocation_path_capture(
    inv: c_size_t,
    name: CAsgiSlice,
    out_ptr: c_size_t,
    out_cap: c_size_t,
    mut out_len: c_size_t,
) -> Int32:
    var n = name
    return external_call["asgi_invocation_path_capture", Int32](
        inv, Pointer(to=n), out_ptr, out_cap, Pointer(to=out_len)
    )


def ffi_form_prepared_storage_bytes(
    policy: CAsgiFormPolicy, mut out_bytes: c_size_t
) -> Int32:
    assert_c_abi_layouts()
    var p = policy
    return external_call["asgi_form_prepared_storage_bytes", Int32](
        Pointer(to=p), Pointer(to=out_bytes)
    )


def ffi_bridge_decode_url_encoded(
    encoded: CAsgiSlice,
    reject_raw_semicolons: Bool,
    out_ptr: c_size_t,
    out_cap: c_size_t,
    mut out_len: c_size_t,
    mut out_detail: UInt8,
) -> Int32:
    var enc = encoded
    return external_call["asgi_bridge_decode_url_encoded", Int32](
        Pointer(to=enc),
        UInt8(1) if reject_raw_semicolons else UInt8(0),
        out_ptr,
        out_cap,
        Pointer(to=out_len),
        Pointer(to=out_detail),
    )


def ffi_bridge_extract_field(
    inv: c_size_t,
    source_code: UInt8,
    cardinality_code: UInt8,
    name: CAsgiSlice,
    max_count: c_size_t,
    max_len: c_size_t,
    text_unit_code: UInt8,
    out_ptr: c_size_t,
    out_cap: c_size_t,
    mut out_len: c_size_t,
    mut out_present: UInt8,
    mut out_detail: UInt8,
) -> Int32:
    var n = name
    return external_call["asgi_bridge_extract_field", Int32](
        inv,
        source_code,
        cardinality_code,
        Pointer(to=n),
        max_count,
        max_len,
        text_unit_code,
        out_ptr,
        out_cap,
        Pointer(to=out_len),
        Pointer(to=out_present),
        Pointer(to=out_detail),
    )


def ffi_bridge_read_form(
    inv: c_size_t,
    policy: CAsgiFormPolicy,
    out_ptr: c_size_t,
    out_cap: c_size_t,
    mut out_len: c_size_t,
    mut out_detail: UInt8,
) -> Int32:
    var p = policy
    return external_call["asgi_bridge_read_form", Int32](
        inv,
        Pointer(to=p),
        out_ptr,
        out_cap,
        Pointer(to=out_len),
        Pointer(to=out_detail),
    )


def ffi_bridge_read_accounted_multipart_fields(
    inv: c_size_t,
    policy: CAsgiAccountedMultipartPolicy,
    out_ptr: c_size_t,
    out_cap: c_size_t,
    mut out_len: c_size_t,
    mut out_detail: UInt8,
) -> Int32:
    var p = policy
    return external_call["asgi_bridge_read_accounted_multipart_fields", Int32](
        inv,
        Pointer(to=p),
        out_ptr,
        out_cap,
        Pointer(to=out_len),
        Pointer(to=out_detail),
    )


def ffi_bridge_multipart_open(
    inv: c_size_t,
    policy: CAsgiMultipartPolicy,
    mut out_status: Int32,
    mut out_detail: UInt8,
) -> c_size_t:
    var p = policy
    return external_call["asgi_bridge_multipart_open", c_size_t](
        inv,
        Pointer(to=p),
        Pointer(to=out_status),
        Pointer(to=out_detail),
    )


def ffi_bridge_multipart_poll_open(
    reader: c_size_t, mut out_detail: UInt8
) -> Int32:
    return external_call["asgi_bridge_multipart_poll_open", Int32](
        reader, Pointer(to=out_detail)
    )


def ffi_bridge_multipart_next_part(
    reader: c_size_t,
    mut out_has_part: UInt8,
    mut out_info: CAsgiMultipartPartInfo,
    mut out_detail: UInt8,
) -> Int32:
    return external_call["asgi_bridge_multipart_next_part", Int32](
        reader,
        Pointer(to=out_has_part),
        Pointer(to=out_info),
        Pointer(to=out_detail),
    )


def ffi_bridge_multipart_read_chunk(
    reader: c_size_t,
    mut out_has_chunk: UInt8,
    mut out_chunk: CAsgiForeignBytes,
    mut out_detail: UInt8,
) -> Int32:
    return external_call["asgi_bridge_multipart_read_chunk", Int32](
        reader,
        Pointer(to=out_has_chunk),
        Pointer(to=out_chunk),
        Pointer(to=out_detail),
    )


def ffi_bridge_multipart_finish_part(
    reader: c_size_t, mut out_detail: UInt8
) -> Int32:
    return external_call["asgi_bridge_multipart_finish_part", Int32](
        reader, Pointer(to=out_detail)
    )


def ffi_bridge_multipart_close(reader: c_size_t):
    external_call["asgi_bridge_multipart_close", NoneType](reader)


def ffi_bridge_evaluate_validators(
    inv: c_size_t,
    validators: CAsgiValidators,
    mut out_outcome: UInt8,
    out_etag_ptr: c_size_t,
    out_etag_cap: c_size_t,
    mut out_etag_len: c_size_t,
    out_last_mod_ptr: c_size_t,
    out_last_mod_cap: c_size_t,
    mut out_last_mod_len: c_size_t,
    mut out_detail: UInt8,
) -> Int32:
    var v = validators
    return external_call["asgi_bridge_evaluate_validators", Int32](
        inv,
        Pointer(to=v),
        Pointer(to=out_outcome),
        out_etag_ptr,
        out_etag_cap,
        Pointer(to=out_etag_len),
        out_last_mod_ptr,
        out_last_mod_cap,
        Pointer(to=out_last_mod_len),
        Pointer(to=out_detail),
    )


def ffi_bridge_evaluate_validators_raw(
    method: CAsgiSlice,
    headers_ptr: c_size_t,
    header_count: c_size_t,
    validators: CAsgiValidators,
    mut out_outcome: UInt8,
    out_etag_ptr: c_size_t,
    out_etag_cap: c_size_t,
    mut out_etag_len: c_size_t,
    out_last_mod_ptr: c_size_t,
    out_last_mod_cap: c_size_t,
    mut out_last_mod_len: c_size_t,
    mut out_detail: UInt8,
) -> Int32:
    var m = method
    var v = validators
    return external_call["asgi_bridge_evaluate_validators_raw", Int32](
        Pointer(to=m),
        headers_ptr,
        header_count,
        Pointer(to=v),
        Pointer(to=out_outcome),
        out_etag_ptr,
        out_etag_cap,
        Pointer(to=out_etag_len),
        out_last_mod_ptr,
        out_last_mod_cap,
        Pointer(to=out_last_mod_len),
        Pointer(to=out_detail),
    )


def ffi_bridge_negotiate_accept(
    inv: c_size_t,
    offers_ptr: c_size_t,
    offers_len: c_size_t,
    mut out_matched: UInt8,
    mut out_selected_idx: c_size_t,
    mut out_detail: UInt8,
) -> Int32:
    return external_call["asgi_bridge_negotiate_accept", Int32](
        inv,
        offers_ptr,
        offers_len,
        Pointer(to=out_matched),
        Pointer(to=out_selected_idx),
        Pointer(to=out_detail),
    )


def ffi_bridge_negotiate_accept_headers(
    headers_ptr: c_size_t,
    header_count: c_size_t,
    offers_ptr: c_size_t,
    offers_len: c_size_t,
    mut out_matched: UInt8,
    mut out_selected_idx: c_size_t,
    mut out_detail: UInt8,
) -> Int32:
    return external_call["asgi_bridge_negotiate_accept_headers", Int32](
        headers_ptr,
        header_count,
        offers_ptr,
        offers_len,
        Pointer(to=out_matched),
        Pointer(to=out_selected_idx),
        Pointer(to=out_detail),
    )


def ffi_bridge_validate_media_type(
    media: CAsgiSlice, mut out_detail: UInt8
) -> Int32:
    var m = media
    return external_call["asgi_bridge_validate_media_type", Int32](
        Pointer(to=m), Pointer(to=out_detail)
    )


def ffi_bridge_format_cookie(
    spec: CAsgiCookieSpec,
    out_ptr: c_size_t,
    out_cap: c_size_t,
    mut out_len: c_size_t,
) -> Int32:
    assert_c_abi_layouts()
    var s = spec
    return external_call["asgi_bridge_format_cookie", Int32](
        Pointer(to=s), out_ptr, out_cap, Pointer(to=out_len)
    )


def ffi_bridge_render_problem(
    spec: CAsgiProblemSpec,
    out_ptr: c_size_t,
    out_cap: c_size_t,
    mut out_len: c_size_t,
) -> Int32:
    assert_c_abi_layouts()
    var s = spec
    return external_call["asgi_bridge_render_problem", Int32](
        Pointer(to=s), out_ptr, out_cap, Pointer(to=out_len)
    )


def ffi_bridge_render_validation_problem(
    spec: CAsgiValidationProblemSpec,
    out_ptr: c_size_t,
    out_cap: c_size_t,
    mut out_len: c_size_t,
) -> Int32:
    assert_c_abi_layouts()
    var s = spec
    return external_call["asgi_bridge_render_validation_problem", Int32](
        Pointer(to=s), out_ptr, out_cap, Pointer(to=out_len)
    )


def ffi_bridge_send_file_range(
    inv: c_size_t, spec: CAsgiFileRangeSpec
) -> Int32:
    var s = spec
    return external_call["asgi_bridge_send_file_range", Int32](
        inv, Pointer(to=s)
    )


def ffi_bridge_sse_cursor(
    inv: c_size_t,
    policy: CAsgiSsePolicy,
    out_ptr: c_size_t,
    out_cap: c_size_t,
    mut out_len: c_size_t,
    mut out_present: UInt8,
    mut out_detail: UInt8,
) -> Int32:
    var p = policy
    return external_call["asgi_bridge_sse_cursor", Int32](
        inv,
        Pointer(to=p),
        out_ptr,
        out_cap,
        Pointer(to=out_len),
        Pointer(to=out_present),
        Pointer(to=out_detail),
    )


def ffi_bridge_encode_sse_record(
    record: CAsgiSseRecord,
    policy: CAsgiSsePolicy,
    out_ptr: c_size_t,
    out_cap: c_size_t,
    mut out_len: c_size_t,
    mut out_detail: UInt8,
) -> Int32:
    assert_c_abi_layouts()
    var r = record
    var p = policy
    return external_call["asgi_bridge_encode_sse_record", Int32](
        Pointer(to=r),
        Pointer(to=p),
        out_ptr,
        out_cap,
        Pointer(to=out_len),
        Pointer(to=out_detail),
    )


def ffi_bridge_send_http_sse(
    inv: c_size_t,
    record: CAsgiSseRecord,
    policy: CAsgiSsePolicy,
    more_body: Bool,
    mut out_detail: UInt8,
) -> Int32:
    var r = record
    var p = policy
    return external_call["asgi_bridge_send_http_sse", Int32](
        inv,
        Pointer(to=r),
        Pointer(to=p),
        UInt8(1) if more_body else UInt8(0),
        Pointer(to=out_detail),
    )
