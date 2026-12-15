//! C-ABI structs and status codes mirroring `mpkgs/asgi/include/asgi_bridge.h`.
//!
//! Protocol-neutral base types (`AsgiStatus`, `AsgiSlice`, `AsgiAllocatorVTable`,
//! `AsgiRegionUsage`, `AsgiTokioConfig`, `AsgiMojoOwnedBytes`, `AsgiForeignBytes`)
//! are re-exported directly from `mojo_effect_bridge::abi` so every sibling Mojo Effect
//! package shares exact binary identity with zero duplication.
//!
//! Every struct carries compile-time `size_of` / `align_of` assertions paired with
//! Mojo `comptime assert` checks in `mpkgs/asgi/asgi/ffi.mojo` so ABI drift cannot compile.

use core::ffi::c_void;
use core::mem::{align_of, offset_of, size_of};

pub use mojo_effect_bridge::abi::{
    BridgeStatus as AsgiStatus, MojoAllocFn as AsgiAllocFn,
    MojoAllocatorVTable as AsgiAllocatorVTable, MojoDeallocFn as AsgiDeallocFn,
    MojoDropCtxFn as AsgiDropCtxFn, MojoForeignBytes as AsgiForeignBytes,
    MojoOwnedBytes as AsgiMojoOwnedBytes, MojoRegionUsage as AsgiRegionUsage,
    MojoSlice as AsgiSlice, MojoTokioConfig as AsgiTokioConfig, MojoWakeFn as AsgiWakeFn,
};

/// Protocol bitmask flag selecting HTTP/1.1.
pub const ASGI_PROTO_HTTP1: u8 = 0b01;
/// Protocol bitmask flag selecting HTTP/2.
pub const ASGI_PROTO_HTTP2: u8 = 0b10;
/// Protocol bitmask selecting both HTTP/1.1 and HTTP/2.
pub const ASGI_PROTO_HTTP1_AND_HTTP2: u8 = 0b11;
/// Mask of all valid protocol bit flags.
pub const ASGI_PROTO_MASK: u8 = 0b11;
/// Fixed ASCII IP buffer length in [`AsgiBoundAddr`].
pub const ASGI_BOUND_ADDR_IP_BYTES: usize = 64;
/// Encoded HTTP/1.0 wire version code.
pub const ASGI_HTTP_VERSION_10: u8 = 10;
/// Encoded HTTP/1.1 wire version code.
pub const ASGI_HTTP_VERSION_11: u8 = 11;
/// Encoded HTTP/2.0 wire version code.
pub const ASGI_HTTP_VERSION_20: u8 = 20;
/// Encoded HTTP/3.0 wire version code.
pub const ASGI_HTTP_VERSION_30: u8 = 30;

/// ASGI scope discriminator for HTTP requests.
pub const ASGI_SCOPE_HTTP: u8 = 1;
/// ASGI scope discriminator for WebSocket connections.
pub const ASGI_SCOPE_WEBSOCKET: u8 = 2;
/// ASGI scope discriminator for application lifespan.
pub const ASGI_SCOPE_LIFESPAN: u8 = 3;

/// Receive event discriminator: no event available.
pub const ASGI_EVENT_NONE: u8 = 0;
/// Receive event discriminator: HTTP request body chunk (`http.request`).
pub const ASGI_EVENT_HTTP_REQUEST: u8 = 1;
/// Receive event discriminator: HTTP client disconnect (`http.disconnect`).
pub const ASGI_EVENT_HTTP_DISCONNECT: u8 = 2;
/// Receive event discriminator: WebSocket handshake (`websocket.connect`).
pub const ASGI_EVENT_WS_CONNECT: u8 = 3;
/// Receive event discriminator: binary WebSocket message (`websocket.receive`).
pub const ASGI_EVENT_WS_RECEIVE_BYTES: u8 = 4;
/// Receive event discriminator: UTF-8 text WebSocket message (`websocket.receive`).
pub const ASGI_EVENT_WS_RECEIVE_TEXT: u8 = 5;
/// Receive event discriminator: WebSocket disconnect (`websocket.disconnect`).
pub const ASGI_EVENT_WS_DISCONNECT: u8 = 6;
/// Receive event discriminator: application startup (`lifespan.startup`).
pub const ASGI_EVENT_LIFESPAN_STARTUP: u8 = 7;
/// Receive event discriminator: application shutdown (`lifespan.shutdown`).
pub const ASGI_EVENT_LIFESPAN_SHUTDOWN: u8 = 8;

/// Lifespan reply discriminator: `lifespan.startup.complete`.
pub const ASGI_LIFESPAN_STARTUP_COMPLETE: u8 = 1;
/// Lifespan reply discriminator: `lifespan.startup.failed`.
pub const ASGI_LIFESPAN_STARTUP_FAILED: u8 = 2;
/// Lifespan reply discriminator: `lifespan.shutdown.complete`.
pub const ASGI_LIFESPAN_SHUTDOWN_COMPLETE: u8 = 3;
/// Lifespan reply discriminator: `lifespan.shutdown.failed`.
pub const ASGI_LIFESPAN_SHUTDOWN_FAILED: u8 = 4;

/// Quick-reply body discriminator: empty body.
pub const ASGI_QUICK_BODY_NONE: u8 = 0;
/// Quick-reply body discriminator: borrowed static byte slice.
pub const ASGI_QUICK_BODY_STATIC: u8 = 1;
/// Quick-reply body discriminator: Mojo-owned zero-copy byte buffer.
pub const ASGI_QUICK_BODY_MOJO_OWNED: u8 = 2;
/// Maximum inline response headers carried in a stack-allocated [`AsgiQuickReply`].
pub const ASGI_QUICK_MAX_HEADERS: usize = 16;

/// Consumer-supplied HTTP, WebSocket, lifespan, and timeout capacities for an ASGI host.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct AsgiHostCapacities {
    /// Maximum simultaneous TCP connections admitted by the host.
    pub max_connections: u32,
    /// Maximum simultaneous in-flight HTTP requests admitted across all connections.
    pub max_concurrent_requests: u32,
    /// Optional request admission queue depth (`0` disables queueing).
    pub max_queued_requests: u32,
    /// Queue admission wait bound in milliseconds (required when `max_queued_requests > 0`).
    pub queue_wait_ms: u32,
    /// Streaming body channel frame count per concurrent request.
    pub body_frames_per_request: u32,
    /// Maximum byte size of one body chunk frame.
    pub max_body_chunk_bytes: u32,
    /// Prepared native response byte buffer slots.
    pub native_byte_buffers: u32,
    /// Capacity in bytes of each prepared native response buffer.
    pub native_bytes_per_buffer: u32,
    /// Maximum HTTP response header fields permitted per response.
    pub max_response_header_fields: u32,
    /// Maximum aggregate HTTP response header bytes permitted per response.
    pub max_response_header_bytes: u32,
    /// Maximum simultaneous WebSocket connections when `enable_websockets != 0`.
    pub max_ws_connections: u32,
    /// Maximum assembled WebSocket message size in bytes.
    pub ws_max_message_bytes: u32,
    /// Native WebSocket socket read buffer size in bytes.
    pub ws_read_buffer_bytes: u32,
    /// Native WebSocket socket write buffer size in bytes.
    pub ws_write_buffer_bytes: u32,
    /// Maximum pending native WebSocket write buffer size in bytes.
    pub ws_max_write_buffer_bytes: u32,
    /// Maximum single WebSocket wire frame size in bytes.
    pub ws_max_frame_bytes: u32,
    /// Maximum scope extension entries attached per request.
    pub max_scope_extensions: u32,
    /// Graceful connection drain timeout in milliseconds.
    pub drain_timeout_ms: u32,
    /// Optional HTTP/1 first-head timeout in milliseconds (`0` disables).
    pub http1_header_timeout_ms: u32,
    /// Optional HTTP idle connection timeout in milliseconds (`0` disables).
    pub idle_timeout_ms: u32,
    /// Bitmask of enabled HTTP protocols (`ASGI_PROTO_*`).
    pub protocols: u8,
    /// Non-zero enables WebSocket upgrade handling.
    pub enable_websockets: u8,
    /// Non-zero enables ASGI lifespan startup/shutdown orchestration.
    pub enable_lifespan: u8,
    /// Explicit struct padding byte.
    pub pad: u8,
}

/// Exact lower-bound byte and alignment demand queried from Effect runtime & server APIs.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct AsgiRustDemand {
    /// Minimum total consumer segment size across root control and all six partitions.
    pub min_total_bytes: usize,
    /// Minimum required power-of-two alignment for the consumer segment and plan.
    pub required_alignment: usize,
    /// Minimum bytes required for the `asgi.host.meta` partition.
    pub min_host_meta_bytes: usize,
    /// Minimum bytes required for the `asgi.tokio` partition.
    pub min_tokio_bytes: usize,
    /// Minimum bytes required for the `asgi.requests` partition.
    pub min_requests_bytes: usize,
    /// Minimum bytes required for the `asgi.bodies` partition.
    pub min_bodies_bytes: usize,
    /// Minimum bytes required for the `asgi.websocket` partition.
    pub min_websocket_bytes: usize,
    /// Minimum bytes required for the `asgi.bridge` partition.
    pub min_bridge_bytes: usize,
}

/// Consumer-assigned dedicated segment and disjoint sub-partition byte budgets.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct AsgiRustSegmentBudget {
    /// Total consumer segment byte budget.
    pub total_segment_bytes: usize,
    /// Consumer-selected power-of-two segment alignment.
    pub alignment: usize,
    /// Byte budget allocated to `asgi.host.meta`.
    pub host_meta_bytes: usize,
    /// Byte budget allocated to `asgi.tokio`.
    pub tokio_bytes: usize,
    /// Byte budget allocated to `asgi.requests`.
    pub requests_bytes: usize,
    /// Byte budget allocated to `asgi.bodies`.
    pub bodies_bytes: usize,
    /// Byte budget allocated to `asgi.websocket`.
    pub websocket_bytes: usize,
    /// Byte budget allocated to `asgi.bridge`.
    pub bridge_bytes: usize,
    /// Optional process-root partition budget (`0` unless consumer executable opts in).
    pub optional_process_bytes: usize,
}

/// Unified memory report snapshot across all disjoint ASGI Rust partitions.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct AsgiRustMemoryReport {
    /// Total committed bytes in the prepared root backing.
    pub committed_bytes: usize,
    /// Bytes reserved by the `MemoryPlan` root control header and descriptors.
    pub root_control_bytes: usize,
    /// Total bytes reserved across all sub-partitions.
    pub partition_storage_bytes: usize,
    /// Usage snapshot for `asgi.host.meta`.
    pub host_meta: AsgiRegionUsage,
    /// Usage snapshot for `asgi.tokio`.
    pub tokio: AsgiRegionUsage,
    /// Usage snapshot for `asgi.requests`.
    pub requests: AsgiRegionUsage,
    /// Usage snapshot for `asgi.bodies`.
    pub bodies: AsgiRegionUsage,
    /// Usage snapshot for `asgi.websocket`.
    pub websocket: AsgiRegionUsage,
    /// Usage snapshot for `asgi.bridge`.
    pub bridge: AsgiRegionUsage,
    /// Usage snapshot for the optional `asgi.host.process` partition.
    pub process: AsgiRegionUsage,
}

/// Borrowed HTTP header name/value pair crossing the C-ABI boundary.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiHeaderPair {
    /// Lowercase ASCII header field name slice.
    pub name: AsgiSlice,
    /// Raw header field value slice.
    pub value: AsgiSlice,
}

/// Extension metadata entry surfaced on an ASGI scope.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiExtensionEntry {
    /// Stable consumer-assigned numeric extension identifier.
    pub extension_id: u64,
    /// Borrowed extension payload bytes valid for the scope lifetime.
    pub data: AsgiSlice,
    /// Optional opaque extension handle pointer.
    pub opaque_handle: *mut c_void,
}

/// Stack-allocated single-shot HTTP response populated synchronously on the fast path.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiQuickReply {
    /// HTTP status code (100..=599).
    pub status: u16,
    /// Response body representation (`ASGI_QUICK_BODY_*`).
    pub body_kind: u8,
    /// Number of valid entries in `headers` (`<= ASGI_QUICK_MAX_HEADERS`).
    pub header_count: u8,
    /// Explicit struct padding field.
    pub pad: u32,
    /// Inline header array for single-shot responses.
    pub headers: [AsgiHeaderPair; ASGI_QUICK_MAX_HEADERS],
    /// Static byte slice when `body_kind == ASGI_QUICK_BODY_STATIC`.
    pub static_body: AsgiSlice,
    /// Mojo-owned zero-copy buffer when `body_kind == ASGI_QUICK_BODY_MOJO_OWNED`.
    pub owned_body: AsgiMojoOwnedBytes,
}

/// No-op release callback used when initializing an empty [`AsgiQuickReply`].
const unsafe extern "C" fn noop_release(_ctx: *mut c_void) {}

impl AsgiQuickReply {
    /// Construct an empty HTTP 200 quick reply with zero headers and no body.
    #[must_use]
    pub const fn empty() -> Self {
        let empty_pair = AsgiHeaderPair {
            name: AsgiSlice::empty(),
            value: AsgiSlice::empty(),
        };
        Self {
            status: effect_server::native::http::StatusCode::OK.as_u16(),
            body_kind: ASGI_QUICK_BODY_NONE,
            header_count: 0,
            pad: 0,
            headers: [empty_pair; ASGI_QUICK_MAX_HEADERS],
            static_body: AsgiSlice::empty(),
            owned_body: AsgiMojoOwnedBytes {
                data: core::ptr::null(),
                len: 0,
                owner_ctx: core::ptr::null_mut(),
                release_fn: noop_release,
            },
        }
    }
}

/// Callback starting a Mojo ASGI driver for one HTTP, WebSocket, or lifespan invocation.
pub type AsgiAppStartFn = unsafe extern "C" fn(
    *mut c_void,
    *mut c_void,
    u8,
    *const AsgiScopeHeaderView,
    *mut c_void,
    AsgiWakeFn,
    *mut AsgiQuickReply,
    *mut *mut c_void,
) -> i32;
/// Optional synchronous fast-path callback resolving an HTTP request without driver allocation.
pub type AsgiAppFastSyncFn = unsafe extern "C" fn(
    *mut c_void,
    *mut c_void,
    *const AsgiScopeHeaderView,
    *mut AsgiQuickReply,
) -> i32;
/// Callback polling an in-flight Mojo ASGI driver handle.
pub type AsgiDriverPollFn = unsafe extern "C" fn(*mut c_void) -> i32;
/// Callback signalling cancellation to an in-flight Mojo ASGI driver handle.
pub type AsgiDriverCancelFn = unsafe extern "C" fn(*mut c_void);
/// Callback releasing a Mojo ASGI driver handle once settled or dropped.
pub type AsgiDriverDestroyFn = unsafe extern "C" fn(*mut c_void);
/// Callback installing a Rust wake callback onto a Mojo driver handle.
pub type AsgiDriverInstallWakerFn = unsafe extern "C" fn(*mut c_void, *mut c_void, AsgiWakeFn);
/// Callback executed on a Tokio blocking worker thread.
pub type AsgiBlockingJobFn = unsafe extern "C" fn(*mut c_void) -> i32;

/// Monomorphized Mojo application driver vtable registered with `asgi_host_start`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiAppVTable {
    /// Opaque Mojo application context pointer.
    pub app_ctx: *mut c_void,
    /// Async invocation start entrypoint.
    pub start: AsgiAppStartFn,
    /// Driver poll entrypoint.
    pub poll: AsgiDriverPollFn,
    /// Driver cancel entrypoint.
    pub cancel: AsgiDriverCancelFn,
    /// Driver destroy entrypoint.
    pub destroy: AsgiDriverDestroyFn,
    /// Optional synchronous HTTP fast-path entrypoint.
    pub fast_sync: Option<AsgiAppFastSyncFn>,
}

// SAFETY: Mojo's AppVTable carries an immutable SharedSlot host-services pointer + thin fn ptrs.
unsafe impl Send for AsgiAppVTable {}
unsafe impl Sync for AsgiAppVTable {}

/// Bound socket address returned by `asgi_host_poll_ready`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiBoundAddr {
    /// ASCII-formatted IPv4 or IPv6 address bytes (valid prefix length in `ip_len`).
    pub ip_bytes: [u8; ASGI_BOUND_ADDR_IP_BYTES],
    /// Byte length of the formatted IP string in `ip_bytes`.
    pub ip_len: usize,
    /// Bound TCP port number in host byte order.
    pub port: u16,
    /// Explicit struct padding fields.
    pub pad: [u16; 3],
}

impl Default for AsgiBoundAddr {
    fn default() -> Self {
        Self {
            ip_bytes: [0; ASGI_BOUND_ADDR_IP_BYTES],
            ip_len: 0,
            port: 0,
            pad: [0; 3],
        }
    }
}

/// Request-lifetime zero-copy view of ASGI scope metadata.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiScopeHeaderView {
    /// Scope kind (`ASGI_SCOPE_*`).
    pub kind: u8,
    /// HTTP version code (`ASGI_HTTP_VERSION_*`).
    pub http_version_code: u8,
    /// Non-zero when the transport scheme is TLS (`https`/`wss`).
    pub is_tls: u8,
    /// Explicit struct padding byte.
    pub pad: u8,
    /// Peer client TCP port (`0` when absent).
    pub client_port: u16,
    /// Bound server TCP port (`0` when absent).
    pub server_port: u16,
    /// HTTP method slice (empty for WebSocket/lifespan).
    pub method: AsgiSlice,
    /// URL scheme slice (`http`/`https`/`ws`/`wss`).
    pub scheme: AsgiSlice,
    /// Percent-decoded UTF-8 request path slice.
    pub path: AsgiSlice,
    /// Raw undecoded request path bytes.
    pub raw_path: AsgiSlice,
    /// Configured ASGI `root_path` prefix slice.
    pub root_path: AsgiSlice,
    /// Raw query string bytes without leading `?`.
    pub query_string: AsgiSlice,
    /// Peer client IP string slice.
    pub client_host: AsgiSlice,
    /// Bound server IP/host string slice.
    pub server_host: AsgiSlice,
    /// Number of HTTP headers accessible via `asgi_invocation_header_at`.
    pub header_count: usize,
    /// Number of extensions accessible via `asgi_invocation_extension_find`.
    pub extension_count: usize,
}

/// Event returned by `asgi_bridge_try_receive`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiReceiveEvent {
    /// Event kind (`ASGI_EVENT_*`).
    pub kind: u8,
    /// Non-zero when additional HTTP body chunks may follow.
    pub more_body: u8,
    /// WebSocket close status code when `kind == ASGI_EVENT_WS_DISCONNECT`.
    pub close_code: u16,
    /// Explicit struct padding field.
    pub pad: u32,
    /// Zero-copy foreign payload lease (released via `asgi_foreign_bytes_release`).
    pub payload: AsgiForeignBytes,
}

impl Default for AsgiReceiveEvent {
    fn default() -> Self {
        Self {
            kind: ASGI_EVENT_NONE,
            more_body: 0,
            close_code: 0,
            pad: 0,
            payload: AsgiForeignBytes::empty(),
        }
    }
}

/// Compile-time C-ABI layout locks — mirrored verbatim by Mojo `comptime assert` in `ffi.mojo`.
const PTR: usize = size_of::<usize>();
const _: () = {
    assert!(size_of::<AsgiSlice>() == 2 * PTR);
    assert!(align_of::<AsgiSlice>() == align_of::<usize>());
    assert!(size_of::<AsgiAllocatorVTable>() == 4 * PTR);
    assert!(size_of::<AsgiTokioConfig>() == 40);
    assert!(align_of::<AsgiTokioConfig>() == 4);
    assert!(offset_of!(AsgiTokioConfig, worker_threads) == 0);
    assert!(offset_of!(AsgiTokioConfig, max_blocking_threads) == 4);
    assert!(offset_of!(AsgiTokioConfig, task_admission_limit) == 8);
    assert!(offset_of!(AsgiTokioConfig, blocking_admission_limit) == 12);
    assert!(offset_of!(AsgiTokioConfig, prepared_timers) == 16);
    assert!(offset_of!(AsgiTokioConfig, install_os_signal_cancel) == 20);
    assert!(offset_of!(AsgiTokioConfig, pad) == 21);
    assert!(offset_of!(AsgiTokioConfig, diag_entries) == 24);
    assert!(offset_of!(AsgiTokioConfig, diag_messages) == 28);
    assert!(offset_of!(AsgiTokioConfig, diag_bytes_per_message) == 32);
    assert!(offset_of!(AsgiTokioConfig, diag_snapshots) == 36);
    assert!(size_of::<AsgiHostCapacities>() == 84);
    assert!(align_of::<AsgiHostCapacities>() == 4);
    assert!(size_of::<AsgiRustDemand>() == 8 * PTR);
    assert!(size_of::<AsgiRustSegmentBudget>() == 9 * PTR);
    assert!(size_of::<AsgiRegionUsage>() == 4 * PTR);
    assert!(size_of::<AsgiRustMemoryReport>() == 31 * PTR);
    assert!(size_of::<AsgiMojoOwnedBytes>() == 4 * PTR);
    assert!(size_of::<AsgiForeignBytes>() == 3 * PTR);
    assert!(size_of::<AsgiHeaderPair>() == 4 * PTR);
    assert!(size_of::<AsgiExtensionEntry>() == size_of::<u64>() + 3 * PTR);
    assert!(size_of::<AsgiQuickReply>() == 8 + 70 * PTR);
    assert!(align_of::<AsgiQuickReply>() == align_of::<usize>());
    assert!(size_of::<AsgiAppVTable>() == 6 * PTR);
    assert!(size_of::<AsgiBoundAddr>() == ASGI_BOUND_ADDR_IP_BYTES + PTR + 8);
    assert!(size_of::<AsgiScopeHeaderView>() == 8 + 18 * PTR);
    assert!(size_of::<AsgiReceiveEvent>() == 8 + 3 * PTR);
};
