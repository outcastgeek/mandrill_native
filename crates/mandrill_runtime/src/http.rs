//! Thin C-ABI export of `crates/effect_server` (`PreparedServer`, `server!`, `router!`, `route!`,
//! `endpoint!`, `reply!`, `stream!`, `WebSocketPolicy`, `ResourceValidators`) composed with
//! `crates/effect_otel::server` (`RequestHooks`, `otel! { install_request_hooks; ... }`).
//!
//! Live TCP/H1/H2/WS listeners AND zero-port synthetic requests execute through ONE SINGLE
//! authoritative `effect_server` `Router` + `PreparedServer` + `Effect` pipeline backed by
//! regional tables in `REGION_SERVER` — zero duplicate router, zero global-heap registries.

use crate::abi::{
    MANDRILL_RESPONSE_FLAG_SSE, MANDRILL_RESPONSE_FLAG_STREAM, MANDRILL_ROUTE_FLAG_TRAVERSE,
    MANDRILL_ROUTE_FLAG_WEBSOCKET, MandrillEvent, MandrillEventKind, MandrillHeaderPair,
    MandrillHttpRequestHead, MandrillMultipartPolicy, MandrillPipelinePhase, MandrillServerConfig,
    MandrillSsePolicy, MandrillStatus, MandrillWsOptions,
};
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, RegionalHandleTable, RegionalMap, RegionalVec, map_memory_status};
use crate::http_helpers::{encode_url_part, format_url, http_status_class, string_scalar};
use crate::memory::REGION_SERVER;
use crate::otel::OtelState;
use crate::runtime::{Either, MandrillRuntimeEnv, MandrillRuntimeInner, TrackedTask, race_futures};
use crate::tokio_ops::{await_with_prepared_timeout, map_clock_err};
use effect::memory::{
    Admission, Buffer, Bytes as MemBytes, CapacityUnit, FramePool, MemoryError, MetadataLock,
    PreparedMemory, RegionAllocator, ResourceCapacity, RunFrames,
};
use effect::{
    AsyncQueue, Cancellation, Deferred, Effect, EffectConstruction, EffectEnvironment, Exit,
    GaugeValue, LogLevel, Logger, MetricKind, MetricValue, PanicMessageOverflow,
    PreparedAdmissionError, PreparedCleanupConfig, PreparedCleanupPool, PreparedDeferred,
    PreparedJsonWriterCapacity, PreparedJsonWriterPool, PreparedPanicConfig, PreparedPanicPool,
    PreparedProviderAdmission, PreparedScopedExecution, PreparedSemaphore, QueueCapacity,
    QueueError, QueueShutdown, ResourceValue, SpanOutcome, Tracer, WebSocketConnection,
    WebSocketError, WebSocketLimits, WebSocketMemory, WebSocketMemoryCapacity, WebSocketMessage,
    WebSocketMetadataCapacity, WebSocketMetadataMemory, WebSocketReceive, effect, effect_future,
    effect_map, effect_map_error, effect_recover, effect_scope, effect_sync, effect_try_blocking,
    effect_try_future, effect_try_sync,
};
use effect_otel::server::{
    PreparedRequestSpan, RequestObservation, RequestPhase, phase_attr, phase_span_in,
    record_client_disconnect, record_encoded_body_size, record_http_route,
    record_http_route_shared, record_response_status, record_ttfb,
};
use effect_otel::{KeyValue, NativeError, Otel, OtelBackend, Propagation, otel};
use effect_tracing::SinkFieldValue;
use effect_server_web::observability::Observability;
use effect_server::native::axum::Router as AxumRouter;
use effect_server::native::axum::body::{Body, to_bytes};
use effect_server::native::axum::extract::MatchedPath;
use effect_server::native::bytes::Bytes;
use effect_server::native::headers::ETag;
use effect_server::native::http::header::{
    ACCEPT_RANGES, CONTENT_LENGTH, CONTENT_RANGE, CONTENT_TYPE, HeaderName, HeaderValue, IF_RANGE,
    RANGE, SET_COOKIE,
};
use effect_server::native::http::{self, HeaderMap, Method, StatusCode, Version};
use effect_server::native::tower::Service;
use effect_server::partition_demand::{
    PartitionDemand, fixed_index_demand, fixed_vector_demand, frame_pool_demand, layout_envelope,
    prepared_cleanup_pool_demand, prepared_panic_pool_demand, run_frames_demand, slot_pool_demand,
};
use effect_server::{
    BodyLimit, BodyOutcome, BodyPolicy, BodyStatus, ByteRangeOutcome, ConditionalOutcome,
    HasRequest, HasTokio, HostPolicy, HttpMethodSet, HttpProtocols, MultipartPolicy,
    PreparedBodyChannelCapacity, PreparedEndpointBytePools, PreparedHostCapacity,
    PreparedHostExecutionDemand, PreparedHostResult, PreparedHttp1Limits, PreparedHttp2Limits,
    PreparedHttp2ResetLimits, PreparedHttpLimits, PreparedHttpTimeouts,
    PreparedNativeBytesCapacity, PreparedNativeBytesPool, PreparedRequestControlCapacity,
    PreparedRequestStorageCapacity, PreparedRequestStoragePool, PreparedResponseHeadersPool,
    PreparedResponseLimits, PreparedServer, Reply, Request, RequestCompletion, ResourceValidators,
    ResponseHeaders, Route, Router, RoutingRequest, Server, ServerError, ServerHost, ServerPolicy,
    SsePolicy, StaticOverloadReply, UpgradeSlot, WebSocketOptions, WebSocketPolicy,
    WebSocketUpgradeMemory, endpoint, reply, resolve_single_byte_range, route, router, server,
    stream,
};
use effect_tokio::{TokioBlocking, TokioClock, TokioTasks};
use std::alloc::Layout;
use std::convert::Infallible;
use std::fmt::Write as _;
use std::future::Future;
use std::io::{Read as _, Seek as _, SeekFrom};
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
use std::num::NonZeroUsize;
use std::path::PathBuf;
use std::pin::{Pin, pin};
use std::str::FromStr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// Default HTTP request body cap when `WebRequestHooks` has not been configured.
const DEFAULT_HTTP_MAX_BODY_BYTES: usize = 16 * 1024 * 1024;
/// Minimum HTTP/1 incomplete-head read buffer required by `effect_server::host`.
const MIN_HTTP1_READ_BUFFER_BYTES: usize = 8_192;
const MIN_ROUTE_CAPACITY: usize = 256;
/// Minimum HTTP/2 max frame size per RFC 9113 §4.2.
const MIN_HTTP2_MAX_FRAME_BYTES: u32 = 16_384;
/// Maximum HTTP/2 max frame size per RFC 9113 §4.2.
const MAX_HTTP2_MAX_FRAME_BYTES: u32 = 16_777_215;
/// Per-slot regional byte capacity for `PreparedEndpointBytePools` output buffers in `REGION_SERVER`.
const ENDPOINT_OUTPUT_BUFFER_BYTES: usize = 4_096;
/// Per-slot regional byte capacity for `PreparedEndpointBytePools` response-header buffers in `REGION_SERVER`.
const ENDPOINT_RESPONSE_HEADER_BUFFER_BYTES: usize = 2_048;

/// Request context passed to `WebRequestHooks` for checked transport security, CORS, `ETag`,
/// compression, and output-cache processing.
pub struct WebResponseContext<'a> {
    pub nonce: &'a str,
    pub method: &'a Method,
    pub path: &'a str,
    pub query: Option<&'a str>,
    pub req_headers: &'a HeaderMap,
    pub peer_addr: Option<SocketAddr>,
}

/// Hook callback installed by `web.rs` so `effect_server` applies `effect_server_web`
/// CSP nonces, locale negotiation, body limits, checked transport security, CORS, `ETag`,
/// compression, output caching, maintenance, and availability policies.
pub trait WebRequestHooks: Send + Sync + 'static {
    /// Produce `(csp_nonce, locale_tag)` for an incoming request's headers.
    fn prepare_request(&self, headers: &HeaderMap) -> (String, String);
    /// Resolve checked `secure_transport` via configured `TrustedForwarding` (never raw untrusted headers).
    fn resolve_secure_transport(&self, peer_addr: Option<SocketAddr>, headers: &HeaderMap) -> bool;
    /// Optional pre-handler short-circuit (availability probes, maintenance rejection, output-cache hit).
    fn check_before_request<'a>(
        &'a self,
        method: &'a Method,
        path: &'a str,
        query: Option<&'a str>,
        headers: &'a HeaderMap,
    ) -> Pin<Box<dyn Future<Output = Option<http::Response<Body>>> + Send + 'a>>;
    /// Optional finite response post-processing (output-cache store, ETag/304, zstd compression).
    fn postprocess_finite_response<'a>(
        &'a self,
        ctx: &'a WebResponseContext<'a>,
        status: &'a mut StatusCode,
        headers: &'a mut Vec<(String, String)>,
        content_type: &'a str,
        body: &'a mut Bytes,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + 'a>>;
    /// Apply `effect_server_web::Security` and CORS headers onto an outgoing `http::Response<Body>`.
    fn apply_response_headers(&self, ctx: &WebResponseContext<'_>, response: &mut http::Response<Body>);
    /// Configured maximum request body bytes (from `MandrillWebSecurityConfig::max_body_bytes`).
    fn max_body_bytes(&self) -> usize;
    /// Optional hook allowing `effect_server_web` (e.g., `StaticAssets::native()` / `ServeDir`)
    /// to mount native routes onto the single authoritative `effect_server` `AxumRouter`
    /// without duplicating routers.
    fn mount_extra_routes(&self, router: AxumRouter) -> AxumRouter {
        router
    }
    /// Monotonic version counter bumped whenever `mount_extra_routes` changes so cached
    /// synthetic routers rebuild automatically.
    fn extra_routes_version(&self) -> u64 {
        0
    }
    /// Optional `effect_server_web::observability::Observability` configuration
    /// `(core_span_name, max_concurrent_spans)` from `ObservabilitySubsystem`.
    fn observability_config(&self) -> Option<(String, u32)> {
        None
    }
}

/// Parameters for `ServerState::reverse_route_full`.
pub struct ReverseUrlTarget<'a> {
    pub name: &'a str,
    pub params: &'a [(&'a str, &'a str)],
    pub query: &'a [(&'a str, &'a str)],
    pub anchor: &'a str,
    pub scheme: &'a str,
    pub host: &'a str,
    pub port: u16,
}

/// Parameters for `ServerState::inject_synthetic_request`.
pub struct SyntheticHttpRequest<'a> {
    pub method: &'a str,
    pub path: &'a str,
    pub query: &'a str,
    pub headers: &'a [(&'a str, &'a str)],
    pub body: &'a [u8],
}

/// Fixed-capacity stack route template stored in [`OnExitRecord`] (zero per-request heap allocation).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RouteTemplate {
    buf: [u8; 96],
    len: usize,
}

impl RouteTemplate {
    fn from_str_trunc(s: &str) -> Self {
        let mut fmt = StackFmt::<96>::new();
        let _ = fmt.write_str(s);
        let text = fmt.as_str().as_bytes();
        let mut buf = [0_u8; 96];
        if let Some(dst) = buf.get_mut(..text.len()) {
            dst.copy_from_slice(text);
        }
        Self {
            buf,
            len: text.len(),
        }
    }

    fn wildcard() -> Self {
        Self::from_str_trunc("/*")
    }

    /// Borrow the normalized matched route template (or `"/*"` when unmatched).
    #[must_use]
    pub fn as_str(&self) -> &str {
        self.buf
            .get(..self.len)
            .and_then(|bytes| core::str::from_utf8(bytes).ok())
            .unwrap_or("/*")
    }
}

impl std::fmt::Display for RouteTemplate {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Audit entry captured by `ServerPolicy::on_exit` (and synthetic post-commit).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OnExitRecord {
    pub method: &'static str,
    pub path: RouteTemplate,
    pub outcome: &'static str,
    pub body_outcome: &'static str,
    pub committed: bool,
    pub stage_keys: Vec<String>,
}

/// Typed error channel for `effect_server::Server` preserving non-101 WS rejections cleanly.
#[derive(Debug)]
enum HttpBridgeError {
    Server(ServerError),
    WsRejected(Box<http::Response<Body>>),
    WebSocket(WebSocketError),
}

/// Extension carrying request-scoped metadata across `Before` / `Preconditions` / `After`.
#[derive(Clone, Default)]
struct RequestMetaExt {
    csp_nonce: String,
    locale_tag: String,
    trace_hi: u64,
    trace_lo: u64,
    trace_span_id: u64,
    server_port: u16,
    peer_addr: Option<SocketAddr>,
    started_at: Option<Instant>,
}

/// Extension linking an authorized WebSocket request to its `conn_id` inside `session`.
#[derive(Clone, Copy)]
struct WsConnIdExt(u64);

/// Extension carried by in-process synthetic requests through the single `effect_server` pipeline.
struct SynthRequestExtInner {
    req_id: u64,
    ready_gate: PreparedDeferred<(), ()>,
    on_exit_gate: PreparedDeferred<(), ()>,
    entered_boundary: Arc<AtomicBool>,
}

#[derive(Clone)]
struct SynthRequestExt(Arc<SynthRequestExtInner>);

impl std::ops::Deref for SynthRequestExt {
    type Target = SynthRequestExtInner;
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl SynthRequestExt {
    fn try_clone(&self) -> Self {
        self.clone()
    }
}

/// Validated request-queue parameters for `PreparedServer::with_request_queue`.
#[derive(Clone, Copy)]
struct RequestQueueConfig {
    capacity: NonZeroUsize,
    waiters: usize,
    wait: Duration,
}

/// Validated server configuration parsed fail-closed from `MandrillServerConfig`.
#[derive(Clone)]
struct ServerConfig {
    raw: MandrillServerConfig,
    protocols: HttpProtocols,
    http1_limits: Option<PreparedHttp1Limits>,
    http1_header_timeout: Option<Duration>,
    http2_limits: Option<PreparedHttp2Limits>,
    http2_reset_limits: Option<PreparedHttp2ResetLimits>,
    first_head_timeout: Option<Duration>,
    idle_timeout: Option<Duration>,
    body_frames: NonZeroUsize,
    body_chunk_bytes: NonZeroUsize,
    drain_timeout: Duration,
    response_limits: Option<PreparedResponseLimits>,
    overload_reply: Option<StaticOverloadReply>,
    host_capacity: Option<PreparedHostCapacity>,
    request_queue: Option<RequestQueueConfig>,
    enable_body_channels: bool,
    enable_native_bytes_pool: bool,
    enable_json_writer_pool: bool,
}

impl Default for ServerConfig {
    fn default() -> Self {
        let raw = MandrillServerConfig::defaults();
        Self {
            raw,
            protocols: HttpProtocols::Http1And2,
            http1_limits: None,
            http1_header_timeout: None,
            http2_limits: None,
            http2_reset_limits: None,
            first_head_timeout: None,
            idle_timeout: None,
            body_frames: NonZeroUsize::MIN.saturating_add(63),
            body_chunk_bytes: NonZeroUsize::MIN.saturating_add(65_535),
            drain_timeout: Duration::from_secs(2),
            response_limits: None,
            overload_reply: None,
            host_capacity: None,
            request_queue: None,
            enable_body_channels: false,
            enable_native_bytes_pool: false,
            enable_json_writer_pool: false,
        }
    }
}

const fn parse_bool_u32(val: u32, label: &'static str) -> BridgeResult<bool> {
    match val {
        0 => Ok(false),
        1 => Ok(true),
        _ => Err((MandrillStatus::InvalidConfig, label)),
    }
}

fn parse_nonzero(val: usize, label: &'static str) -> BridgeResult<NonZeroUsize> {
    NonZeroUsize::new(val).ok_or((MandrillStatus::InvalidConfig, label))
}

const fn parse_overload_body(preset: u32) -> BridgeResult<&'static [u8]> {
    match preset {
        0 => Ok(b"Service Unavailable".as_slice()),
        1 => Ok(b"Too Many Requests".as_slice()),
        2 => Ok(b"Server Overloaded".as_slice()),
        3 => Ok(b"".as_slice()),
        _ => Err((MandrillStatus::InvalidConfig, "invalid overload_body_preset")),
    }
}

const fn parse_timeout_ms(
    has: u32,
    ms: u64,
    has_label: &'static str,
    ms_label: &'static str,
) -> BridgeResult<Option<Duration>> {
    match parse_bool_u32(has, has_label) {
        Ok(false) => Ok(None),
        Ok(true) => {
            if ms == 0 {
                Err((MandrillStatus::InvalidConfig, ms_label))
            } else {
                Ok(Some(Duration::from_millis(ms)))
            }
        }
        Err(err) => Err(err),
    }
}

struct HttpLimitsConfig {
    http1_limits: Option<PreparedHttp1Limits>,
    http1_header_timeout: Option<Duration>,
    http2_limits: Option<PreparedHttp2Limits>,
    http2_reset_limits: Option<PreparedHttp2ResetLimits>,
}

fn parse_http_limits_config(
    raw: &MandrillServerConfig,
    protocols: HttpProtocols,
) -> BridgeResult<HttpLimitsConfig> {
    let h1_enabled = !matches!(protocols, HttpProtocols::Http2);
    let h2_enabled = !matches!(protocols, HttpProtocols::Http1);
    let http1_limits = if parse_bool_u32(raw.has_http1_limits, "has_http1_limits must be 0 or 1")? {
        if !h1_enabled {
            return Err((MandrillStatus::InvalidConfig, "HTTP/1 limits require HTTP/1"));
        }
        if raw.http1_max_headers == 0 || raw.http1_read_buffer_bytes < MIN_HTTP1_READ_BUFFER_BYTES {
            return Err((
                MandrillStatus::InvalidConfig,
                "HTTP/1 max_headers >= 1 and read_buffer_bytes >= 8192 required",
            ));
        }
        Some(PreparedHttp1Limits {
            max_headers: raw.http1_max_headers,
            read_buffer_bytes: raw.http1_read_buffer_bytes,
        })
    } else {
        None
    };
    let http1_header_timeout = if parse_bool_u32(
        raw.has_http1_header_timeout,
        "has_http1_header_timeout must be 0 or 1",
    )? {
        if !h1_enabled || raw.http1_header_timeout_ms == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "http1_header_timeout requires HTTP/1 and positive ms",
            ));
        }
        Some(Duration::from_millis(raw.http1_header_timeout_ms))
    } else {
        None
    };
    let http2_limits = if parse_bool_u32(raw.has_http2_limits, "has_http2_limits must be 0 or 1")? {
        if !h2_enabled
            || !(MIN_HTTP2_MAX_FRAME_BYTES..=MAX_HTTP2_MAX_FRAME_BYTES)
                .contains(&raw.http2_max_frame_bytes)
            || i32::try_from(raw.http2_stream_window_bytes).is_err()
            || i32::try_from(raw.http2_connection_window_bytes).is_err()
            || u32::try_from(raw.http2_max_send_buffer_bytes).is_err()
        {
            return Err((MandrillStatus::InvalidConfig, "HTTP/2 limits invalid or incompatible"));
        }
        Some(PreparedHttp2Limits {
            max_header_list_bytes: raw.http2_max_header_list_bytes,
            max_frame_bytes: raw.http2_max_frame_bytes,
            stream_window_bytes: raw.http2_stream_window_bytes,
            connection_window_bytes: raw.http2_connection_window_bytes,
            max_send_buffer_bytes: raw.http2_max_send_buffer_bytes,
        })
    } else {
        None
    };
    let http2_reset_limits = if parse_bool_u32(
        raw.has_http2_reset_limits,
        "has_http2_reset_limits must be 0 or 1",
    )? {
        if !h2_enabled {
            return Err((MandrillStatus::InvalidConfig, "HTTP/2 reset limits require HTTP/2"));
        }
        Some(PreparedHttp2ResetLimits {
            pending_accept_resets: raw.http2_pending_accept_resets,
            local_error_resets: raw.http2_local_error_resets,
        })
    } else {
        None
    };
    Ok(HttpLimitsConfig {
        http1_limits,
        http1_header_timeout,
        http2_limits,
        http2_reset_limits,
    })
}

fn parse_capacity_and_queue_config(
    raw: &MandrillServerConfig,
) -> BridgeResult<(Option<PreparedHostCapacity>, Option<RequestQueueConfig>)> {
    let host_capacity = if parse_bool_u32(raw.has_host_capacity, "has_host_capacity must be 0 or 1")?
    {
        if raw.max_connections == 0
            || raw.requests_per_connection == 0
            || raw.children_per_connection == 0
            || raw.terminal_origins == 0
            || raw.max_connections.checked_mul(raw.requests_per_connection).is_none()
            || u32::try_from(raw.requests_per_connection).is_err()
        {
            return Err((MandrillStatus::InvalidConfig, "invalid explicit host capacity"));
        }
        Some(PreparedHostCapacity {
            connections: raw.max_connections,
            requests_per_connection: raw.requests_per_connection,
            children_per_connection: raw.children_per_connection,
            terminal_origins: raw.terminal_origins,
        })
    } else {
        None
    };
    let request_queue = if parse_bool_u32(raw.has_request_queue, "has_request_queue must be 0 or 1")?
    {
        let cap = parse_nonzero(raw.queue_capacity, "queue_capacity must be >= 1")?;
        if raw.queue_waiters == 0 || raw.queue_wait_ms == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "queue_waiters and queue_wait_ms must be > 0",
            ));
        }
        Some(RequestQueueConfig {
            capacity: cap,
            waiters: raw.queue_waiters,
            wait: Duration::from_millis(raw.queue_wait_ms),
        })
    } else {
        None
    };
    Ok((host_capacity, request_queue))
}

fn parse_response_and_overload(
    raw: &MandrillServerConfig,
) -> BridgeResult<(Option<PreparedResponseLimits>, Option<StaticOverloadReply>)> {
    let response_limits =
        if parse_bool_u32(raw.has_response_limits, "has_response_limits must be 0 or 1")? {
            Some(PreparedResponseLimits {
                head_fields: raw.resp_head_fields,
                head_bytes: raw.resp_head_bytes,
                data_frame_bytes: raw.resp_data_frame_bytes,
                trailer_fields: raw.resp_trailer_fields,
                trailer_bytes: raw.resp_trailer_bytes,
            })
        } else {
            None
        };
    let overload_reply =
        if parse_bool_u32(raw.has_overload_reply, "has_overload_reply must be 0 or 1")? {
            let code = StatusCode::from_u16(raw.overload_status)
                .map_err(|_| (MandrillStatus::InvalidConfig, "invalid overload_status"))?;
            let bs = BodyStatus::new(code)
                .map_err(|_| (MandrillStatus::InvalidConfig, "body-forbidden overload_status"))?;
            Some(StaticOverloadReply::new(bs, parse_overload_body(raw.overload_body_preset)?))
        } else {
            None
        };
    Ok((response_limits, overload_reply))
}

impl ServerConfig {
    fn from_abi(raw: &MandrillServerConfig) -> BridgeResult<Self> {
        let protocols = match raw.protocols {
            0 => HttpProtocols::Http1,
            1 => HttpProtocols::Http2,
            2 => HttpProtocols::Http1And2,
            _ => return Err((MandrillStatus::InvalidConfig, "invalid protocols discriminant")),
        };
        let HttpLimitsConfig {
            http1_limits,
            http1_header_timeout,
            http2_limits,
            http2_reset_limits,
        } = parse_http_limits_config(raw, protocols)?;
        let first_head_timeout = parse_timeout_ms(
            raw.has_first_head_timeout,
            raw.first_head_timeout_ms,
            "has_first_head_timeout must be 0 or 1",
            "first_head_timeout_ms must be > 0",
        )?;
        let idle_timeout = parse_timeout_ms(
            raw.has_idle_timeout,
            raw.idle_timeout_ms,
            "has_idle_timeout must be 0 or 1",
            "idle_timeout_ms must be > 0",
        )?;
        let body_frames = parse_nonzero(raw.body_frames, "body_frames must be >= 1")?;
        let body_chunk_bytes = parse_nonzero(raw.body_chunk_bytes, "body_chunk_bytes must be >= 1")?;
        if raw.drain_timeout_ms == 0 {
            return Err((MandrillStatus::InvalidConfig, "drain_timeout_ms must be > 0"));
        }
        let (response_limits, overload_reply) = parse_response_and_overload(raw)?;
        let (host_capacity, request_queue) = parse_capacity_and_queue_config(raw)?;
        let enable_body_channels =
            parse_bool_u32(raw.enable_body_channels, "enable_body_channels must be 0 or 1")?;
        let enable_native_bytes_pool = parse_bool_u32(
            raw.enable_native_bytes_pool,
            "enable_native_bytes_pool must be 0 or 1",
        )?;
        let enable_json_writer_pool = parse_bool_u32(
            raw.enable_json_writer_pool,
            "enable_json_writer_pool must be 0 or 1",
        )?;
        if (enable_native_bytes_pool || enable_json_writer_pool) && !enable_body_channels {
            return Err((
                MandrillStatus::InvalidConfig,
                "native_bytes_pool and json_writer_pool require enable_body_channels = 1",
            ));
        }
        Ok(Self {
            raw: *raw,
            protocols,
            http1_limits,
            http1_header_timeout,
            http2_limits,
            http2_reset_limits,
            first_head_timeout,
            idle_timeout,
            body_frames,
            body_chunk_bytes,
            drain_timeout: Duration::from_millis(raw.drain_timeout_ms),
            response_limits,
            overload_reply,
            host_capacity,
            request_queue,
            enable_body_channels,
            enable_native_bytes_pool,
            enable_json_writer_pool,
        })
    }
}

/// Validated WebSocket options parsed fail-closed from `MandrillWsOptions`.
#[derive(Clone)]
struct WsConfig {
    read_buffer_bytes: NonZeroUsize,
    write_buffer_bytes: NonZeroUsize,
    max_write_buffer_bytes: NonZeroUsize,
    max_frame_bytes: NonZeroUsize,
    max_message_bytes: NonZeroUsize,
    receive_buffer_bytes: NonZeroUsize,
    close_timeout: Duration,
    accept_unmasked_frames: bool,
    protocols: Vec<String>,
}

impl Default for WsConfig {
    fn default() -> Self {
        Self {
            read_buffer_bytes: NonZeroUsize::MIN.saturating_add(65_535),
            write_buffer_bytes: NonZeroUsize::MIN.saturating_add(65_535),
            max_write_buffer_bytes: NonZeroUsize::MIN.saturating_add(262_143),
            max_frame_bytes: NonZeroUsize::MIN.saturating_add(65_535),
            max_message_bytes: NonZeroUsize::MIN.saturating_add(65_535),
            receive_buffer_bytes: NonZeroUsize::MIN.saturating_add(65_535),
            close_timeout: Duration::from_secs(2),
            accept_unmasked_frames: false,
            protocols: Vec::new(),
        }
    }
}

const fn is_ws_protocol_tchar(b: u8) -> bool {
    b.is_ascii_alphanumeric()
        || matches!(
            b,
            b'!' | b'#'
                | b'$'
                | b'%'
                | b'&'
                | b'\''
                | b'*'
                | b'+'
                | b'-'
                | b'.'
                | b'^'
                | b'_'
                | b'`'
                | b'|'
                | b'~'
        )
}

fn http_version_str(version: Version) -> &'static str {
    if version == Version::HTTP_09 {
        "HTTP/0.9"
    } else if version == Version::HTTP_10 {
        "HTTP/1.0"
    } else if version == Version::HTTP_2 {
        "HTTP/2.0"
    } else if version == Version::HTTP_3 {
        "HTTP/3.0"
    } else {
        "HTTP/1.1"
    }
}

/// Await `deferred` synchronously under a regional `PreparedTokioClock` deadline strictly
/// via typed `Effect` execution (`effect_try_future!` + `MandrillRuntimeEnv::block_on_framed`).
fn await_deferred_bounded<A, E>(
    env: &Arc<MandrillRuntimeEnv>,
    deferred: &Deferred<A, E>,
    limit: Duration,
) -> Result<Exit<A, E>, MandrillStatus>
where
    A: Send + 'static,
    E: Send + 'static,
{
    if env.cancellation.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    let sleep = env.prepared_clock.reserve_sleep(limit).map_err(|e| map_clock_err(&e))?;
    let wait_cancel = env.cancellation.try_clone().map_err(map_memory_status)?;
    let timer_cancel = env.cancellation.try_clone().map_err(map_memory_status)?;
    let target = deferred.clone();
    let rt_env = Arc::clone(env);
    let eff: Effect<Exit<A, E>, MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
        once;
        body: move |_cancel| async move {
            await_with_prepared_timeout(rt_env.await_deferred(&target, wait_cancel), sleep, timer_cancel).await
        },
        on_error: core::convert::identity,
    };
    match env.block_on_framed(&eff).map_err(map_memory_status)? {
        Exit::Success(inner_exit) => Ok(inner_exit),
        Exit::Fail(st) => Err(st),
        Exit::Interrupted => Err(MandrillStatus::Cancelled),
        Exit::Die(_) | Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
    }
}

/// Await a regional `PreparedDeferred<(), ()>` synchronously under a `PreparedTokioClock` deadline
/// strictly via typed `Effect` execution (`effect_try_future!` + `MandrillRuntimeEnv::block_on_framed`).
fn await_prepared_deferred_bounded(
    env: &Arc<MandrillRuntimeEnv>,
    deferred: &PreparedDeferred<(), ()>,
    limit: Duration,
) -> Result<(), MandrillStatus> {
    if env.cancellation.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    let wait = deferred.wait().map_err(map_memory_status)?;
    let sleep = env
        .prepared_clock
        .reserve_sleep(limit)
        .map_err(|e| map_clock_err(&e))?;
    let timer_cancel = env.cancellation.try_clone().map_err(map_memory_status)?;
    let eff: Effect<(), MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
        once;
        body: move |_cancel| async move {
            await_with_prepared_timeout(wait, sleep, timer_cancel).await
        },
        on_error: core::convert::identity,
    };
    match env.block_on_framed(&eff).map_err(map_memory_status)? {
        Exit::Success(()) => Ok(()),
        Exit::Fail(st) => Err(st),
        Exit::Interrupted => Err(MandrillStatus::Cancelled),
        Exit::Die(_) | Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
    }
}

impl WsConfig {
    fn from_abi(raw: &MandrillWsOptions, protocols: &[&str]) -> BridgeResult<Self> {
        let read_buffer_bytes = parse_nonzero(raw.read_buffer_bytes, "read_buffer_bytes must be >= 1")?;
        let write_buffer_bytes =
            parse_nonzero(raw.write_buffer_bytes, "write_buffer_bytes must be >= 1")?;
        let max_write_buffer_bytes =
            parse_nonzero(raw.max_write_buffer_bytes, "max_write_buffer_bytes must be >= 1")?;
        if max_write_buffer_bytes.get() <= write_buffer_bytes.get() {
            return Err((
                MandrillStatus::InvalidConfig,
                "max_write_buffer_bytes must exceed write_buffer_bytes",
            ));
        }
        let max_frame_bytes = parse_nonzero(raw.max_frame_bytes, "max_frame_bytes must be >= 1")?;
        let max_message_bytes =
            parse_nonzero(raw.max_message_bytes, "max_message_bytes must be >= 1")?;
        let receive_buffer_bytes =
            parse_nonzero(raw.receive_buffer_bytes, "receive_buffer_bytes must be >= 1")?;
        if raw.close_timeout_ms == 0 {
            return Err((MandrillStatus::InvalidConfig, "close_timeout_ms must be > 0"));
        }
        let accept_unmasked_frames = parse_bool_u32(
            raw.accept_unmasked_frames,
            "accept_unmasked_frames must be 0 or 1",
        )?;
        let mut owned = Vec::with_capacity(protocols.len());
        for &proto in protocols {
            if proto.is_empty() || !proto.bytes().all(is_ws_protocol_tchar) {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "WebSocket subprotocol must be a non-empty RFC 6455 / RFC 9110 token",
                ));
            }
            owned.push(proto.to_owned());
        }
        Ok(Self {
            read_buffer_bytes,
            write_buffer_bytes,
            max_write_buffer_bytes,
            max_frame_bytes,
            max_message_bytes,
            receive_buffer_bytes,
            close_timeout: Duration::from_millis(raw.close_timeout_ms),
            accept_unmasked_frames,
            protocols: owned,
        })
    }

    fn max_protocol_bytes(&self) -> usize {
        self.protocols.iter().map(String::len).max().unwrap_or(32).max(32)
    }
}

/// Validate and convert `MandrillMultipartPolicy` into `effect_server::MultipartPolicy`.
pub fn parse_multipart_policy(raw: &MandrillMultipartPolicy) -> BridgeResult<MultipartPolicy> {
    Ok(MultipartPolicy {
        body: BodyLimit::new(parse_nonzero(raw.body_bytes, "multipart body_bytes >= 1")?),
        part_bytes: parse_nonzero(raw.part_bytes, "multipart part_bytes >= 1")?,
        header_bytes: parse_nonzero(raw.header_bytes, "multipart header_bytes >= 1")?,
        max_headers: parse_nonzero(raw.max_headers, "multipart max_headers >= 1")?,
        parts: parse_nonzero(raw.parts, "multipart parts >= 1")?,
        field_bytes: parse_nonzero(raw.field_bytes, "multipart field_bytes >= 1")?,
        memory_bytes: parse_nonzero(raw.memory_bytes, "multipart memory_bytes >= 1")?,
    })
}

/// Validate and convert `MandrillSsePolicy` into `effect_server::SsePolicy`.
pub fn parse_sse_policy(raw: &MandrillSsePolicy) -> BridgeResult<SsePolicy> {
    Ok(SsePolicy {
        frame_bytes: parse_nonzero(raw.frame_bytes, "SSE frame_bytes >= 1")?,
        cursor_bytes: parse_nonzero(raw.cursor_bytes, "SSE cursor_bytes >= 1")?,
    })
}

#[derive(Clone)]
struct RegisteredRoute {
    route_id: u32,
    flags: u32,
    name: String,
    pattern: Arc<str>,
    method: String,
    capture_names: Vec<String>,
    segments: Vec<RouteSegment>,
}

#[derive(Clone)]
enum RouteSegment {
    Literal(String),
    Capture(String),
    CatchAll(String),
}

impl RegisteredRoute {
    fn parse(
        route_id: u32,
        flags: u32,
        name: &str,
        pattern: &str,
        method: &str,
    ) -> BridgeResult<Self> {
        if name.is_empty() || !pattern.starts_with('/') {
            return Err((
                MandrillStatus::InvalidArg,
                "route name must be non-empty and pattern must start with '/'",
            ));
        }
        let _methods = parse_method_set(method)?;
        let (segments, capture_names) = parse_route_segments(pattern)?;
        if (flags & MANDRILL_ROUTE_FLAG_WEBSOCKET) != 0 && !capture_names.is_empty() {
            return Err((
                MandrillStatus::InvalidConfig,
                "WebSocket routes require a literal path without captures",
            ));
        }
        let _validated = Self::build_effect_route(&segments)?;
        Ok(Self {
            route_id,
            flags,
            name: name.to_owned(),
            pattern: Arc::from(pattern),
            method: method.to_owned(),
            capture_names,
            segments,
        })
    }

    fn literal_path(&self) -> String {
        if self.segments.is_empty() {
            return String::from("/");
        }
        let mut out = String::new();
        for seg in &self.segments {
            if let RouteSegment::Literal(lit) = seg {
                out.push('/');
                out.push_str(lit);
            }
        }
        if out.is_empty() {
            out.push('/');
        }
        out
    }

    fn build_effect_route(segments: &[RouteSegment]) -> BridgeResult<Route<Vec<String>>> {
        let mut r: Route<Vec<String>> = route! { literal("/") }
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid route root"))?
            .project(|()| Ok(Vec::new()), |_| Ok(String::from("/")));
        for seg in segments {
            r = match seg {
                RouteSegment::Literal(lit) => {
                    if lit.len() < 255 {
                        let mut buf = StackFmt::<256>::new();
                        let _ = write!(buf, "/{lit}");
                        route! { prefix(r), literal(buf.as_str()) }
                            .map_err(|_| (MandrillStatus::InvalidArg, "invalid literal route segment"))?
                    } else {
                        let mut slash = String::with_capacity(1 + lit.len());
                        slash.push('/');
                        slash.push_str(lit);
                        route! { prefix(r), literal(&slash) }
                            .map_err(|_| (MandrillStatus::InvalidArg, "invalid literal route segment"))?
                    }
                }
                RouteSegment::Capture(cap) => route! { prefix(r), capture(cap, string_scalar()) }
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid route capture name"))?
                    .project(
                        |(mut v, val)| {
                            v.push(val);
                            Ok(v)
                        },
                        |_| Ok(String::new()),
                    ),
                RouteSegment::CatchAll(rest) => route! { prefix(r), catch_all(rest) }
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid catch-all capture"))?
                    .project(
                        |(mut v, val)| {
                            v.push(val);
                            Ok(v)
                        },
                        |_| Ok(String::new()),
                    ),
            };
        }
        Ok(r)
    }

    fn build_effect_route_trailing_slash(
        segments: &[RouteSegment],
    ) -> BridgeResult<Route<Vec<String>>> {
        let bare = Self::build_effect_route(segments)?;
        route! { prefix(bare), literal("/") }
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid trailing slash route"))
    }

    fn reverse_path(&self, params: &[(&str, &str)]) -> BridgeResult<String> {
        if self.segments.is_empty() {
            return Ok(String::from("/"));
        }
        let mut out = String::new();
        for seg in &self.segments {
            match seg {
                RouteSegment::Literal(lit) => {
                    out.push('/');
                    out.push_str(lit);
                }
                RouteSegment::Capture(name) => {
                    let val = params
                        .iter()
                        .find(|(k, _)| k == name)
                        .map(|(_, v)| *v)
                        .ok_or((MandrillStatus::InvalidArg, "missing required route capture"))?;
                    let enc = encode_url_part(0, val)
                        .map_err(|st| (st, "route capture encoding failed"))?;
                    out.push('/');
                    out.push_str(&enc);
                }
                RouteSegment::CatchAll(name) => {
                    let val = params.iter().find(|(k, _)| k == name).map_or("", |(_, v)| *v);
                    for part in val.split('/').filter(|s| !s.is_empty()) {
                        let enc = encode_url_part(0, part)
                            .map_err(|st| (st, "catch-all capture encoding failed"))?;
                        out.push('/');
                        out.push_str(&enc);
                    }
                }
            }
        }
        if out.is_empty() {
            out.push('/');
        }
        Ok(out)
    }
}

fn parse_route_segments(pattern: &str) -> BridgeResult<(Vec<RouteSegment>, Vec<String>)> {
    let mut segments = Vec::new();
    let mut capture_names = Vec::new();
    for raw in pattern.split('/').filter(|s| !s.is_empty()) {
        if let Some(inner) = raw.strip_prefix('{').and_then(|s| s.strip_suffix('}')) {
            if let Some(rest) = inner.strip_prefix('*') {
                if rest.is_empty() {
                    return Err((MandrillStatus::InvalidArg, "empty catch-all capture name"));
                }
                capture_names.push(rest.to_owned());
                segments.push(RouteSegment::CatchAll(rest.to_owned()));
            } else {
                if inner.is_empty() {
                    return Err((MandrillStatus::InvalidArg, "empty capture name"));
                }
                capture_names.push(inner.to_owned());
                segments.push(RouteSegment::Capture(inner.to_owned()));
            }
        } else if let Some(rest) = raw.strip_prefix('*') {
            if rest.is_empty() {
                return Err((MandrillStatus::InvalidArg, "empty catch-all capture name"));
            }
            capture_names.push(rest.to_owned());
            segments.push(RouteSegment::CatchAll(rest.to_owned()));
        } else {
            segments.push(RouteSegment::Literal(raw.to_owned()));
        }
    }
    Ok((segments, capture_names))
}

fn parse_method_set(method: &str) -> BridgeResult<HttpMethodSet> {
    let trimmed = method.trim();
    if trimmed.is_empty() || trimmed == "*" || trimmed.eq_ignore_ascii_case("ANY") {
        return HttpMethodSet::new(vec![
            Method::GET,
            Method::HEAD,
            Method::POST,
            Method::PUT,
            Method::DELETE,
            Method::PATCH,
            Method::OPTIONS,
        ])
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid method set"));
    }
    let parsed = Method::from_str(&trimmed.to_ascii_uppercase())
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid HTTP method"))?;
    let mut methods = vec![parsed.clone()];
    if parsed == Method::GET {
        methods.push(Method::HEAD);
    }
    HttpMethodSet::new(methods).map_err(|_| (MandrillStatus::InvalidArg, "invalid method set"))
}

#[derive(Clone)]
struct PipelineStage {
    phase: MandrillPipelinePhase,
    order: u32,
    key: String,
    value: String,
}

enum StreamItem {
    Data(Bytes),
    Trailers(HeaderMap),
}

enum OutboundWsCmd {
    Text(String),
    Binary(Vec<u8>),
    Close(u16, String),
}

enum ClResponse {
    Bytes {
        status: StatusCode,
        headers: Vec<(String, String)>,
        content_type: String,
        body: Bytes,
        trailers: HeaderMap,
        cookies: Vec<HeaderValue>,
    },
    Stream {
        status: StatusCode,
        flags: u16,
        headers: Vec<(String, String)>,
        content_type: String,
        rx: AsyncQueue<StreamItem>,
    },
    File {
        path: PathBuf,
        opened_file: Option<std::fs::File>,
        content_type: String,
        headers: Vec<(String, String)>,
    },
}

struct ActiveHttpRequest {
    request_id: u64,
    route_id: u32,
    method: String,
    path: String,
    query: String,
    csp_nonce: String,
    locale_tag: String,
    trace_hi: u64,
    trace_lo: u64,
    headers: Vec<(String, String)>,
    captures: Vec<(String, String)>,
    body: Vec<u8>,
    server_port: u16,
    is_websocket: bool,
    secure_transport: bool,
    remote_addr: String,
    protocol: String,
    responder: Option<Deferred<ClResponse, MandrillStatus>>,
}

struct SettledSyntheticResponse {
    status: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

/// Complete `EffectEnvironment` for `effect_server::PreparedServer` when `effect_otel` is inactive.
#[derive(EffectEnvironment)]
#[effect_environment(
    request = request,
    tokio = self.tasks.runtime().handle(),
    server_error(error = HttpBridgeError, map = HttpBridgeError::Server),
    cancellation = cancellation,
    task_spawner(provider = TokioTasks, get = tasks),
    blocking_executor(provider = TokioBlocking, get = blocking),
    clock(provider = TokioClock, get = clock),
    logger = logger,
    tracer = tracer,
)]
struct ServerEnv {
    cancellation: Cancellation,
    tasks: TokioTasks,
    blocking: TokioBlocking,
    clock: TokioClock,
    logger: Logger,
    tracer: Tracer,
    request: Request,
}

/// Complete `EffectEnvironment` with `HasOtel` + `HasTracer` + `HasLogger` for composing
/// `effect_otel::server::RequestHooks` (`otel! { install_request_hooks; ... }`) onto `PreparedServer`.
#[derive(EffectEnvironment)]
#[effect_environment(
    request = request,
    tokio = self.tasks.runtime().handle(),
    server_error(error = HttpBridgeError, map = HttpBridgeError::Server),
    cancellation = cancellation,
    task_spawner(provider = TokioTasks, get = tasks),
    blocking_executor(provider = TokioBlocking, get = blocking),
    clock(provider = TokioClock, get = clock),
    logger = logger,
    tracer = tracer,
    otel = otel,
)]
struct OtelServerEnv {
    cancellation: Cancellation,
    tasks: TokioTasks,
    blocking: TokioBlocking,
    clock: TokioClock,
    logger: Logger,
    tracer: Tracer,
    otel: OtelBackend,
    request: Request,
}

/// Unified capability trait implemented by both [`ServerEnv`] and [`OtelServerEnv`]
/// so one single `effect_server` router/endpoint/WS/host pipeline drives both.
trait HttpServerEnv:
    Sized
    + HasRequest
    + HasTokio
    + effect_server::HasServerError<Error = HttpBridgeError>
    + effect::HasCancellation
    + effect::HasTaskSpawner
    + effect::HasBlockingExecutor
    + effect::HasClock
    + effect::HasTracer
    + effect::HasLogger
    + Send
    + Sync
    + 'static
{
    type Context: Send + Sync + 'static;

    fn build_env(
        rt_env: &Arc<MandrillRuntimeEnv>,
        req: Request,
        ctx: &Self::Context,
    ) -> Result<Arc<Self>, MemoryError>;

    fn install_otel_hooks(
        _mem: &PreparedMemory<'static>,
        _storage: &EffectConstruction<Self, HttpBridgeError>,
        srv: Server<HttpBridgeError, Self>,
        _propagation: Option<Propagation>,
        _core: &Arc<SharedServerCore>,
        _obs_cfg: Option<(String, u32)>,
    ) -> BridgeResult<Server<HttpBridgeError, Self>> {
        Ok(srv)
    }

    fn wrap_phase_span<A: Send + 'static>(
        _storage: Option<&EffectConstruction<Self, HttpBridgeError>>,
        _phase: RequestPhase,
        _attrs: Arc<[KeyValue]>,
        program: Effect<A, HttpBridgeError, Self>,
    ) -> Effect<A, HttpBridgeError, Self> {
        program
    }
}

impl HttpServerEnv for ServerEnv {
    type Context = ();

    fn build_env(
        rt_env: &Arc<MandrillRuntimeEnv>,
        req: Request,
        _ctx: &Self::Context,
    ) -> Result<Arc<Self>, MemoryError> {
        Ok(Arc::new(Self {
            cancellation: req.cancellation().try_clone()?,
            tasks: rt_env.tasks.try_clone()?,
            blocking: rt_env.blocking.try_clone()?,
            clock: rt_env.clock.try_clone()?,
            logger: rt_env.logger.try_clone()?,
            tracer: rt_env.tracer.try_clone()?,
            request: req,
        }))
    }
}

impl HttpServerEnv for OtelServerEnv {
    type Context = (OtelBackend, Tracer);

    fn build_env(
        rt_env: &Arc<MandrillRuntimeEnv>,
        req: Request,
        ctx: &Self::Context,
    ) -> Result<Arc<Self>, MemoryError> {
        Ok(Arc::new(Self {
            cancellation: req.cancellation().try_clone()?,
            tasks: rt_env.tasks.try_clone()?,
            blocking: rt_env.blocking.try_clone()?,
            clock: rt_env.clock.try_clone()?,
            logger: rt_env.logger.try_clone()?,
            tracer: ctx.1.try_clone()?,
            otel: ctx.0.try_clone()?,
            request: req,
        }))
    }

    fn install_otel_hooks(
        mem: &PreparedMemory<'static>,
        storage: &EffectConstruction<Self, HttpBridgeError>,
        srv: Server<HttpBridgeError, Self>,
        propagation: Option<Propagation>,
        core: &Arc<SharedServerCore>,
        obs_cfg: Option<(String, u32)>,
    ) -> BridgeResult<Server<HttpBridgeError, Self>> {
        if let Some(prop) = propagation {
            install_otel_server_hooks(mem, storage, srv, prop, Arc::clone(core), obs_cfg)
        } else {
            Ok(srv)
        }
    }

    fn wrap_phase_span<A: Send + 'static>(
        storage: Option<&EffectConstruction<Self, HttpBridgeError>>,
        phase: RequestPhase,
        attrs: Arc<[KeyValue]>,
        program: Effect<A, HttpBridgeError, Self>,
    ) -> Effect<A, HttpBridgeError, Self> {
        match storage {
            Some(s) => phase_span_in(s, phase, "effect_server::pipeline", attrs, program),
            None => program,
        }
    }
}

struct LiveServer {
    host: ServerHost,
    mounted_router: AxumRouter,
    routes_version: u64,
    extra_routes_version: u64,
    otel_active: bool,
    port: u16,
    listen_addr: SocketAddr,
    max_conns: u64,
    is_live: bool,
    synth_dispatched: usize,
    synth_max_dispatches: usize,
    stop_signal: Cancellation,
    join_handle: Option<TrackedTask>,
}

struct SharedServerCore {
    env: Arc<MandrillRuntimeEnv>,
    server_alloc: Option<RegionAllocator<'static>>,
    otel: Arc<OtelState>,
    server_config: MetadataLock<ServerConfig>,
    ws_config: MetadataLock<WsConfig>,
    multipart_policy: MetadataLock<Option<MultipartPolicy>>,
    sse_policy: MetadataLock<Option<SsePolicy>>,
    routes: RegionalVec<RegisteredRoute>,
    route_validators: RegionalMap<u32, ResourceValidators>,
    stages: RegionalVec<PipelineStage>,
    on_exit_log: RegionalVec<OnExitRecord>,
    on_exit_count: AtomicU64,
    routes_version: AtomicU64,
    web_hooks: MetadataLock<Option<Arc<dyn WebRequestHooks>>>,
    active_requests: RegionalHandleTable<ActiveHttpRequest>,
    active_streams: RegionalHandleTable<AsyncQueue<StreamItem>>,
    active_ws: RegionalHandleTable<AsyncQueue<OutboundWsCmd>>,
    synthetic_responses: RegionalHandleTable<SettledSyntheticResponse>,
    synthetic_pending: RegionalHandleTable<PreparedDeferred<(), ()>>,
    synthetic_tasks: RegionalHandleTable<TrackedTask>,
    next_req_id: AtomicU64,
    bound_port: AtomicU64,
    in_flight_requests: AtomicU64,
    ws_active_conns: AtomicU64,
    shutting_down: AtomicBool,
}

struct WsPreparedBundle {
    metadata: WebSocketMetadataMemory,
    memory: WebSocketMemory,
    upgrades: WebSocketUpgradeMemory,
    config: WsConfig,
}

struct PreparedHostScope<R: HttpServerEnv> {
    storage: EffectConstruction<R, HttpBridgeError>,
    execution: PreparedScopedExecution<HttpBridgeError>,
    server_frames: RunFrames,
    result_frames: FramePool<'static>,
    cleanup: PreparedCleanupConfig<HttpBridgeError>,
    capacity: PreparedHostCapacity,
    controls: PreparedRequestControlCapacity,
    synth_max_dispatches: usize,
    ws: Option<WsPreparedBundle>,
}

fn has_matching_bare_route(routes: &[RegisteredRoute], reg: &RegisteredRoute, prefix: &[RouteSegment]) -> bool {
    routes.iter().any(|other| {
        other.route_id != reg.route_id
            && other.segments.len() == prefix.len()
            && other.segments.iter().zip(prefix).all(|(a, b)| match (a, b) {
                (RouteSegment::Literal(x), RouteSegment::Literal(y)) => x == y,
                (RouteSegment::Capture(_), RouteSegment::Capture(_))
                | (RouteSegment::CatchAll(_), RouteSegment::CatchAll(_)) => true,
                (RouteSegment::Literal(_), RouteSegment::Capture(_) | RouteSegment::CatchAll(_))
                | (RouteSegment::Capture(_), RouteSegment::Literal(_) | RouteSegment::CatchAll(_))
                | (RouteSegment::CatchAll(_), RouteSegment::Literal(_) | RouteSegment::Capture(_)) => false,
            })
    })
}

fn parse_unix_secs_time(secs: i64) -> SystemTime {
    if secs >= 0 {
        UNIX_EPOCH + Duration::from_secs(secs.unsigned_abs())
    } else {
        UNIX_EPOCH
            .checked_sub(Duration::from_secs(secs.unsigned_abs()))
            .unwrap_or(UNIX_EPOCH)
    }
}

fn evaluate_validators_short_circuit(
    core: &SharedServerCore,
    validators: &ResourceValidators,
    method: &Method,
    headers: &HeaderMap,
) -> Option<http::Response<Body>> {
    match validators.evaluate_headers(method, headers) {
        Ok(ConditionalOutcome::Proceed) => None,
        Ok(ConditionalOutcome::NotModified) => {
            core.env.otel_emit_borrowed(
                LogLevel::Debug,
                "effect_server::validators",
                "http.precondition.not_modified",
                &[("status", SinkFieldValue::I64(304))],
            );
            let mut resp = http::Response::new(Body::empty());
            *resp.status_mut() = StatusCode::NOT_MODIFIED;
            validators.write(resp.headers_mut());
            Some(resp)
        }
        Ok(ConditionalOutcome::PreconditionFailed) => {
            let mut resp = http::Response::new(Body::empty());
            *resp.status_mut() = StatusCode::PRECONDITION_FAILED;
            validators.write(resp.headers_mut());
            Some(resp)
        }
        Err(_) => Some(build_native_bytes_response(
            StatusCode::BAD_REQUEST,
            &[],
            "text/plain",
            Bytes::from_static(b"malformed precondition header"),
        )),
    }
}

enum StreamStep {
    Data(Bytes),
    Trailers(HeaderMap),
    Disconnected,
    Eof,
}

enum ResolvedFileReply {
    LivePath(PathBuf),
    Buffered {
        status_code: StatusCode,
        length: u64,
        start: u64,
        end: u64,
        partial: bool,
        body: Bytes,
    },
    Unsatisfiable {
        length: u64,
    },
    BadRange,
    IoError,
}

struct ActiveRequestBuildArgs<'a> {
    req_id: u64,
    route_id: u32,
    req: &'a Request,
    meta: RequestMetaExt,
    captures: Vec<(String, String)>,
    body: Vec<u8>,
    is_websocket: bool,
    is_synthetic: bool,
    responder: Deferred<ClResponse, MandrillStatus>,
}

type StagedRequestDispatch = Result<
    (
        u64,
        MandrillEvent,
        Deferred<ClResponse, MandrillStatus>,
        Option<SynthRequestExt>,
        Option<crate::event_ring::InFlightGuard>,
    ),
    StatusCode,
>;

impl SharedServerCore {
    const fn require_alloc(&self) -> BridgeResult<&RegionAllocator<'static>> {
        match self.server_alloc.as_ref() {
            Some(alloc) => Ok(alloc),
            None => Err((MandrillStatus::SubsystemDisabled, "server partition disabled")),
        }
    }

    fn snapshot_stages(&self, phase: MandrillPipelinePhase) -> Vec<PipelineStage> {
        self.stages.with_slice(|list| {
            let mut filtered: Vec<PipelineStage> =
                list.iter().filter(|s| s.phase == phase).cloned().collect();
            filtered.sort_by_key(|s| s.order);
            filtered
        })
    }

    fn route_pattern_for(&self, route_id: u32) -> Option<Arc<str>> {
        if route_id == 0 {
            return None;
        }
        self.routes.with_slice(|list| {
            list.iter()
                .find(|r| r.route_id == route_id)
                .map(|r| Arc::clone(&r.pattern))
        })
    }

    fn record_matched_route_on_request(&self, req: &Request, route_id: u32) {
        if let Some(pattern) = self.route_pattern_for(route_id) {
            record_http_route_shared(req, pattern);
        } else {
            record_http_route(req, "/*");
        }
    }

    fn resolve_validators(&self, route_id: u32) -> Option<ResourceValidators> {
        if let Some(v) = self
            .route_validators
            .get_with(&route_id, Clone::clone)
            .or_else(|| self.route_validators.get_with(&0, Clone::clone))
        {
            return Some(v);
        }
        let stages = self.snapshot_stages(MandrillPipelinePhase::Preconditions);
        if stages.is_empty() {
            return None;
        }
        let mut exists = true;
        let mut etag = None;
        let mut last_modified = None;
        for st in stages {
            if st.key.eq_ignore_ascii_case("etag") {
                etag = st.value.parse::<ETag>().ok();
            } else if st.key.eq_ignore_ascii_case("last-modified")
                && let Ok(secs) = st.value.parse::<i64>()
            {
                last_modified = Some(parse_unix_secs_time(secs));
            } else if st.key.eq_ignore_ascii_case("exists") {
                exists = !st.value.eq_ignore_ascii_case("false");
            }
        }
        if etag.is_some() || last_modified.is_some() || !exists {
            Some(ResourceValidators {
                exists,
                etag,
                last_modified,
            })
        } else {
            None
        }
    }

    fn apply_before_stages(&self, headers: &mut HeaderMap) -> (String, String, u64, u64, u64) {
        for stage in self.snapshot_stages(MandrillPipelinePhase::Before) {
            if let (Ok(name), Ok(val)) = (
                HeaderName::from_bytes(stage.key.as_bytes()),
                HeaderValue::from_str(&stage.value),
            ) {
                headers.insert(name, val);
            }
        }
        let (trace_hi, trace_lo, trace_span_id) = headers
            .get("traceparent")
            .and_then(|v| v.to_str().ok())
            .and_then(crate::otel::parse_traceparent_ids)
            .map_or((0, 0, 0), |(hi, lo, sid, _)| (hi, lo, sid));
        let hook = self.web_hooks.with(|v| v.clone());
        let (nonce, locale) = hook.map_or_else(
            || (String::new(), String::new()),
            |h| h.prepare_request(headers),
        );
        (nonce, locale, trace_hi, trace_lo, trace_span_id)
    }

    fn apply_after_stages(&self, ctx: &WebResponseContext<'_>, response: &mut http::Response<Body>) {
        if let Some(h) = self.web_hooks.with(|v| v.clone()) {
            h.apply_response_headers(ctx, response);
        }
        for stage in self.snapshot_stages(MandrillPipelinePhase::After) {
            if let (Ok(name), Ok(val)) = (
                HeaderName::from_bytes(stage.key.as_bytes()),
                HeaderValue::from_str(&stage.value),
            ) {
                response.headers_mut().insert(name, val);
            }
        }
    }

    fn resolve_secure_transport(&self, peer: Option<SocketAddr>, headers: &HeaderMap) -> bool {
        self.web_hooks
            .with(|v| v.clone())
            .is_some_and(|h| h.resolve_secure_transport(peer, headers))
    }

    fn record_on_exit(
        &self,
        method: &'static str,
        path: RouteTemplate,
        outcome: &'static str,
        body_outcome: &'static str,
        committed: bool,
    ) {
        let stage_keys: Vec<String> = self
            .snapshot_stages(MandrillPipelinePhase::OnExit)
            .into_iter()
            .map(|s| s.key)
            .collect();
        self.on_exit_count.fetch_add(1, Ordering::Relaxed);
        let Ok(alloc) = self.require_alloc() else {
            return;
        };
        let record = OnExitRecord {
            method,
            path,
            outcome,
            body_outcome,
            committed,
            stage_keys,
        };
        let cap = self.env.handle_capacity();
        if self
            .on_exit_log
            .push_in(alloc, cap, record.clone(), "on_exit_log")
            .is_err()
        {
            self.on_exit_log.with_mut_slice(|slice| {
                if !slice.is_empty() {
                    slice.rotate_left(1);
                    if let Some(last) = slice.last_mut() {
                        *last = record;
                    }
                }
            });
        }
    }

    fn effective_max_body_bytes(&self) -> usize {
        self.web_hooks
            .with(|slot| slot.as_ref().map(|h| h.max_body_bytes()))
            .filter(|&n| n > 0)
            .unwrap_or(DEFAULT_HTTP_MAX_BODY_BYTES)
    }

    fn mount_ws_route<R: HttpServerEnv>(
        self: &Arc<Self>,
        r: Router<HttpBridgeError, R>,
        reg: &RegisteredRoute,
        scope: &PreparedHostScope<R>,
    ) -> BridgeResult<Router<HttpBridgeError, R>> {
        let ws = scope.ws.as_ref().ok_or((
            MandrillStatus::InternalDefect,
            "WebSocket regional bundle missing for WebSocket route",
        ))?;
        let protocols = ws
            .metadata
            .protocols(ws.config.protocols.iter().map(String::as_str))
            .map_err(|e| (map_memory_status(e), "WebSocket subprotocol pool exhausted"))?;
        let ws_opts = WebSocketOptions {
            read_buffer_bytes: ws.config.read_buffer_bytes,
            write_buffer_bytes: ws.config.write_buffer_bytes,
            max_write_buffer_bytes: ws.config.max_write_buffer_bytes,
            max_frame_bytes: ws.config.max_frame_bytes,
            limits: WebSocketLimits {
                max_message_bytes: ws.config.max_message_bytes,
                receive_buffer_bytes: ws.config.receive_buffer_bytes,
                close_timeout: ws.config.close_timeout,
            },
            protocols,
            accept_unmasked_frames: ws.config.accept_unmasked_frames,
        };
        let resources = effect::websocket::WebSocketResources {
            storage: &scope.storage,
            cleanup: &scope.cleanup,
            memory: &ws.memory,
            execution: &scope.execution,
        };
        let auth_core = Arc::clone(self);
        let route_id = reg.route_id;
        let auth_storage = scope.storage.try_clone().ok();
        let policy = WebSocketPolicy::new(
            &resources,
            &ws.upgrades,
            ws_opts,
            move |req: Request| {
                let st = auth_storage.as_ref().and_then(|s| s.try_clone().ok());
                R::wrap_phase_span(
                    st.as_ref(),
                    RequestPhase::Auth,
                    Arc::from([KeyValue::new("ws.upgrade", true)]),
                    authorize_ws_request::<R>(&auth_core, req, route_id),
                )
            },
            HttpBridgeError::WebSocket,
            HttpBridgeError::Server,
        )
        .map_err(|err| map_server_config_error(&err))?;
        let sess_core = Arc::clone(self);
        let literal = reg.literal_path();
        router! {
            source: r,
            websocket(&literal, policy, move |socket: ResourceValue<WebSocketConnection>| {
                drive_effect_ws_session::<R>(Arc::clone(&sess_core), &socket)
            });
        }
        .map_err(|err| map_server_config_error(&err))
    }

    fn mount_http_route<R: HttpServerEnv>(
        self: &Arc<Self>,
        mut r: Router<HttpBridgeError, R>,
        routes: &[RegisteredRoute],
        reg: &RegisteredRoute,
        phase_storage: Option<&EffectConstruction<R, HttpBridgeError>>,
    ) -> BridgeResult<Router<HttpBridgeError, R>> {
        let method_set = parse_method_set(&reg.method)?;
        let eff_route = RegisteredRoute::build_effect_route(&reg.segments)?;
        let core = Arc::clone(self);
        let route_id = reg.route_id;
        let cap_names = Arc::new(reg.capture_names.clone());
        let st_main = phase_storage.and_then(|s| s.try_clone().ok());
        r = router! {
            source: r,
            methods(method_set.clone(), eff_route, move |vals: Vec<String>| {
                let pairs: Vec<(String, String)> = cap_names.iter().cloned().zip(vals).collect();
                make_cl_endpoint::<R>(
                    Arc::clone(&core),
                    route_id,
                    pairs,
                    st_main.as_ref().and_then(|s| s.try_clone().ok()),
                )
            }),
        }
        .map_err(|err| map_server_config_error(&err))?;
        if (reg.flags & MANDRILL_ROUTE_FLAG_TRAVERSE) == 0 {
            return Ok(r);
        }
        self.mount_traverse_variants(r, routes, reg, method_set, phase_storage)
    }

    fn mount_traverse_variants<R: HttpServerEnv>(
        self: &Arc<Self>,
        mut r: Router<HttpBridgeError, R>,
        routes: &[RegisteredRoute],
        reg: &RegisteredRoute,
        method_set: HttpMethodSet,
        phase_storage: Option<&EffectConstruction<R, HttpBridgeError>>,
    ) -> BridgeResult<Router<HttpBridgeError, R>> {
        let route_id = reg.route_id;
        if let Some((RouteSegment::CatchAll(tail_name), prefix_segs)) = reg.segments.split_last() {
            if !has_matching_bare_route(routes, reg, prefix_segs) && !prefix_segs.is_empty() {
                for variant in [
                    RegisteredRoute::build_effect_route(prefix_segs),
                    RegisteredRoute::build_effect_route_trailing_slash(prefix_segs),
                ]
                .into_iter()
                .flatten()
                {
                    let core = Arc::clone(self);
                    let cap_names = Arc::new(reg.capture_names.clone());
                    let tail = tail_name.clone();
                    let st_var = phase_storage.and_then(|s| s.try_clone().ok());
                    r = router! {
                        source: r,
                        methods(method_set.clone(), variant, move |vals: Vec<String>| {
                            let mut pairs: Vec<(String, String)> =
                                cap_names.iter().cloned().zip(vals).collect();
                            pairs.push((tail.clone(), String::new()));
                            make_cl_endpoint::<R>(
                                Arc::clone(&core),
                                route_id,
                                pairs,
                                st_var.as_ref().and_then(|s| s.try_clone().ok()),
                            )
                        }),
                    }
                    .map_err(|err| map_server_config_error(&err))?;
                }
            }
        } else {
            let mut trav_segs = reg.segments.clone();
            trav_segs.push(RouteSegment::CatchAll(String::from("subpath")));
            if let Ok(trav_route) = RegisteredRoute::build_effect_route(&trav_segs) {
                let core = Arc::clone(self);
                let mut names = reg.capture_names.clone();
                names.push(String::from("subpath"));
                let cap_names = Arc::new(names);
                let st_trav = phase_storage.and_then(|s| s.try_clone().ok());
                r = router! {
                    source: r,
                    methods(method_set, trav_route, move |vals: Vec<String>| {
                        let pairs: Vec<(String, String)> =
                            cap_names.iter().cloned().zip(vals).collect();
                        make_cl_endpoint::<R>(
                            Arc::clone(&core),
                            route_id,
                            pairs,
                            st_trav.as_ref().and_then(|s| s.try_clone().ok()),
                        )
                    }),
                }
                .map_err(|err| map_server_config_error(&err))?;
            }
        }
        Ok(r)
    }

    fn build_effect_router<R: HttpServerEnv>(
        self: &Arc<Self>,
        scope: &PreparedHostScope<R>,
    ) -> BridgeResult<Router<HttpBridgeError, R>> {
        let routes = self.routes.with_slice(<[RegisteredRoute]>::to_vec);
        let mut r: Router<HttpBridgeError, R> = router! {}
            .map_err(|_| (MandrillStatus::InternalDefect, "effect_server router init failed"))?;
        for reg in &routes {
            if (reg.flags & MANDRILL_ROUTE_FLAG_WEBSOCKET) != 0 {
                r = self.mount_ws_route(r, reg, scope)?;
            } else {
                r = self.mount_http_route(r, &routes, reg, Some(&scope.storage))?;
            }
        }
        let fallback_core = Arc::clone(self);
        let fallback_st = scope.storage.try_clone().ok();
        router! {
            source: r,
            fallback(make_cl_endpoint::<R>(fallback_core, 0, Vec::new(), fallback_st)),
        }
        .map_err(|err| map_server_config_error(&err))
    }

    fn build_active_request(&self, args: ActiveRequestBuildArgs<'_>) -> ActiveHttpRequest {
        let peer = args
            .req
            .with_extensions(|ext| ext.get::<SocketAddr>().copied())
            .or(args.meta.peer_addr);
        let secure_transport = self.resolve_secure_transport(peer, args.req.headers());
        let remote_addr = peer.map_or_else(
            || {
                if args.is_synthetic {
                    String::from("127.0.0.1")
                } else {
                    String::new()
                }
            },
            |addr| addr.ip().to_string(),
        );
        ActiveHttpRequest {
            request_id: args.req_id,
            route_id: args.route_id,
            method: args.req.method().as_str().to_owned(),
            path: args.req.uri().path().to_owned(),
            query: args.req.uri().query().unwrap_or("").to_owned(),
            csp_nonce: args.meta.csp_nonce,
            locale_tag: args.meta.locale_tag,
            trace_hi: args.meta.trace_hi,
            trace_lo: args.meta.trace_lo,
            headers: collect_http_headers(args.req.headers()),
            captures: args.captures,
            body: args.body,
            server_port: args.meta.server_port,
            is_websocket: args.is_websocket,
            secure_transport,
            remote_addr,
            protocol: String::from(http_version_str(args.req.version())),
            responder: Some(args.responder),
        }
    }

    fn read_body_effect<R: HttpServerEnv>(
        self: &Arc<Self>,
        req: Request,
        is_websocket: bool,
    ) -> Effect<Vec<u8>, StatusCode, R> {
        let core = Arc::clone(self);
        effect_try_future! {
            once;
            body: move |_cancel| async move {
                if is_websocket {
                    return Ok(Vec::new());
                }
                let max_bytes = core.effective_max_body_bytes();
                let limit =
                    BodyLimit::new(NonZeroUsize::new(max_bytes).unwrap_or(NonZeroUsize::MIN));
                match req.read_bytes(limit).await {
                    Ok(b) => Ok(b.to_vec()),
                    Err(ServerError::Limit(_)) => {
                        let limit_i64 = i64::try_from(max_bytes).unwrap_or(i64::MAX);
                        core.env.otel_emit_borrowed(
                            LogLevel::Warn,
                            "effect_server::input",
                            "http.body.rejected",
                            &[
                                ("status", SinkFieldValue::I64(413)),
                                ("limit_bytes", SinkFieldValue::I64(limit_i64)),
                            ],
                        );
                        Err(StatusCode::PAYLOAD_TOO_LARGE)
                    }
                    Err(_) => Ok(Vec::new()),
                }
            },
            on_error: core::convert::identity,
        }
    }

    fn reserve_request_cancel(&self, req: &Request) -> Result<Cancellation, StatusCode> {
        req.cancellation()
            .try_clone()
            .or_else(|_| self.env.op_cancel_pool.reserve())
            .or_else(|_| self.env.cancellation.try_clone())
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)
    }

    fn register_active_cl_request(
        self: &Arc<Self>,
        req: &Request,
        route_id: u32,
        captures: Vec<(String, String)>,
        body: Vec<u8>,
        is_websocket: bool,
    ) -> StagedRequestDispatch {
        if self.shutting_down.load(Ordering::Acquire) {
            return Err(StatusCode::SERVICE_UNAVAILABLE);
        }
        let synth =
            req.with_extensions(|ext| ext.get::<SynthRequestExt>().map(SynthRequestExt::try_clone));
        let req_id = synth
            .as_ref()
            .map_or_else(|| self.next_req_id.fetch_add(1, Ordering::Relaxed), |s| s.req_id);
        let meta = req
            .with_extensions(|ext| ext.get::<RequestMetaExt>().cloned())
            .unwrap_or_default();
        let (trace_hi, trace_lo, span_id) = (meta.trace_hi, meta.trace_lo, meta.trace_span_id);
        let responder = Deferred::<ClResponse, MandrillStatus>::new();
        let active = self.build_active_request(ActiveRequestBuildArgs {
            req_id,
            route_id,
            req,
            meta,
            captures,
            body,
            is_websocket,
            is_synthetic: synth.is_some(),
            responder: responder.clone(),
        });
        let alloc = self.require_alloc().map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        self.active_requests
            .insert_in(alloc, self.env.handle_capacity(), req_id, active, "active_requests")
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        let event = MandrillEvent {
            kind: if is_websocket { MandrillEventKind::WsConnect } else { MandrillEventKind::HttpRequest } as u32,
            status: MandrillStatus::Ok.as_i32(),
            resource_id: req_id,
            aux_id: u64::from(route_id),
            trace_id_hi: trace_hi,
            trace_id_lo: trace_lo,
            ..MandrillEvent::empty()
        };
        let live_guard = synth.is_none().then(|| {
            crate::event_ring::InFlightGuard::begin(
                Arc::clone(&self.env),
                crate::event_ring::InFlightMeta {
                    op_id: crate::event_ring::HTTP_LIVE_OP_BASE | req_id,
                    subsystem: "http",
                    label: if is_websocket { "ws_request" } else { "live_request" },
                    resource_id: req_id,
                    trace_id_hi: trace_hi,
                    trace_id_lo: trace_lo,
                    span_id,
                },
            )
        });
        Ok((req_id, event, responder, synth, live_guard))
    }

    async fn await_synth_cl_response(
        &self,
        req: &Request,
        req_id: u64,
        synth: SynthRequestExt,
        responder: Deferred<ClResponse, MandrillStatus>,
        event: MandrillEvent,
    ) -> Result<Exit<ClResponse, MandrillStatus>, StatusCode> {
        let synth_op_id = crate::event_ring::HTTP_SYNTH_OP_BASE | req_id;
        let _ = synth.ready_gate.publish_now(Exit::Success(()));
        let c = self.reserve_request_cancel(req)?;
        let res = match race_futures(
            self.env.await_deferred(&responder, c),
            self.env.event_ring.push_async(&self.env, event),
        )
        .await
        {
            Either::Left(exit) => exit,
            Either::Right(Ok(())) => {
                self.env.event_ring.mark_inflight_awaiting_cl(synth_op_id);
                let c2 = self.reserve_request_cancel(req)?;
                self.env.await_deferred(&responder, c2).await
            }
            Either::Right(Err(_)) => Exit::Fail(MandrillStatus::Closed),
        };
        self.env.event_ring.mark_inflight_running(synth_op_id);
        Ok(res)
    }

    fn dispatch_cl_request_effect<R: HttpServerEnv>(
        self: &Arc<Self>,
        req: Request,
        route_id: u32,
        captures: Vec<(String, String)>,
        is_websocket: bool,
    ) -> Effect<(u64, ClResponse), StatusCode, R> {
        let Ok(body_req) = req.try_clone() else {
            return fail_status_effect(StatusCode::SERVICE_UNAVAILABLE);
        };
        let core = Arc::clone(self);
        effect! {
            bind;
            program: self.read_body_effect::<R>(body_req, is_websocket),
            body: move |body| {
                let Ok(req) = req.try_clone() else {
                    return fail_status_effect(StatusCode::SERVICE_UNAVAILABLE);
                };
                let reg = match core.register_active_cl_request(
                    &req,
                    route_id,
                    captures.clone(),
                    body,
                    is_websocket,
                ) {
                    Ok(v) => v,
                    Err(st) => return fail_status_effect(st),
                };
                let (req_id, event, responder, synth, live_guard) = reg;
                let live_op_id = live_guard
                    .as_ref()
                    .map(|_| crate::event_ring::HTTP_LIVE_OP_BASE | req_id);
                let core = Arc::clone(&core);
                effect_try_future! {
                    once;
                    body: move |_cancel| async move {
                        let _guard = live_guard;
                        if let Some(op_id) = live_op_id {
                            core.env.event_ring.mark_inflight_running(op_id);
                        }
                        let outcome = if let Some(s) = synth {
                            core.await_synth_cl_response(&req, req_id, s, responder, event).await?
                        } else {
                            let pushed = match req.cancellation().try_cancelled() {
                                Ok(cancelled) => matches!(
                                    race_futures(
                                        core.env.event_ring.push_async(&core.env, event),
                                        cancelled,
                                    )
                                    .await,
                                    Either::Left(Ok(()))
                                ),
                                Err(_) => core.env.event_ring.push_async(&core.env, event).await.is_ok(),
                            };
                            if !pushed {
                                let _ = core.active_requests.remove(&req_id);
                                return Err(StatusCode::SERVICE_UNAVAILABLE);
                            }
                            if let Some(op_id) = live_op_id {
                                core.env.event_ring.mark_inflight_awaiting_cl(op_id);
                            }
                            let c = core.reserve_request_cancel(&req)?;
                            core.env.await_deferred(&responder, c).await
                        };
                        if let Some(op_id) = live_op_id {
                            core.env.event_ring.mark_inflight_running(op_id);
                        }
                        let _ = core.active_requests.remove(&req_id);
                        match outcome {
                            Exit::Success(cl_resp) => Ok((req_id, cl_resp)),
                            Exit::Fail(_)
                            | Exit::Interrupted
                            | Exit::Die(_)
                            | Exit::FinalizationFailed(_) => Err(StatusCode::INTERNAL_SERVER_ERROR),
                        }
                    },
                    on_error: core::convert::identity,
                }
            },
        }
    }

    fn handle_request_effect<R: HttpServerEnv>(
        self: Arc<Self>,
        req: Request,
        route_id: u32,
        captures: Vec<(String, String)>,
        phase_storage: Option<EffectConstruction<R, HttpBridgeError>>,
    ) -> Effect<Reply<HttpBridgeError, R>, HttpBridgeError, R> {
        self.record_matched_route_on_request(&req, route_id);
        let is_synthetic = req.with_extensions(|ext| ext.get::<SynthRequestExt>().is_some());
        if let Some(validators) = self.resolve_validators(route_id)
            && let Some(short_resp) =
                evaluate_validators_short_circuit(&self, &validators, req.method(), req.headers())
        {
            return effect_sync! { once; body: move || reply! { native(short_resp) }, };
        }
        let hooks = self.web_hooks.with(|v| v.clone());
        let req_info = Arc::new(RequestReplyMeta::from_request(&req, is_synthetic));
        let pre_check = R::wrap_phase_span(
            phase_storage.as_ref(),
            RequestPhase::Ingress,
            Arc::from([]),
            precheck_web_hooks_effect::<R>(hooks.clone(), Arc::clone(&req_info)),
        );
        let core_dispatch = Arc::clone(&self);
        effect! {
            bind;
            program: pre_check,
            body: move |short| {
                if let Some(short_resp) = short {
                    return effect_sync! { once; body: move || reply! { native(short_resp) }, };
                }
                let Ok(req_cloned) = req.try_clone() else {
                    return native_status_reply_effect(StatusCode::SERVICE_UNAVAILABLE);
                };
                let req_for_telemetry = req.try_clone().ok();
                let raw_dispatch = effect_map_error! {
                    program: effect_recover! {
                        program: effect_map! {
                            program: core_dispatch.dispatch_cl_request_effect::<R>(
                                req_cloned,
                                route_id,
                                captures.clone(),
                                false,
                            ),
                            map: Ok::<_, StatusCode>,
                        },
                        recover: |st: StatusCode| effect_sync! { once; body: move || Err(st), },
                    },
                    map: |st: StatusCode| {
                        HttpBridgeError::Server(ServerError::Invalid(st.as_str().to_owned()))
                    },
                };
                let dispatch = R::wrap_phase_span(
                    phase_storage.as_ref(),
                    RequestPhase::Handler,
                    Arc::from([]),
                    raw_dispatch,
                );
                let (core_reply, hooks, req_info) =
                    (Arc::clone(&core_dispatch), hooks.clone(), Arc::clone(&req_info));
                let body_storage = phase_storage.as_ref().and_then(|s| s.try_clone().ok());
                effect! {
                    bind;
                    program: dispatch,
                    body: move |settled| {
                        let reply_eff = settle_cl_reply_effect::<R>(
                            Arc::clone(&core_reply),
                            hooks.clone(),
                            Arc::clone(&req_info),
                            req_for_telemetry.as_ref().and_then(|r| r.try_clone().ok()),
                            settled,
                        );
                        R::wrap_phase_span(
                            body_storage.as_ref(),
                            RequestPhase::BodyStream,
                            Arc::from([]),
                            reply_eff,
                        )
                    },
                }
            },
        }
    }
}

fn fail_status_effect<T: Send + 'static, R: HttpServerEnv>(
    status: StatusCode,
) -> Effect<T, StatusCode, R> {
    effect_try_sync! { once; body: move || Err(status), on_error: core::convert::identity, }
}

fn native_status_reply_effect<R: HttpServerEnv>(
    status: StatusCode,
) -> Effect<Reply<HttpBridgeError, R>, HttpBridgeError, R> {
    effect_sync! {
        once;
        body: move || reply! { native(build_native_bytes_response(status, &[], "", Bytes::new())) },
    }
}

fn resolve_media_header(content_type: &str, default_media: &'static str) -> HeaderValue {
    let media_str = if content_type.is_empty() { default_media } else { content_type };
    HeaderValue::from_str(media_str)
        .unwrap_or_else(|_| HeaderValue::from_static("application/octet-stream"))
}

struct RequestReplyMeta {
    method: Method,
    path: String,
    query: Option<String>,
    headers: HeaderMap,
    nonce: String,
    peer_addr: Option<SocketAddr>,
    is_synthetic: bool,
}

impl RequestReplyMeta {
    fn from_request(req: &Request, is_synthetic: bool) -> Self {
        let meta = req
            .with_extensions(|ext| ext.get::<RequestMetaExt>().cloned())
            .unwrap_or_default();
        let peer_addr = req
            .with_extensions(|ext| ext.get::<SocketAddr>().copied())
            .or(meta.peer_addr);
        Self {
            method: req.method().clone(),
            path: req.uri().path().to_owned(),
            query: req.uri().query().map(str::to_owned),
            headers: req.headers().clone(),
            nonce: meta.csp_nonce,
            peer_addr,
            is_synthetic,
        }
    }
}

fn precheck_web_hooks_effect<R: HttpServerEnv>(
    hooks: Option<Arc<dyn WebRequestHooks>>,
    info: Arc<RequestReplyMeta>,
) -> Effect<Option<http::Response<Body>>, HttpBridgeError, R> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            match &hooks {
                Some(h) => Ok(h
                    .check_before_request(&info.method, &info.path, info.query.as_deref(), &info.headers)
                    .await),
                None => Ok(None),
            }
        },
        on_error: core::convert::identity,
    }
}

fn record_bytes_reply_telemetry(req: Option<&Request>, status: StatusCode, body_len: usize) {
    if let Some(req) = req {
        record_response_status(req, status.as_u16());
        record_encoded_body_size(req, u64::try_from(body_len).unwrap_or(u64::MAX));
    }
}

fn settle_cl_reply_effect<R: HttpServerEnv>(
    core: Arc<SharedServerCore>,
    hooks: Option<Arc<dyn WebRequestHooks>>,
    info: Arc<RequestReplyMeta>,
    req_telemetry: Option<Request>,
    settled: Result<(u64, ClResponse), StatusCode>,
) -> Effect<Reply<HttpBridgeError, R>, HttpBridgeError, R> {
    let (req_id, cl_resp) = match settled {
        Ok(pair) => pair,
        Err(status) => {
            if let Some(ref req) = req_telemetry {
                record_response_status(req, status.as_u16());
            }
            return native_status_reply_effect(status);
        }
    };
    match cl_resp {
        ClResponse::Bytes { status, headers, content_type, body, trailers, cookies } => {
            if let Some(h) = hooks && trailers.is_empty() && cookies.is_empty() {
                effect_try_future! {
                    once;
                    body: move |_cancel| async move {
                        let (mut status, mut headers, mut body) = (status, headers, body);
                        let ctx = WebResponseContext {
                            nonce: &info.nonce,
                            method: &info.method,
                            path: &info.path,
                            query: info.query.as_deref(),
                            req_headers: &info.headers,
                            peer_addr: info.peer_addr,
                        };
                        h.postprocess_finite_response(
                            &ctx,
                            &mut status,
                            &mut headers,
                            &content_type,
                            &mut body,
                        )
                        .await;
                        record_bytes_reply_telemetry(req_telemetry.as_ref(), status, body.len());
                        Ok(build_bytes_reply(status, headers, &content_type, body, trailers, cookies))
                    },
                    on_error: core::convert::identity,
                }
            } else {
                effect_sync! {
                    once;
                    body: move || {
                        record_bytes_reply_telemetry(req_telemetry.as_ref(), status, body.len());
                        build_bytes_reply(status, headers, &content_type, body, trailers, cookies)
                    },
                }
            }
        }
        ClResponse::Stream { status, flags, headers, content_type, rx } => {
            effect_sync! {
                once;
                body: move || {
                    if let Some(ref req) = req_telemetry {
                        record_response_status(req, status.as_u16());
                    }
                    build_stream_reply(StreamReplySpec {
                        core,
                        req_id,
                        status,
                        flags,
                        headers,
                        content_type,
                        rx,
                        req_telemetry,
                    })
                },
            }
        }
        ClResponse::File { path, opened_file, content_type, headers } => {
            if let Some(file) = opened_file {
                resolve_open_file_reply_effect::<R>(&core, file, path, info, content_type, headers)
            } else {
                effect_sync! {
                    once;
                    body: move || {
                        let media = resolve_media_header(&content_type, "application/octet-stream");
                        append_extra_headers(reply! { file_path(path, media) }, headers)
                    },
                }
            }
        }
    }
}

fn apply_reply_headers<R: HttpServerEnv>(
    mut rep: Reply<HttpBridgeError, R>,
    headers: Vec<(String, String)>,
    content_type: &str,
) -> Reply<HttpBridgeError, R> {
    let has_explicit_ct = headers.iter().any(|(k, _)| k.eq_ignore_ascii_case("content-type"));
    for (k, v) in headers {
        if let (Ok(hn), Ok(hv)) = (HeaderName::from_bytes(k.as_bytes()), HeaderValue::from_str(&v)) {
            rep = if hn == CONTENT_TYPE {
                reply! { header(hn, hv), source(rep) }
            } else {
                reply! { append_header(hn, hv), source(rep) }
            };
        }
    }
    if content_type.is_empty() && !has_explicit_ct {
        rep = reply! { remove_header(CONTENT_TYPE), source(rep) };
    }
    rep
}

fn append_extra_headers<R: HttpServerEnv>(
    mut rep: Reply<HttpBridgeError, R>,
    headers: Vec<(String, String)>,
) -> Reply<HttpBridgeError, R> {
    for (k, v) in headers {
        if let (Ok(hn), Ok(hv)) = (HeaderName::from_bytes(k.as_bytes()), HeaderValue::from_str(&v)) {
            rep = reply! { append_header(hn, hv), source(rep) };
        }
    }
    rep
}

fn build_bytes_reply<R: HttpServerEnv>(
    status: StatusCode,
    headers: Vec<(String, String)>,
    content_type: &str,
    body: Bytes,
    trailers: HeaderMap,
    cookies: Vec<HeaderValue>,
) -> Reply<HttpBridgeError, R> {
    let Ok(bs) = BodyStatus::new(status) else {
        let mut resp = build_native_bytes_response(status, &headers, content_type, body);
        for cookie in cookies {
            resp.headers_mut().append(SET_COOKIE, cookie);
        }
        return reply! { native(resp) };
    };
    let media = resolve_media_header(content_type, "application/octet-stream");
    let rep = if trailers.is_empty() {
        reply! { status(bs), bytes(body, media) }
    } else {
        let body_prog = stream! {
            body |writer| {
                let body = body.clone();
                let trailers = trailers.clone();
                if !body.is_empty() {
                    stream! { write; writer: writer, bytes: body }?;
                }
                writer.trailers(trailers)?;
                ()
            }
        };
        reply! { status(bs), stream(body_prog, media) }
    };
    let mut rep = apply_reply_headers(rep, headers, content_type);
    for cookie in cookies {
        rep = reply! { append_header(SET_COOKIE, cookie), source(rep) };
    }
    rep
}

fn resolve_open_file_blocking(
    mut file: std::fs::File,
    path: PathBuf,
    info: &RequestReplyMeta,
    alloc: Option<&RegionAllocator<'static>>,
    max_body_bytes: usize,
) -> ResolvedFileReply {
    if !info.is_synthetic && path.exists() {
        drop(file);
        return ResolvedFileReply::LivePath(path);
    }
    let Ok(meta) = file.metadata() else {
        return ResolvedFileReply::IoError;
    };
    let length = meta.len();
    let range_outcome = if info.method == Method::GET {
        resolve_single_byte_range(
            info.headers.get(RANGE),
            info.headers.get(IF_RANGE),
            None,
            None,
            length,
        )
    } else {
        Ok(ByteRangeOutcome::Full)
    };
    let (status_code, start, end, partial) = match range_outcome {
        Ok(ByteRangeOutcome::Full) => (StatusCode::OK, 0_u64, length, false),
        Ok(ByteRangeOutcome::Partial { start, end_inclusive }) => (
            StatusCode::PARTIAL_CONTENT,
            start,
            end_inclusive.saturating_add(1),
            true,
        ),
        Ok(ByteRangeOutcome::Unsatisfiable) => return ResolvedFileReply::Unsatisfiable { length },
        Err(_) => return ResolvedFileReply::BadRange,
    };
    let Ok(span) = usize::try_from(end.saturating_sub(start)) else {
        return ResolvedFileReply::IoError;
    };
    if span > max_body_bytes {
        return ResolvedFileReply::IoError;
    }
    let body = if info.method == Method::HEAD || span == 0 {
        Bytes::new()
    } else {
        let Some(alloc) = alloc else {
            return ResolvedFileReply::IoError;
        };
        let Ok(layout) = Layout::array::<u8>(span) else {
            return ResolvedFileReply::IoError;
        };
        let Ok(mut regional_buf) = alloc.allocate_bytes(layout) else {
            return ResolvedFileReply::IoError;
        };
        if file.seek(SeekFrom::Start(start)).is_err() || file.read_exact(&mut regional_buf).is_err() {
            return ResolvedFileReply::IoError;
        }
        Bytes::copy_from_slice(&regional_buf)
    };
    ResolvedFileReply::Buffered { status_code, length, start, end, partial, body }
}

fn finalize_resolved_file_reply<R: HttpServerEnv>(
    resolved: ResolvedFileReply,
    content_type: &str,
    headers: Vec<(String, String)>,
) -> Reply<HttpBridgeError, R> {
    let media = resolve_media_header(content_type, "application/octet-stream");
    match resolved {
        ResolvedFileReply::LivePath(path) => {
            append_extra_headers(reply! { file_path(path, media) }, headers)
        }
        ResolvedFileReply::Unsatisfiable { length } => {
            let mut range_buf = StackFmt::<64>::new();
            let _ = write!(range_buf, "bytes */{length}");
            let bs = BodyStatus::new(StatusCode::RANGE_NOT_SATISFIABLE).unwrap_or(BodyStatus::Ok);
            let mut rep = reply! { status(bs), bytes(Bytes::new(), media) };
            if let Ok(hv) = HeaderValue::from_str(range_buf.as_str()) {
                rep = reply! { header(CONTENT_RANGE, hv), source(rep) };
            }
            rep
        }
        ResolvedFileReply::BadRange => {
            reply! { native(build_native_bytes_response(StatusCode::BAD_REQUEST, &[], "text/plain", Bytes::new())) }
        }
        ResolvedFileReply::IoError => {
            reply! { native(build_native_bytes_response(StatusCode::INTERNAL_SERVER_ERROR, &[], "", Bytes::new())) }
        }
        ResolvedFileReply::Buffered { status_code, length, start, end, partial, body } => {
            let span = body.len();
            let bs = BodyStatus::new(status_code).unwrap_or(BodyStatus::Ok);
            let mut rep = reply! {
                status(bs),
                header(ACCEPT_RANGES, HeaderValue::from_static("bytes")),
                header(CONTENT_LENGTH, HeaderValue::from(span)),
                bytes(body, media)
            };
            if partial {
                let mut range_buf = StackFmt::<64>::new();
                let _ = write!(range_buf, "bytes {start}-{}/{length}", end.saturating_sub(1));
                if let Ok(hv) = HeaderValue::from_str(range_buf.as_str()) {
                    rep = reply! { header(CONTENT_RANGE, hv), source(rep) };
                }
            }
            append_extra_headers(rep, headers)
        }
    }
}

fn resolve_open_file_reply_effect<R: HttpServerEnv>(
    core: &SharedServerCore,
    file: std::fs::File,
    path: PathBuf,
    info: Arc<RequestReplyMeta>,
    content_type: String,
    headers: Vec<(String, String)>,
) -> Effect<Reply<HttpBridgeError, R>, HttpBridgeError, R> {
    let alloc = core.require_alloc().ok().and_then(|a| a.try_clone().ok());
    let max_body_bytes = core.web_hooks.with(|slot| {
        slot.as_ref()
            .map_or(DEFAULT_HTTP_MAX_BODY_BYTES, |h| h.max_body_bytes())
    });
    let blocking_read: Effect<ResolvedFileReply, HttpBridgeError, R> = effect_try_blocking! {
        once;
        body: move |cancel| {
            if cancel.is_requested() {
                return Ok(ResolvedFileReply::IoError);
            }
            Ok(resolve_open_file_blocking(
                file,
                path,
                &info,
                alloc.as_ref(),
                max_body_bytes,
            ))
        },
        on_error: core::convert::identity,
    };
    effect_map! {
        program: blocking_read,
        map: move |resolved| finalize_resolved_file_reply(resolved, &content_type, headers.clone()),
    }
}

fn authorize_ws_request<R: HttpServerEnv>(
    core: &Arc<SharedServerCore>,
    req: Request,
    route_id: u32,
) -> Effect<(), HttpBridgeError, R> {
    core.record_matched_route_on_request(&req, route_id);
    if let Some(validators) = core.resolve_validators(route_id)
        && let Some(short_resp) =
            evaluate_validators_short_circuit(core, &validators, req.method(), req.headers())
    {
        return effect_try_sync! {
            once;
            body: move || Err(HttpBridgeError::WsRejected(Box::new(short_resp))),
            on_error: core::convert::identity,
        };
    }
    let is_upgrade = req.with_extensions(|ext| ext.get::<UpgradeSlot>().is_some());
    let Ok(req_for_ext) = req.try_clone() else {
        return effect_try_sync! {
            once;
            body: || Err(HttpBridgeError::Server(ServerError::Memory(MemoryError::Closed))),
            on_error: core::convert::identity,
        };
    };
    let dispatch = effect_map_error! {
        program: core.dispatch_cl_request_effect::<R>(req, route_id, Vec::new(), is_upgrade),
        map: |st: StatusCode| HttpBridgeError::WsRejected(Box::new(build_native_bytes_response(st, &[], "", Bytes::new()))),
    };
    effect! {
        bind;
        program: dispatch,
        body: move |(req_id, cl_resp)| {
            let req_for_ext = req_for_ext.try_clone();
            effect_try_sync! {
                once;
                body: move || match cl_resp {
                    ClResponse::Bytes { status: StatusCode::SWITCHING_PROTOCOLS, .. } if is_upgrade => {
                        let ext = req_for_ext.map_err(|e| HttpBridgeError::Server(ServerError::Memory(e)))?;
                        ext.insert_extension(WsConnIdExt(req_id));
                        Ok(())
                    }
                    ClResponse::Bytes { status, headers, content_type, body, .. } => Err(
                        HttpBridgeError::WsRejected(Box::new(build_native_bytes_response(status, &headers, &content_type, body))),
                    ),
                    ClResponse::Stream { .. } | ClResponse::File { .. } => Err(HttpBridgeError::WsRejected(Box::new(
                        build_native_bytes_response(StatusCode::BAD_REQUEST, &[], "text/plain", Bytes::from_static(b"invalid WebSocket authorization reply")),
                    ))),
                },
                on_error: core::convert::identity,
            }
        },
    }
}

fn ws_outbound_effect<R: HttpServerEnv>(
    socket: &ResourceValue<WebSocketConnection>,
    cmd: OutboundWsCmd,
) -> Option<Effect<(), WebSocketError, R>> {
    match cmd {
        OutboundWsCmd::Text(text) => socket
            .with(|c| c.send::<R>(WebSocketMessage::Text(text.into())))
            .ok(),
        OutboundWsCmd::Binary(bin) => socket
            .with(|c| c.send::<R>(WebSocketMessage::Binary(bin.into())))
            .ok(),
        OutboundWsCmd::Close(_, _) => socket.with(WebSocketConnection::close::<R>).ok(),
    }
}

fn ws_emit_payload_effect<R: HttpServerEnv>(
    core: Arc<SharedServerCore>,
    conn_id: u64,
    msg: WebSocketMessage,
) -> Effect<(), Infallible, R> {
    effect_future! {
        once;
        body: move |cancel| async move {
            if core.shutting_down.load(Ordering::Acquire) {
                return;
            }
            let (kind, bytes): (MandrillEventKind, &[u8]) = match &msg {
                WebSocketMessage::Text(text) => (MandrillEventKind::WsMessageText, text.as_bytes()),
                WebSocketMessage::Binary(bin) => (MandrillEventKind::WsMessageBytes, bin.as_ref()),
            };
            let (aux_id, payload_ptr, payload_len) = core
                .env
                .payloads
                .pin(bytes)
                .unwrap_or((0, core::ptr::null(), 0));
            let ev = MandrillEvent {
                kind: kind as u32,
                status: MandrillStatus::Ok.as_i32(),
                op_id: 0,
                resource_id: conn_id,
                aux_id,
                payload_len,
                payload_ptr,
                ..MandrillEvent::empty()
            };
            let pushed = match cancel.try_cancelled() {
                Ok(cancelled) => matches!(
                    race_futures(core.env.event_ring.push_async(&core.env, ev), cancelled).await,
                    Either::Left(Ok(()))
                ),
                Err(_) => core.env.event_ring.push_async(&core.env, ev).await.is_ok(),
            };
            if !pushed && aux_id > 0 {
                let _ = core.env.payloads.release(aux_id);
            }
        },
    }
}

fn ws_register_outbound(core: &SharedServerCore, conn_id: u64) -> Option<AsyncQueue<OutboundWsCmd>> {
    if conn_id == 0 {
        return None;
    }
    let alloc = core.require_alloc().ok()?;
    let cap = NonZeroUsize::new(core.env.handle_capacity()).unwrap_or(NonZeroUsize::MIN);
    let outbound = AsyncQueue::<OutboundWsCmd>::new(QueueCapacity::Bounded(cap));
    core.active_ws
        .insert_in(alloc, core.env.handle_capacity(), conn_id, outbound.clone(), "active_ws")
        .ok()?;
    let active = core.ws_active_conns.fetch_add(1, Ordering::AcqRel).saturating_add(1);
    let active_f64 = f64::from(u32::try_from(active).unwrap_or(u32::MAX));
    core.env.otel_record_metric_once(
        "ws_active_connections",
        MetricKind::Gauge,
        &[],
        MetricValue::Gauge(GaugeValue::Float(active_f64)),
    );
    Some(outbound)
}

fn emit_ws_closed_telemetry(core: &SharedServerCore, conn_id: u64, close_code: u16, reason: &str) {
    let prev = core.ws_active_conns.try_update(Ordering::AcqRel, Ordering::Acquire, |n| {
        Some(n.saturating_sub(1))
    });
    let remaining = prev.map_or(0, |n| n.saturating_sub(1));
    let rem_f64 = f64::from(u32::try_from(remaining).unwrap_or(u32::MAX));
    core.env.otel_record_metric_once(
        "ws_active_connections",
        MetricKind::Gauge,
        &[],
        MetricValue::Gauge(GaugeValue::Float(rem_f64)),
    );
    let is_abnormal = close_code != 1000 && close_code != 1001;
    let level = if is_abnormal { LogLevel::Warn } else { LogLevel::Debug };
    let conn_i64 = i64::try_from(conn_id).unwrap_or(i64::MAX);
    core.env.otel_emit_borrowed(
        level,
        "effect_server::ws",
        "ws.closed",
        &[
            ("conn", SinkFieldValue::I64(conn_i64)),
            ("close_code", SinkFieldValue::I64(i64::from(close_code))),
            ("reason", SinkFieldValue::Str(reason)),
        ],
    );
}

fn emit_disconnect_effect<E: Send + 'static, R: HttpServerEnv>(
    core: Arc<SharedServerCore>,
    kind: MandrillEventKind,
    resource_id: u64,
    only_if_stream_open: bool,
) -> Effect<(), E, R> {
    effect_future! {
        once;
        body: move |_cancel| async move {
            let should_emit = if only_if_stream_open {
                core.active_streams.remove(&resource_id).is_some()
            } else {
                let _ = core.active_ws.remove(&resource_id);
                true
            };
            if should_emit
                && !core.shutting_down.load(Ordering::Acquire)
                && let Ok(sleep) = core.env.prepared_clock.reserve_sleep(Duration::from_millis(25))
                && let Ok(timer_cancel) = core.env.cancellation.try_clone()
            {
                let ev = MandrillEvent {
                    kind: kind as u32,
                    status: MandrillStatus::Ok.as_i32(),
                    resource_id,
                    ..MandrillEvent::empty()
                };
                let _ = await_with_prepared_timeout(
                    core.env.event_ring.push_async(&core.env, ev),
                    sleep,
                    timer_cancel,
                )
                .await;
            }
        },
    }
}

async fn drive_ws_session_loop<R: HttpServerEnv>(
    core: &Arc<SharedServerCore>,
    socket: &ResourceValue<WebSocketConnection>,
    outbound: &AsyncQueue<OutboundWsCmd>,
    conn_id: u64,
    env: &Arc<R>,
    ctx: &effect::NativeContext,
) -> (bool, u16, String) {
    loop {
        let Ok(recv_eff) = socket.with(WebSocketConnection::receive::<R>) else {
            return (false, 1006, String::from("receive_unavailable"));
        };
        let mut recv_fut = pin!(effect! {
            run_in_context; context: ctx, program: recv_eff, environment: Arc::clone(env),
        });
        loop {
            let Ok(step_cancel) = core.reserve_request_cancel(env.request()) else {
                return (false, 1006, String::from("cancel_unavailable"));
            };
            match race_futures(core.env.take_queue(outbound, step_cancel), &mut recv_fut).await {
                Either::Left(Exit::Success(OutboundWsCmd::Close(ws_code, reason))) => {
                    return (true, ws_code, reason);
                }
                Either::Left(Exit::Success(cmd)) => {
                    let Some(send_eff) = ws_outbound_effect::<R>(socket, cmd) else {
                        return (false, 1006, String::from("send_unavailable"));
                    };
                    let sent = effect! {
                        run_in_context; context: ctx, program: send_eff, environment: Arc::clone(env),
                    }
                    .await;
                    if !matches!(sent, Exit::Success(())) {
                        return (false, 1006, String::from("send_failed"));
                    }
                }
                Either::Right(Exit::Success(WebSocketReceive::Closed(info))) => {
                    let reason = info
                        .description
                        .as_ref()
                        .map_or_else(String::new, |d| String::from(d.as_ref()));
                    return (false, info.status.unwrap_or(1000), reason);
                }
                Either::Right(Exit::Fail(WebSocketError::MessageTooLarge { .. })) => {
                    return (false, 1009, String::from("message_too_big"));
                }
                Either::Left(_)
                | Either::Right(
                    Exit::Fail(_)
                    | Exit::Die(_)
                    | Exit::Interrupted
                    | Exit::FinalizationFailed(_),
                ) => return (false, 1006, String::from("abnormal_closure")),
                Either::Right(Exit::Success(WebSocketReceive::Message(msg))) => {
                    let emit_eff = ws_emit_payload_effect::<R>(Arc::clone(core), conn_id, msg);
                    let _ = effect! {
                        run_in_context; context: ctx, program: emit_eff, environment: Arc::clone(env),
                    }
                    .await;
                    break;
                }
            }
        }
    }
}

fn run_ws_session_body<R: HttpServerEnv>(
    core: Arc<SharedServerCore>,
    socket: ResourceValue<WebSocketConnection>,
    env: Arc<R>,
    ctx: effect::NativeContext,
) -> Pin<Box<dyn Future<Output = Exit<(), HttpBridgeError>> + Send>> {
    Box::pin(async move {
        let conn_id = env
            .request()
            .with_extensions(|ext| ext.get::<WsConnIdExt>().map(|c| c.0))
            .unwrap_or(0);
        let Some(outbound) = ws_register_outbound(&core, conn_id) else {
            return Exit::Success(());
        };
        let (pending_close, close_code, close_reason) =
            drive_ws_session_loop(&core, &socket, &outbound, conn_id, &env, &ctx).await;
        if pending_close
            && let Some(close_eff) =
                ws_outbound_effect::<R>(&socket, OutboundWsCmd::Close(close_code, String::new()))
        {
            let _ = effect! {
                run_in_context; context: ctx, program: close_eff, environment: Arc::clone(&env),
            }
            .await;
        }
        emit_ws_closed_telemetry(&core, conn_id, close_code, &close_reason);
        let disc_eff = emit_disconnect_effect::<Infallible, R>(core, MandrillEventKind::WsDisconnect, conn_id, false);
        let _ = effect! { run_in_context; context: ctx, program: disc_eff, environment: env }.await;
        Exit::Success(())
    })
}

fn drive_effect_ws_session<R: HttpServerEnv>(
    core: Arc<SharedServerCore>,
    socket: &ResourceValue<WebSocketConnection>,
) -> Effect<(), HttpBridgeError, R> {
    let socket = match socket.try_clone() {
        Ok(s) => s,
        Err(err) => {
            return effect_try_sync! {
                once;
                body: move || Err(HttpBridgeError::Server(ServerError::Memory(err))),
                on_error: core::convert::identity,
            };
        }
    };
    effect_future! {
        exit_with_context;
        body: move |env: Arc<R>, ctx| {
            let core = Arc::clone(&core);
            let socket = socket.try_clone();
            async move {
                match socket {
                    Ok(sock) => run_ws_session_body(core, sock, env, ctx).await,
                    Err(_) => Exit::Success(()),
                }
            }
        },
    }
}

struct StreamReplySpec {
    core: Arc<SharedServerCore>,
    req_id: u64,
    status: StatusCode,
    flags: u16,
    headers: Vec<(String, String)>,
    content_type: String,
    rx: AsyncQueue<StreamItem>,
    req_telemetry: Option<Request>,
}

fn build_stream_reply<R: HttpServerEnv>(spec: StreamReplySpec) -> Reply<HttpBridgeError, R> {
    let StreamReplySpec {
        core,
        req_id,
        status,
        flags,
        headers,
        content_type,
        rx,
        req_telemetry,
    } = spec;
    let rx = Arc::new(rx);
    let body_prog = stream! {
        body |writer| {
            let (core, rx) = (Arc::clone(&core), Arc::clone(&rx));
            let req_disconnect = req_telemetry.as_ref().and_then(|r| r.try_clone().ok());
            loop {
                let (core_wait, rx_wait) = (Arc::clone(&core), (*rx).clone());
                let step = effect_try_future! {
                    once;
                    body: move |cancel| async move {
                        Ok::<_, HttpBridgeError>(match core_wait.env.take_queue(&rx_wait, cancel).await {
                            Exit::Success(StreamItem::Data(bytes)) => StreamStep::Data(bytes),
                            Exit::Success(StreamItem::Trailers(t)) => StreamStep::Trailers(t),
                            Exit::Interrupted => StreamStep::Disconnected,
                            Exit::Fail(_) | Exit::Die(_) | Exit::FinalizationFailed(_) => StreamStep::Eof,
                        })
                    },
                    on_error: core::convert::identity,
                }?;
                match step {
                    StreamStep::Data(bytes) => {
                        stream! { write; writer: writer, bytes: bytes }?;
                    }
                    StreamStep::Trailers(trailers) => {
                        writer.trailers(trailers)?;
                        break;
                    }
                    StreamStep::Disconnected => {
                        if let Some(ref req) = req_disconnect {
                            record_client_disconnect(req);
                        }
                        emit_disconnect_effect::<HttpBridgeError, R>(
                            Arc::clone(&core),
                            MandrillEventKind::HttpClientDisconnect,
                            req_id,
                            true,
                        )?;
                        break;
                    }
                    StreamStep::Eof => break,
                }
            }
            ()
        }
    };
    let is_sse = (flags & MANDRILL_RESPONSE_FLAG_SSE) != 0;
    let default_media = if is_sse { "text/event-stream; charset=utf-8" } else { "application/octet-stream" };
    let media = resolve_media_header(&content_type, default_media);
    let body_reply = if is_sse { reply! { sse(body_prog) } } else { reply! { stream(body_prog, media) } };
    let final_reply = match BodyStatus::new(status) {
        Ok(bs) => reply! { status(bs); source(body_reply); },
        Err(_) => body_reply,
    };
    append_extra_headers(final_reply, headers)
}

fn make_cl_endpoint<R: HttpServerEnv>(
    core: Arc<SharedServerCore>,
    route_id: u32,
    captures: Vec<(String, String)>,
    phase_storage: Option<EffectConstruction<R, HttpBridgeError>>,
) -> effect_server::Endpoint<HttpBridgeError, R> {
    let captures = Arc::new(captures);
    let phase_storage = Arc::new(phase_storage);
    endpoint! {
        let core = Arc::clone(&core);
        let captures = Arc::clone(&captures);
        let st = phase_storage.as_ref().as_ref().and_then(|s| s.try_clone().ok());
        let req = server! { request; }?;
        core.handle_request_effect::<R>(req, route_id, (*captures).clone(), st)?
    }
}

fn build_native_bytes_response(
    status: StatusCode,
    headers: &[(String, String)],
    content_type: &str,
    body: Bytes,
) -> http::Response<Body> {
    let mut resp = http::Response::new(Body::from(body));
    *resp.status_mut() = status;
    for (k, v) in headers {
        if let (Ok(hn), Ok(hv)) =
            (HeaderName::from_bytes(k.as_bytes()), HeaderValue::from_str(v))
        {
            resp.headers_mut().append(hn, hv);
        }
    }
    if !content_type.is_empty()
        && !resp.headers().contains_key(CONTENT_TYPE)
        && let Ok(hv) = HeaderValue::from_str(content_type)
    {
        resp.headers_mut().insert(CONTENT_TYPE, hv);
    }
    resp
}

fn parse_header_map(pairs: &[(String, String)], label: &'static str) -> BridgeResult<HeaderMap> {
    let mut map = HeaderMap::new();
    for (k, v) in pairs {
        let hn = HeaderName::from_bytes(k.as_bytes()).map_err(|_| (MandrillStatus::InvalidArg, label))?;
        let hv = HeaderValue::from_str(v).map_err(|_| (MandrillStatus::InvalidArg, label))?;
        map.append(hn, hv);
    }
    Ok(map)
}

/// HTTP/H1/H2/WS server state owned by `MandrillRuntimeInner`.
pub struct ServerState {
    core: Arc<SharedServerCore>,
    live: MetadataLock<Option<LiveServer>>,
    synth_host: MetadataLock<Option<LiveServer>>,
}

/// Finite HTTP response payload for `respond_with_trailers`.
pub struct ResponsePayload {
    /// HTTP status code.
    pub status_code: u16,
    /// Response flags (`MANDRILL_RESPONSE_FLAG_*`).
    pub flags: u16,
    /// Response header pairs.
    pub headers: Vec<(String, String)>,
    /// Response `Content-Type` header value.
    pub content_type: String,
    /// Finite response body bytes.
    pub body: Vec<u8>,
}

struct HostStartSpec<'a> {
    listen: SocketAddr,
    cfg: &'a ServerConfig,
    ws_cfg: &'a WsConfig,
    ws_routes: usize,
    routes_version: u64,
    extra_routes_version: u64,
    is_live_listener: bool,
    observers: usize,
}

struct SynthTaskSpec {
    core: Arc<SharedServerCore>,
    mounted_router: AxumRouter,
    http_req: http::Request<Body>,
    req_id: u64,
    csp_nonce: String,
    ready_gate: PreparedDeferred<(), ()>,
    done_gate: PreparedDeferred<(), ()>,
    on_exit_gate: PreparedDeferred<(), ()>,
    entered_boundary: Arc<AtomicBool>,
}

impl ServerState {
    #[must_use]
    pub fn new(
        env: Arc<MandrillRuntimeEnv>,
        alloc: Option<RegionAllocator<'static>>,
        otel: Arc<OtelState>,
    ) -> Self {
        Self {
            core: Arc::new(SharedServerCore {
                env,
                server_alloc: alloc,
                otel,
                server_config: MetadataLock::new(ServerConfig::default()),
                ws_config: MetadataLock::new(WsConfig::default()),
                multipart_policy: MetadataLock::new(None),
                sse_policy: MetadataLock::new(None),
                routes: RegionalVec::new(),
                route_validators: RegionalMap::new(),
                stages: RegionalVec::new(),
                on_exit_log: RegionalVec::new(),
                on_exit_count: AtomicU64::new(0),
                routes_version: AtomicU64::new(1),
                web_hooks: MetadataLock::new(None),
                active_requests: RegionalHandleTable::new(),
                active_streams: RegionalHandleTable::new(),
                active_ws: RegionalHandleTable::new(),
                synthetic_responses: RegionalHandleTable::new(),
                synthetic_pending: RegionalHandleTable::new(),
                synthetic_tasks: RegionalHandleTable::new(),
                next_req_id: AtomicU64::new(1),
                bound_port: AtomicU64::new(0),
                in_flight_requests: AtomicU64::new(0),
                ws_active_conns: AtomicU64::new(0),
                shutting_down: AtomicBool::new(false),
            }),
            live: MetadataLock::new(None),
            synth_host: MetadataLock::new(None),
        }
    }

    /// Install `effect_server_web` request/response hooks.
    pub fn set_web_hooks(&self, hooks: Arc<dyn WebRequestHooks>) {
        self.core.web_hooks.with(|slot| {
            *slot = Some(hooks);
        });
    }

    fn stop_server_instance(&self, mut server: LiveServer) {
        let is_live = server.is_live;
        let addr = server.listen_addr;
        let max_conns = server.max_conns;
        let _ = server.stop_signal.request();
        server.host.stop();
        let join_handle = server.join_handle.take();
        drop(server);
        if let Some(join) = join_handle {
            self.core.env.join_task_sync(&join, Duration::from_secs(10));
        }
        if is_live {
            let max_i64 = i64::try_from(max_conns).unwrap_or(i64::MAX);
            let mut addr_buf = StackFmt::<64>::new();
            let _ = write!(addr_buf, "{addr}");
            self.core.env.otel_emit_borrowed(
                LogLevel::Info,
                "effect_server::host",
                "http.listener.stopped",
                &[
                    ("addr", SinkFieldValue::Str(addr_buf.as_str())),
                    ("tls", SinkFieldValue::Bool(false)),
                    ("max_conns", SinkFieldValue::I64(max_i64)),
                ],
            );
        }
    }

    fn stop_synth_host(&self) {
        if let Some(synth) = self.synth_host.with(Option::take) {
            self.stop_server_instance(synth);
        }
    }

    /// Validate and store `PreparedServer` configuration fail-closed before `start_listener`.
    pub fn configure_server(&self, cfg: &MandrillServerConfig) -> BridgeResult<()> {
        if self.live.with(|o| o.is_some()) {
            return Err((MandrillStatus::Conflict, "server listener already running"));
        }
        let validated = ServerConfig::from_abi(cfg)?;
        self.stop_synth_host();
        self.core.server_config.with(|slot| {
            *slot = validated;
        });
        Ok(())
    }

    /// Return the currently active `MandrillServerConfig`.
    #[must_use]
    pub fn current_server_config(&self) -> MandrillServerConfig {
        self.core.server_config.with(|cfg| cfg.raw)
    }

    /// Validate and store `WebSocketOptions` and offered subprotocols before `start_listener`.
    pub fn configure_ws_options(
        &self,
        opts: &MandrillWsOptions,
        protocols: &[&str],
    ) -> BridgeResult<()> {
        if self.live.with(|o| o.is_some()) {
            return Err((MandrillStatus::Conflict, "server listener already running"));
        }
        let validated = WsConfig::from_abi(opts, protocols)?;
        self.stop_synth_host();
        self.core.ws_config.with(|slot| {
            *slot = validated;
        });
        Ok(())
    }

    /// Validate and store the active `MultipartPolicy`.
    pub fn configure_multipart_policy(&self, policy: &MandrillMultipartPolicy) -> BridgeResult<()> {
        let validated = parse_multipart_policy(policy)?;
        self.core.multipart_policy.with(|slot| {
            *slot = Some(validated);
        });
        Ok(())
    }

    /// Validate and store the active `SsePolicy`.
    pub fn configure_sse_policy(&self, policy: &MandrillSsePolicy) -> BridgeResult<()> {
        let validated = parse_sse_policy(policy)?;
        self.core.sse_policy.with(|slot| {
            *slot = Some(validated);
        });
        Ok(())
    }

    /// Register RFC 9110 §13.2.2 `ResourceValidators` for `route_id` (`0` = global default).
    pub fn register_route_validators(
        &self,
        route_id: u32,
        exists: bool,
        etag: Option<&str>,
        last_modified_unix_secs: Option<i64>,
    ) -> BridgeResult<()> {
        let alloc = self.core.require_alloc()?;
        let parsed_etag = match etag {
            Some(s) if !s.is_empty() => Some(
                s.parse::<ETag>()
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid RFC 9110 ETag syntax"))?,
            ),
            Some(_) | None => None,
        };
        let last_modified = last_modified_unix_secs.map(parse_unix_secs_time);
        let _ = self.core.route_validators.insert_in(
            alloc,
            self.core.env.handle_capacity().max(MIN_ROUTE_CAPACITY),
            route_id,
            ResourceValidators {
                exists,
                etag: parsed_etag,
                last_modified,
            },
            "route_validators",
        )?;
        Ok(())
    }

    /// Drain recorded `OnExit` audit entries collected by `ServerPolicy::on_exit`.
    #[must_use]
    pub fn drain_on_exit_log(&self) -> Vec<OnExitRecord> {
        let mut out = Vec::new();
        self.core.on_exit_log.drain_each(|rec| out.push(rec));
        out.reverse();
        out
    }

    /// Return total number of `OnExit` completions observed so far.
    #[must_use]
    pub fn on_exit_count(&self) -> u64 {
        self.core.on_exit_count.load(Ordering::Relaxed)
    }

    pub fn register_route(
        &self,
        route_id: u32,
        flags: u32,
        name: &str,
        pattern: &str,
        method: &str,
    ) -> BridgeResult<()> {
        let alloc = self.core.require_alloc()?;
        let reg = RegisteredRoute::parse(route_id, flags, name, pattern, method)?;
        self.core
            .routes
            .push_in(
                alloc,
                self.core.env.handle_capacity().max(MIN_ROUTE_CAPACITY),
                reg,
                "routes",
            )?;
        let _ = self.core.routes_version.fetch_add(1, Ordering::AcqRel);
        Ok(())
    }

    pub fn reverse_route(&self, name: &str, params: &[(&str, &str)]) -> BridgeResult<String> {
        let found = self
            .core
            .routes
            .with_slice(|list| list.iter().find(|r| r.name == name).cloned())
            .ok_or((MandrillStatus::NotFound, "route name not registered"))?;
        found.reverse_path(params)
    }

    pub fn reverse_route_full(&self, target: &ReverseUrlTarget<'_>) -> BridgeResult<String> {
        let base = self.reverse_route(target.name, target.params)?;
        format_url(
            &base,
            target.query,
            target.anchor,
            target.scheme,
            target.host,
            target.port,
            target.port > 0,
        )
        .map_err(|st| (st, "reverse_route_full URL formatting failed"))
    }

    pub fn register_pipeline_stage(
        &self,
        phase_raw: u32,
        order: u32,
        key: &str,
        value: &str,
    ) -> BridgeResult<()> {
        let alloc = self.core.require_alloc()?;
        let phase = match phase_raw {
            0 => MandrillPipelinePhase::Before,
            1 => MandrillPipelinePhase::Preconditions,
            2 => MandrillPipelinePhase::After,
            3 => MandrillPipelinePhase::OnExit,
            _ => return Err((MandrillStatus::InvalidArg, "invalid pipeline phase")),
        };
        self.core.stages.push_in(
            alloc,
            self.core.env.handle_capacity(),
            PipelineStage {
                phase,
                order,
                key: key.to_owned(),
                value: value.to_owned(),
            },
            "stages",
        )
    }

    fn assemble_prepared_server<R: HttpServerEnv>(
        &self,
        rt: &MandrillRuntimeInner,
        spec: &HostStartSpec<'_>,
        scope: &PreparedHostScope<R>,
        ctx: Arc<R::Context>,
        propagation: Option<Propagation>,
        router_slot: Arc<MetadataLock<Option<AxumRouter>>>,
    ) -> BridgeResult<PreparedServer<HttpBridgeError, R>> {
        let eff_router = self.core.build_effect_router::<R>(scope)?;
        let inert = build_inert_server::<R>(
            &self.core,
            rt,
            spec.listen,
            spec.cfg,
            eff_router,
            ctx,
            router_slot,
        )?;
        let obs_cfg = self
            .core
            .web_hooks
            .with(|slot| slot.as_ref().and_then(|h| h.observability_config()));
        let eff_server = R::install_otel_hooks(
            &rt.memory,
            &scope.storage,
            inert,
            propagation,
            &self.core,
            obs_cfg,
        )?;
        let cleanup = scope
            .cleanup
            .try_clone()
            .map_err(|e| (map_memory_status(e), "cleanup clone refused"))?;
        let result_frames = scope
            .result_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "result_frames clone refused"))?;
        let prepared = server! {
            source: eff_server,
            memory: &rt.memory,
            region: REGION_SERVER,
            capacity: scope.capacity,
            result_frames: result_frames,
            cleanup: cleanup,
            request_controls: scope.controls,
        }
        .map_err(|err| map_server_config_error(&err))?;
        configure_prepared_server(prepared, &rt.memory, spec.cfg, scope.capacity)
    }

    fn spawn_listener_actor<R: HttpServerEnv>(
        rt: &MandrillRuntimeInner,
        host_eff: Effect<PreparedHostResult<(), HttpBridgeError, R>, Infallible, R>,
        root_env: Arc<R>,
        server_frames: RunFrames,
        port_ready_err: Deferred<(ServerHost, AxumRouter), MandrillStatus>,
        is_live_listener: bool,
    ) -> TrackedTask {
        let env_err = Arc::clone(&rt.env);
        let inflight = is_live_listener.then(|| {
            let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
            crate::event_ring::InFlightGuard::begin_actor(
                Arc::clone(&rt.env),
                crate::event_ring::InFlightMeta {
                    op_id: rt.env.next_actor_op_id(),
                    subsystem: "http-live",
                    label: "http_listener",
                    resource_id: 0,
                    trace_id_hi: trace_hi,
                    trace_id_lo: trace_lo,
                    span_id,
                },
            )
        });
        rt.env.spawn_tracked_handle(async move {
            let _inflight = inflight;
            let exit = effect! {
                run_with_frames;
                program: host_eff,
                environment: root_env,
                frames: server_frames,
            }
            .await;
            let err_status = match exit {
                Exit::Success(res) => {
                    let st = map_server_host_exit_status(&res);
                    drop(res);
                    st
                }
                Exit::Fail(never) => match never {},
                Exit::Interrupted => MandrillStatus::Cancelled,
                Exit::Die(_) | Exit::FinalizationFailed(_) => MandrillStatus::InternalDefect,
            };
            let _ = env_err.complete_deferred_now(&port_ready_err, Exit::Fail(err_status));
        })
    }

    fn start_host_typed<R: HttpServerEnv>(
        &self,
        rt: &MandrillRuntimeInner,
        spec: &HostStartSpec<'_>,
        ctx: &Arc<R::Context>,
        propagation: Option<Propagation>,
    ) -> BridgeResult<LiveServer> {
        let scope = prepare_server_scope_memory::<R>(rt, &self.core, spec)?;
        let router_slot = Arc::new(MetadataLock::new(None));
        let otel_active = propagation.is_some();
        let prepared = self.assemble_prepared_server::<R>(
            rt, spec, &scope, Arc::clone(ctx), propagation, Arc::clone(&router_slot),
        )?;
        let port_ready = Deferred::<(ServerHost, AxumRouter), MandrillStatus>::new();
        let stop_signal = Cancellation::try_new()
            .map_err(|e| (map_memory_status(e), "server stop Cancellation refused"))?;
        let stop_for_host = stop_signal
            .try_clone()
            .map_err(|e| (map_memory_status(e), "server stop Cancellation clone refused"))?;
        let root_env = build_root_server_env::<R>(rt, ctx)?;
        let host_eff = build_prepared_host_effect::<R>(
            prepared,
            &scope.storage,
            &scope.execution,
            HostReadyControls {
                port_ready: port_ready.clone(),
                router_slot,
                stop_signal: stop_for_host,
                core: Arc::clone(&self.core),
                update_bound_port: spec.is_live_listener,
            },
        )?;
        let join_handle = Self::spawn_listener_actor::<R>(
            rt, host_eff, root_env, scope.server_frames, port_ready.clone(), spec.is_live_listener,
        );
        let bound_res = await_deferred_bounded(&rt.env, &port_ready, Duration::from_secs(5))
            .map_err(|st| (st, "effect_server listener startup timed out"))
            .and_then(|bound_exit| match bound_exit {
                Exit::Success(pair) => Ok(pair),
                Exit::Fail(st) => Err((st, "effect_server listener startup failed")),
                Exit::Interrupted => Err((MandrillStatus::Cancelled, "effect_server startup cancelled")),
                Exit::Die(_) | Exit::FinalizationFailed(_) => {
                    Err((MandrillStatus::IoError, "effect_server listener failed to bind"))
                }
            });
        let (bound_host, mounted_router) = match bound_res {
            Ok(pair) => pair,
            Err(err) => {
                let _ = stop_signal.request();
                rt.env.join_task_sync(&join_handle, Duration::from_secs(2));
                return Err(err);
            }
        };
        let port = bound_host.address.port();
        let listen_addr = bound_host.address;
        let max_conns = u64::try_from(scope.capacity.connections).unwrap_or(u64::MAX);
        Ok(LiveServer {
            host: bound_host,
            mounted_router,
            routes_version: spec.routes_version,
            extra_routes_version: spec.extra_routes_version,
            otel_active,
            port,
            listen_addr,
            max_conns,
            is_live: spec.is_live_listener,
            synth_dispatched: 0,
            synth_max_dispatches: scope.synth_max_dispatches,
            stop_signal,
            join_handle: Some(join_handle),
        })
    }

    fn start_host_inner(
        &self,
        rt: &MandrillRuntimeInner,
        listen: SocketAddr,
        is_live_listener: bool,
    ) -> BridgeResult<LiveServer> {
        let cfg = self.core.server_config.with(|v| v.clone());
        let ws_cfg = self.core.ws_config.with(|v| v.clone());
        let ws_routes = self.core.routes.with_slice(|list| {
            list.iter().filter(|r| (r.flags & MANDRILL_ROUTE_FLAG_WEBSOCKET) != 0).count()
        });
        let extra_routes_version = self
            .core
            .web_hooks
            .with(|slot| slot.as_ref().map_or(0, |h| h.extra_routes_version()));
        let mut spec = HostStartSpec {
            listen,
            cfg: &cfg,
            ws_cfg: &ws_cfg,
            ws_routes,
            routes_version: self.core.routes_version.load(Ordering::Acquire),
            extra_routes_version,
            is_live_listener,
            observers: 1,
        };
        if let Some((backend, tracer, propagation)) =
            self.core.otel.active_backend_tracer_and_propagation()
        {
            spec.observers = 2;
            self.start_host_typed::<OtelServerEnv>(rt, &spec, &Arc::new((backend, tracer)), Some(propagation))
        } else {
            self.start_host_typed::<ServerEnv>(rt, &spec, &Arc::new(()), None)
        }
    }

    fn ensure_mounted_router(&self, rt: &MandrillRuntimeInner) -> BridgeResult<AxumRouter> {
        let version = self.core.routes_version.load(Ordering::Acquire);
        let extra_version = self
            .core
            .web_hooks
            .with(|slot| slot.as_ref().map_or(0, |h| h.extra_routes_version()));
        let otel_active = self.core.otel.active_backend_and_propagation().is_some();
        let reused = self.synth_host.with(|slot| {
            let h = slot.as_mut()?;
            if h.routes_version == version
                && h.extra_routes_version == extra_version
                && h.otel_active == otel_active
                && h.synth_dispatched < h.synth_max_dispatches
            {
                h.synth_dispatched = h.synth_dispatched.saturating_add(1);
                Some(h.mounted_router.clone())
            } else {
                None
            }
        });
        if let Some(router) = reused {
            return Ok(router);
        }
        reap_finished_synthetic_tasks(&self.core);
        self.stop_synth_host();
        let listen = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 0));
        let mut started = self.start_host_inner(rt, listen, false)?;
        started.synth_dispatched = 1;
        let router = started.mounted_router.clone();
        self.synth_host.with(|slot| *slot = Some(started));
        Ok(router)
    }

    /// Start a real `effect_server::PreparedServer` on `addr_str`.
    pub fn start_listener(&self, rt: &MandrillRuntimeInner, addr_str: &str) -> BridgeResult<u16> {
        let listen = SocketAddr::from_str(addr_str)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid listen socket address"))?;
        self.stop_synth_host();
        let started = self.start_host_inner(rt, listen, true)?;
        let port = started.port;
        let bound_addr = started.listen_addr;
        let max_conns = i64::try_from(started.max_conns).unwrap_or(i64::MAX);
        if let Some(old) = self.live.with(|slot| slot.replace(started)) {
            self.stop_server_instance(old);
        }
        let mut addr_buf = StackFmt::<64>::new();
        let _ = write!(addr_buf, "{bound_addr}");
        self.core.env.otel_emit_borrowed(
            LogLevel::Info,
            "effect_server::host",
            "http.listener.started",
            &[
                ("addr", SinkFieldValue::Str(addr_buf.as_str())),
                ("tls", SinkFieldValue::Bool(false)),
                ("max_conns", SinkFieldValue::I64(max_conns)),
            ],
        );
        Ok(port)
    }

    /// Inject a zero-port synthetic HTTP request executed through the single authoritative
    /// `effect_server` `Router` + `PreparedServer` + `Effect` pipeline.
    pub fn inject_synthetic_request(
        &self,
        rt: &MandrillRuntimeInner,
        req: &SyntheticHttpRequest<'_>,
    ) -> BridgeResult<u64> {
        if rt.env.is_shutdown_requested() || self.core.shutting_down.load(Ordering::Acquire) {
            return Err((MandrillStatus::Closed, "runtime shutdown requested"));
        }
        let alloc = self.core.require_alloc()?;
        let cap = self.core.env.handle_capacity();
        let mut http_req =
            build_synthetic_http_request(req.method, req.path, req.query, req.headers, req.body)?;
        let mounted_router = self.ensure_mounted_router(rt)?;
        let (csp_nonce, locale_tag, trace_hi, trace_lo, trace_span_id) =
            self.core.apply_before_stages(http_req.headers_mut());
        let req_id = self.core.next_req_id.fetch_add(1, Ordering::Relaxed);
        let map_gate =
            |e: MemoryError| (map_memory_status(e), "synthetic PreparedDeferred gate refused");
        let ready_gate =
            PreparedDeferred::<(), ()>::prepare(&rt.memory, REGION_SERVER, 1).map_err(map_gate)?;
        let done_gate =
            PreparedDeferred::<(), ()>::prepare(&rt.memory, REGION_SERVER, 1).map_err(map_gate)?;
        let on_exit_gate =
            PreparedDeferred::<(), ()>::prepare(&rt.memory, REGION_SERVER, 1).map_err(map_gate)?;
        let ready_ext = ready_gate.try_clone().map_err(map_gate)?;
        let on_exit_ext = on_exit_gate.try_clone().map_err(map_gate)?;
        let done_pending = done_gate.try_clone().map_err(map_gate)?;
        let ready_task = ready_gate.try_clone().map_err(map_gate)?;
        let entered_boundary = Arc::new(AtomicBool::new(false));
        let exts = http_req.extensions_mut();
        exts.insert(RequestMetaExt {
            csp_nonce: csp_nonce.clone(),
            locale_tag,
            trace_hi,
            trace_lo,
            trace_span_id,
            server_port: 0,
            peer_addr: None,
            started_at: Some(Instant::now()),
        });
        exts.insert(ResponseHeaders::default());
        exts.insert(SynthRequestExt(Arc::new(SynthRequestExtInner {
            req_id,
            ready_gate: ready_ext,
            on_exit_gate: on_exit_ext,
            entered_boundary: Arc::clone(&entered_boundary),
        })));
        reap_finished_synthetic_tasks(&self.core);
        let _ = self.core.synthetic_pending.insert_in(alloc, cap, req_id, done_pending, "synthetic_pending")?;
        let synth_eff = build_synthetic_request_effect(SynthTaskSpec {
            core: Arc::clone(&self.core),
            mounted_router,
            http_req,
            req_id,
            csp_nonce,
            ready_gate: ready_task,
            done_gate,
            on_exit_gate,
            entered_boundary,
        });
        let synth_op_id = crate::event_ring::HTTP_SYNTH_OP_BASE | req_id;
        let guard = crate::event_ring::InFlightGuard::begin(
            Arc::clone(&rt.env),
            crate::event_ring::InFlightMeta {
                op_id: synth_op_id,
                subsystem: "http",
                label: "synthetic_request",
                resource_id: req_id,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id: trace_span_id,
            },
        );
        let env_run = Arc::clone(&rt.env);
        let task = rt.env.spawn_tracked_handle(async move {
            let _guard = guard;
            env_run.event_ring.mark_inflight_running(synth_op_id);
            let _ = env_run.run_framed(synth_eff).await;
        });
        if let Err((st, msg, rejected_task)) =
            self.core.synthetic_tasks.try_insert_in(alloc, cap, req_id, task, "synthetic_tasks")
        {
            let _ = self.core.synthetic_pending.remove(&req_id);
            rt.env.join_task_sync(&rejected_task, Duration::from_secs(2));
            return Err((st, msg));
        }
        let _ = await_prepared_deferred_bounded(&rt.env, &ready_gate, Duration::from_secs(5));
        Ok(req_id)
    }

    /// Non-destructive two-phase synthetic response read (`packed = true` for binary headers).
    pub fn read_synthetic_response(
        &self,
        request_id: u64,
        packed: bool,
        headers_cap: usize,
        body_cap: usize,
    ) -> BridgeResult<(u16, Vec<u8>, Vec<u8>, bool)> {
        if let Some(done) = self.core.synthetic_pending.remove(&request_id) {
            let _ = await_prepared_deferred_bounded(&self.core.env, &done, Duration::from_secs(5));
        }
        reap_finished_synthetic_tasks(&self.core);
        let result = self
            .core
            .synthetic_responses
            .get_with(&request_id, |resp| {
                let hdr_bytes = if packed {
                    crate::http_helpers::pack_headers_binary(&resp.headers)
                        .map_err(|st| (st, "packed header encoding failed"))?
                } else {
                    crate::http_helpers::format_headers_text(&resp.headers).into_bytes()
                };
                let fits = headers_cap >= hdr_bytes.len() && body_cap >= resp.body.len();
                Ok((resp.status, hdr_bytes, resp.body.clone(), fits))
            })
            .ok_or((MandrillStatus::NotFound, "synthetic response not found"))??;
        if result.3 {
            let _ = self.core.synthetic_responses.remove(&request_id);
        }
        Ok(result)
    }

    /// Wait for an aborted/discarded synthetic request to finish settling so its
    /// `PreparedRequestStoragePool`, `Scope`, and response slots are released deterministically.
    pub fn drain_synthetic_request(&self, request_id: u64) {
        if let Some(done) = self.core.synthetic_pending.remove(&request_id) {
            let _ = await_prepared_deferred_bounded(&self.core.env, &done, Duration::from_secs(5));
        }
        let _ = self.core.synthetic_responses.remove(&request_id);
        reap_finished_synthetic_tasks(&self.core);
    }

    pub fn request_head(&self, request_id: u64) -> BridgeResult<MandrillHttpRequestHead> {
        self.core
            .active_requests
            .get_with(&request_id, |req| MandrillHttpRequestHead {
                request_id: req.request_id,
                route_id: req.route_id,
                header_count: u32::try_from(req.headers.len()).unwrap_or(u32::MAX),
                method: native_interop::BorrowedSlice::from_slice(req.method.as_bytes()),
                path: native_interop::BorrowedSlice::from_slice(req.path.as_bytes()),
                query: native_interop::BorrowedSlice::from_slice(req.query.as_bytes()),
                csp_nonce: native_interop::BorrowedSlice::from_slice(req.csp_nonce.as_bytes()),
                locale_tag: native_interop::BorrowedSlice::from_slice(req.locale_tag.as_bytes()),
                trace_id_hi: req.trace_hi,
                trace_id_lo: req.trace_lo,
            })
            .ok_or((MandrillStatus::NotFound, "active HTTP request not found"))
    }

    pub fn request_header(&self, request_id: u64, index: u32) -> BridgeResult<MandrillHeaderPair> {
        let idx = usize::try_from(index).map_err(|_| (MandrillStatus::InvalidArg, "index"))?;
        self.core
            .active_requests
            .get_with(&request_id, |req| {
                req.headers.get(idx).map(|(k, v)| MandrillHeaderPair {
                    name: native_interop::BorrowedSlice::from_slice(k.as_bytes()),
                    value: native_interop::BorrowedSlice::from_slice(v.as_bytes()),
                })
            })
            .ok_or((MandrillStatus::NotFound, "active HTTP request not found"))?
            .ok_or((MandrillStatus::NotFound, "header index out of bounds"))
    }

    pub fn request_route_param(&self, request_id: u64, key: &str) -> BridgeResult<String> {
        self.core
            .active_requests
            .get_with(&request_id, |req| {
                req.captures
                    .iter()
                    .find(|(k, _)| k == key)
                    .map(|(_, v)| v.clone())
            })
            .ok_or((MandrillStatus::NotFound, "active HTTP request not found"))?
            .ok_or((MandrillStatus::NotFound, "route capture not found"))
    }

    pub fn request_body(&self, request_id: u64) -> BridgeResult<Vec<u8>> {
        self.core
            .active_requests
            .get_with(&request_id, |req| req.body.clone())
            .ok_or((MandrillStatus::NotFound, "active HTTP request not found"))
    }

    /// Pack the complete active request snapshot matching `cl/mandrill_ffi/http.lisp:%decode-request-snapshot`.
    pub fn request_snapshot(&self, request_id: u64) -> BridgeResult<Vec<u8>> {
        self.core
            .active_requests
            .get_with(&request_id, |req| {
                let mut out = Vec::with_capacity(256 + req.body.len());
                out.extend_from_slice(&req.request_id.to_le_bytes());
                out.extend_from_slice(&req.route_id.to_le_bytes());
                out.extend_from_slice(&req.trace_hi.to_le_bytes());
                out.extend_from_slice(&req.trace_lo.to_le_bytes());
                push_len_str(&mut out, &req.method);
                push_len_str(&mut out, &req.path);
                push_len_str(&mut out, &req.query);
                push_len_str(&mut out, &req.csp_nonce);
                push_len_str(&mut out, &req.locale_tag);
                push_pairs(&mut out, &req.headers);
                push_pairs(&mut out, &req.captures);
                push_len_bytes(&mut out, &req.body);
                out.extend_from_slice(&req.server_port.to_le_bytes());
                out.push(u8::from(req.is_websocket));
                out.push(u8::from(req.secure_transport));
                push_len_str(&mut out, &req.remote_addr);
                push_len_str(&mut out, &req.protocol);
                out
            })
            .ok_or((MandrillStatus::NotFound, "active HTTP request not found"))
    }

    /// Linearly settle an active request with a finite byte body (or 101 WebSocket upgrade).
    pub fn respond_bytes(
        &self,
        request_id: u64,
        status_code: u16,
        flags: u16,
        headers: Vec<(String, String)>,
        content_type: String,
        body: Vec<u8>,
    ) -> BridgeResult<()> {
        self.respond_with_trailers(
            request_id,
            ResponsePayload {
                status_code,
                flags,
                headers,
                content_type,
                body,
            },
            &[],
        )
    }

    fn complete_bytes_response(
        &self,
        request_id: u64,
        payload: ResponsePayload,
        trailers: HeaderMap,
        cookies: Vec<HeaderValue>,
    ) -> BridgeResult<()> {
        let ResponsePayload {
            status_code,
            flags: _flags,
            headers,
            content_type,
            body,
        } = payload;
        let status = StatusCode::from_u16(status_code)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid HTTP status code"))?;
        if !trailers.is_empty() && BodyStatus::new(status).is_err() {
            return Err((
                MandrillStatus::InvalidArg,
                "body-forbidden status cannot emit trailers",
            ));
        }
        let responder = self
            .core
            .active_requests
            .get_mut_with(&request_id, |req| req.responder.take())
            .flatten()
            .ok_or((MandrillStatus::Closed, "HTTP request handle already settled or missing"))?;
        if self.core.env.complete_deferred_now(
            &responder,
            Exit::Success(ClResponse::Bytes {
                status,
                headers,
                content_type,
                body: Bytes::from(body),
                trailers,
                cookies,
            }),
        ) {
            Ok(())
        } else {
            Err((MandrillStatus::Closed, "HTTP request client disconnected"))
        }
    }

    /// Linearly settle an active request with a finite byte body and optional HTTP trailers.
    pub fn respond_with_trailers(
        &self,
        request_id: u64,
        payload: ResponsePayload,
        trailers: &[(String, String)],
    ) -> BridgeResult<()> {
        let trailer_map = parse_header_map(trailers, "invalid HTTP trailer")?;
        self.complete_bytes_response(request_id, payload, trailer_map, Vec::new())
    }

    /// Linearly settle an active request with a finite byte body plus validated `Set-Cookie`
    /// and deletion `Set-Cookie` headers (one uncoalesced `Set-Cookie` field per cookie).
    ///
    /// Upstream boundary: `effect_server::ReplyCookie::{new, deletion}` (`reply.rs:563-590`)
    /// requires `cookie::Cookie<'static>`, which is not re-exported by `effect_server::native`
    /// (`crates/effect_server/src/lib.rs:369`); each cookie is validated fail-closed here and
    /// emitted via `reply! { append_header(SET_COOKIE, cookie), source(rep) }`, matching
    /// `ReplyDraft::set_cookie` / `delete_cookie` (`reply.rs:925-931`) identically.
    pub fn respond_with_cookies(
        &self,
        request_id: u64,
        payload: ResponsePayload,
        set_cookies: &[&str],
        delete_cookies: &[&str],
    ) -> BridgeResult<()> {
        let mut validated = Vec::with_capacity(set_cookies.len().saturating_add(delete_cookies.len()));
        for &raw in set_cookies {
            let (hv, _is_removal) = validate_set_cookie_entry(raw)?;
            validated.push(hv);
        }
        for &raw in delete_cookies {
            validated.push(validate_delete_cookie_entry(raw)?);
        }
        self.complete_bytes_response(request_id, payload, HeaderMap::new(), validated)
    }

    /// Linearly settle an active request with file delivery via `reply! { file_path(...) }` and RFC 9110 byte ranges.
    pub fn respond_file_path(
        &self,
        request_id: u64,
        path: &str,
        content_type: &str,
        headers: Vec<(String, String)>,
    ) -> BridgeResult<()> {
        if path.is_empty() {
            return Err((MandrillStatus::InvalidArg, "file path must be non-empty"));
        }
        if !content_type.is_empty() && HeaderValue::from_str(content_type).is_err() {
            return Err((MandrillStatus::InvalidArg, "invalid file content_type"));
        }
        let _validated = parse_header_map(&headers, "invalid file response header")?;
        let responder = self
            .core
            .active_requests
            .get_mut_with(&request_id, |req| req.responder.take())
            .flatten()
            .ok_or((MandrillStatus::Closed, "HTTP request handle already settled or missing"))?;
        let path_buf = PathBuf::from(path);
        let opened_file = std::fs::File::open(&path_buf).ok();
        if self.core.env.complete_deferred_now(
            &responder,
            Exit::Success(ClResponse::File {
                path: path_buf,
                opened_file,
                content_type: content_type.to_owned(),
                headers,
            }),
        ) {
            Ok(())
        } else {
            Err((MandrillStatus::Closed, "HTTP request client disconnected"))
        }
    }

    /// Linearly settle an active request with a streaming / SSE response backed by `effect_server::stream!`.
    pub fn stream_begin(
        &self,
        request_id: u64,
        status_code: u16,
        flags: u16,
        headers: Vec<(String, String)>,
        content_type: String,
    ) -> BridgeResult<()> {
        let alloc = self.core.require_alloc()?;
        let status = StatusCode::from_u16(status_code)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid HTTP status code"))?;
        let responder = self
            .core
            .active_requests
            .get_mut_with(&request_id, |req| req.responder.take())
            .flatten()
            .ok_or((MandrillStatus::Closed, "HTTP request handle already settled or missing"))?;
        let queue_cap = self.core.server_config.with(|cfg| cfg.body_frames);
        let chunk_queue = AsyncQueue::<StreamItem>::new(QueueCapacity::Bounded(queue_cap));
        if let Err((st, msg, rejected)) = self.core.active_streams.try_insert_in(
            alloc,
            self.core.env.handle_capacity(),
            request_id,
            chunk_queue.clone(),
            "active_streams",
        ) {
            self.core.env.shutdown_queue_now(&rejected, QueueShutdown::Discard);
            let _ = self.core.env.complete_deferred_now(&responder, Exit::Fail(st));
            return Err((st, msg));
        }
        let stream_flags = flags | MANDRILL_RESPONSE_FLAG_STREAM;
        if self.core.env.complete_deferred_now(
            &responder,
            Exit::Success(ClResponse::Stream {
                status,
                flags: stream_flags,
                headers,
                content_type,
                rx: chunk_queue,
            }),
        ) {
            Ok(())
        } else {
            if let Some(q) = self.core.active_streams.remove(&request_id) {
                self.core.env.shutdown_queue_now(&q, QueueShutdown::Discard);
            }
            Err((MandrillStatus::Closed, "HTTP stream client disconnected"))
        }
    }

    pub fn stream_push_chunk(&self, request_id: u64, data: &[u8]) -> BridgeResult<()> {
        let queue = self
            .core
            .active_streams
            .get_with(&request_id, Clone::clone)
            .ok_or((MandrillStatus::NotFound, "HTTP stream handle not found"))?;
        self.core
            .env
            .try_offer_queue_now(&queue, StreamItem::Data(Bytes::copy_from_slice(data)))
            .map_err(|st| {
                if st == MandrillStatus::NoSlot {
                    (st, "HTTP stream backpressure full")
                } else {
                    (st, "HTTP stream closed")
                }
            })
    }

    pub fn stream_finish(&self, request_id: u64) -> BridgeResult<()> {
        self.stream_finish_with_trailers(request_id, &[])
    }

    /// Emit optional terminal HTTP trailers via `BodyWriter::trailers` and close the stream.
    pub fn stream_finish_with_trailers(
        &self,
        request_id: u64,
        trailers: &[(String, String)],
    ) -> BridgeResult<()> {
        let trailer_map = parse_header_map(trailers, "invalid stream trailer")?;
        let Some(queue) = self.core.active_streams.remove(&request_id) else {
            return Err((MandrillStatus::NotFound, "HTTP stream handle not found"));
        };
        if !trailer_map.is_empty() {
            let _ = self
                .core
                .env
                .try_offer_queue_now(&queue, StreamItem::Trailers(trailer_map));
        }
        self.core.env.shutdown_queue_now(&queue, QueueShutdown::Drain);
        Ok(())
    }

    fn ws_send_cmd(&self, conn_id: u64, cmd: OutboundWsCmd) -> BridgeResult<()> {
        let is_close = matches!(cmd, OutboundWsCmd::Close(_, _));
        let queue = self
            .core
            .active_ws
            .get_with(&conn_id, Clone::clone)
            .ok_or((MandrillStatus::NotFound, "WebSocket connection not found"))?;
        self.core.env.try_offer_queue_now(&queue, cmd).map_err(|st| {
            if st == MandrillStatus::NoSlot {
                (st, "WebSocket outbound queue full")
            } else {
                (st, "WebSocket connection closed")
            }
        })?;
        if is_close && let Some(q) = self.core.active_ws.remove(&conn_id) {
            self.core.env.shutdown_queue_now(&q, QueueShutdown::Drain);
        }
        Ok(())
    }

    pub fn ws_send_text(&self, conn_id: u64, text: &str) -> BridgeResult<()> {
        self.ws_send_cmd(conn_id, OutboundWsCmd::Text(text.to_owned()))
    }

    pub fn ws_send_bytes(&self, conn_id: u64, data: &[u8]) -> BridgeResult<()> {
        self.ws_send_cmd(conn_id, OutboundWsCmd::Binary(data.to_vec()))
    }

    pub const fn ws_send_ping(_conn_id: u64, data: &[u8]) -> BridgeResult<()> {
        if data.len() > 125 {
            return Err((MandrillStatus::InvalidArg, "RFC 6455 Ping payload > 125 bytes"));
        }
        Err((
            MandrillStatus::SubsystemDisabled,
            "effect::WebSocket auto-handles Ping/Pong; manual Ping/Pong frames not exposed",
        ))
    }

    pub const fn ws_send_pong(_conn_id: u64, data: &[u8]) -> BridgeResult<()> {
        if data.len() > 125 {
            return Err((MandrillStatus::InvalidArg, "RFC 6455 Pong payload > 125 bytes"));
        }
        Err((
            MandrillStatus::SubsystemDisabled,
            "effect::WebSocket auto-handles Ping/Pong; manual Ping/Pong frames not exposed",
        ))
    }

    pub fn ws_close(&self, conn_id: u64, code: u16, reason: &str) -> BridgeResult<()> {
        let effective_code = if code == 0 { 1000 } else { code };
        self.ws_send_cmd(conn_id, OutboundWsCmd::Close(effective_code, reason.to_owned()))
    }

    /// Gracefully stop any running `effect_server::PreparedServer` and drain/release all 10
    /// regional tables in `REGION_SERVER` before `PreparedMemory::seal().close()`.
    pub fn shutdown(&self) {
        self.core.shutting_down.store(true, Ordering::Release);
        self.core
            .active_ws
            .drain_each(|_, q| self.core.env.shutdown_queue_now(&q, QueueShutdown::Discard));
        self.core
            .active_streams
            .drain_each(|_, q| self.core.env.shutdown_queue_now(&q, QueueShutdown::Discard));
        self.core.active_requests.drain_each(|_, req| {
            if let Some(responder) = req.responder {
                let _ = self
                    .core
                    .env
                    .complete_deferred_now(&responder, Exit::Fail(MandrillStatus::Closed));
            }
        });
        self.core.synthetic_pending.drain_each(|_, done| {
            let _ = done.publish_now(Exit::Fail(()));
        });
        self.core.synthetic_tasks.drain_each(|_, task| {
            self.core.env.join_task_sync(&task, Duration::from_secs(5));
        });
        if let Some(live) = self.live.with(Option::take) {
            self.stop_server_instance(live);
        }
        self.stop_synth_host();
        self.core.active_ws.clear_and_release();
        self.core.active_streams.clear_and_release();
        self.core.active_requests.clear_and_release();
        self.core.synthetic_pending.clear_and_release();
        self.core.synthetic_tasks.clear_and_release();
        self.core.synthetic_responses.clear_and_release();
        self.core.on_exit_log.clear_and_release();
        self.core.stages.clear_and_release();
        self.core.route_validators.clear_and_release();
        self.core.routes.clear_and_release();
    }
}

fn reap_finished_synthetic_tasks(core: &SharedServerCore) {
    loop {
        let done_id = core.synthetic_tasks.with_entries(|entries| {
            entries
                .iter()
                .find(|(_, task)| task.is_finished())
                .map(|(id, _)| *id)
        });
        let Some(id) = done_id else {
            break;
        };
        let _ = core.synthetic_tasks.remove(&id);
    }
}

fn build_synthetic_request_effect(spec: SynthTaskSpec) -> Effect<(), Infallible, MandrillRuntimeEnv> {
    effect_future! {
        once;
        body: move |_cancel| async move {
            let SynthTaskSpec {
                core, mut mounted_router, http_req, req_id, csp_nonce,
                ready_gate, done_gate, on_exit_gate, entered_boundary,
            } = spec;
            let req_method = http_req.method().clone();
            let req_uri = http_req.uri().clone();
            let req_headers = http_req.headers().clone();
            let peer_addr = http_req.extensions().get::<SocketAddr>().copied();
            let mut resp = match mounted_router.call(http_req).await { Ok(r) => r, Err(never) => match never {} };
            let ctx = WebResponseContext {
                nonce: &csp_nonce, method: &req_method, path: req_uri.path(),
                query: req_uri.query(), req_headers: &req_headers, peer_addr,
            };
            core.apply_after_stages(&ctx, &mut resp);
            let status = resp.status().as_u16();
            let resp_headers = collect_http_headers(resp.headers());
            let body_bytes = to_bytes(resp.into_body(), DEFAULT_HTTP_MAX_BODY_BYTES).await.map_or_default(|b| b.to_vec());
            if let Ok(alloc) = core.require_alloc() {
                let _ = core.synthetic_responses.insert_in(
                    alloc, core.env.handle_capacity(), req_id,
                    SettledSyntheticResponse { status, headers: resp_headers, body: body_bytes },
                    "synthetic_responses",
                );
            }
            if entered_boundary.load(Ordering::Acquire) {
                if let Ok(wait) = on_exit_gate.wait()
                    && let Ok(sleep) = core.env.prepared_clock.reserve_sleep(Duration::from_secs(2))
                    && let Ok(tc) = core.env.cancellation.try_clone()
                {
                    let _ = await_with_prepared_timeout(wait, sleep, tc).await;
                }
            } else {
                core.record_on_exit(
                    static_http_method(&req_method),
                    RouteTemplate::wildcard(),
                    "success",
                    "completed",
                    true,
                );
            }
            let _ = ready_gate.publish_now(Exit::Success(()));
            let _ = done_gate.publish_now(Exit::Success(()));
        },
    }
}

fn map_otel_native_error(err: NativeError) -> HttpBridgeError {
    match err {
        NativeError::Memory(mem) => HttpBridgeError::Server(ServerError::Memory(mem)),
        NativeError::Native(defect) => HttpBridgeError::Server(ServerError::Transport(defect)),
        NativeError::NoActiveSpan => {
            HttpBridgeError::Server(ServerError::Invalid(String::from("no active OTel span")))
        }
        NativeError::Parent(msg) => {
            HttpBridgeError::Server(ServerError::Invalid(msg.as_ref().to_owned()))
        }
        NativeError::ProviderClosed => {
            HttpBridgeError::Server(ServerError::Invalid(String::from("OTel provider closed")))
        }
    }
}

/// Map an HTTP `Method` to a static `&'static str` (zero per-request heap allocation).
const fn static_http_method(method: &Method) -> &'static str {
    match *method {
        Method::GET => "GET",
        Method::POST => "POST",
        Method::PUT => "PUT",
        Method::DELETE => "DELETE",
        Method::PATCH => "PATCH",
        Method::HEAD => "HEAD",
        Method::OPTIONS => "OPTIONS",
        Method::CONNECT => "CONNECT",
        Method::TRACE => "TRACE",
        _ => "OTHER",
    }
}

fn matched_route_template(req: &Request) -> RouteTemplate {
    let mut route_buf = StackFmt::<96>::new();
    let has_matched = req.with_extensions(|ext| {
        ext.get::<MatchedPath>().is_some_and(|matched| {
            let _ = route_buf.write_str(matched.as_str());
            true
        })
    });
    if has_matched && !route_buf.as_str().is_empty() {
        RouteTemplate::from_str_trunc(route_buf.as_str())
    } else {
        RouteTemplate::wildcard()
    }
}

struct HttpObsSummary<'a> {
    method: &'static str,
    route: &'a str,
    status: u16,
    bytes: u64,
    ttfb_ms: f64,
    dur_ms: f64,
}

impl<'a> HttpObsSummary<'a> {
    fn from_observation(env: &OtelServerEnv, obs: &'a RequestObservation) -> Self {
        Self {
            method: static_http_method(env.request().method()),
            route: obs.http_route().unwrap_or("/*"),
            status: obs.status_code.unwrap_or(0),
            bytes: obs.encoded_body_bytes.unwrap_or(0),
            ttfb_ms: obs.ttfb_ms().unwrap_or(0.0),
            dur_ms: obs.elapsed.map_or(0.0, |d| d.as_secs_f64() * 1000.0),
        }
    }
}

fn build_http_completed_span_event(
    storage: &EffectConstruction<OtelServerEnv, HttpBridgeError>,
    obs: &RequestObservation,
) -> Effect<(), HttpBridgeError, OtelServerEnv> {
    let outcome = match obs.primary {
        SpanOutcome::Succeeded => "succeeded",
        SpanOutcome::Failed => "failed",
        SpanOutcome::Defected => "defected",
        SpanOutcome::Interrupted => "interrupted",
        SpanOutcome::Abandoned => "abandoned",
    };
    let status = obs.status_code.unwrap_or(0);
    let bytes = obs.encoded_body_bytes.unwrap_or(0);
    let ttfb_ms = obs.ttfb_ms().unwrap_or(0.0);
    // `http.route` is already recorded on the server span by `flush_request_telemetry_to_span`
    // and emitted zero-alloc on structured logs/metrics below.
    otel! {
        event;
        storage: storage,
        name: "http.request.completed",
        attributes: Vec::from([
            KeyValue::new("http.outcome", outcome),
            KeyValue::new(phase_attr::HTTP_BODY_OUTCOME, obs.body_outcome_str()),
            KeyValue::new("http.committed", obs.committed),
            KeyValue::new("http.cleanup_failed", obs.cleanup_failed),
            KeyValue::new(phase_attr::HTTP_CLIENT_DISCONNECTED, obs.client_disconnected),
            KeyValue::new(phase_attr::HTTP_RESPONSE_STATUS_CODE, i64::from(status)),
            KeyValue::new(
                phase_attr::HTTP_RESPONSE_BODY_SIZE,
                i64::try_from(bytes).unwrap_or(i64::MAX),
            ),
            KeyValue::new(phase_attr::HTTP_RESPONSE_TTFB_MS, ttfb_ms),
        ]),
    }
}

fn emit_http_observation_logs(
    core: &SharedServerCore,
    obs: &RequestObservation,
    summary: &HttpObsSummary<'_>,
) {
    core.env.otel_emit_borrowed(
        LogLevel::Info,
        "effect_server::http",
        "http.request.completed",
        &[
            ("method", SinkFieldValue::Str(summary.method)),
            ("route", SinkFieldValue::Str(summary.route)),
            ("status", SinkFieldValue::I64(i64::from(summary.status))),
            (
                "bytes",
                SinkFieldValue::I64(i64::try_from(summary.bytes).unwrap_or(i64::MAX)),
            ),
            ("ttfb_ms", SinkFieldValue::F64(summary.ttfb_ms)),
            ("dur_ms", SinkFieldValue::F64(summary.dur_ms)),
        ],
    );
    if matches!(summary.status, 405 | 413 | 429 | 503) {
        core.env.otel_emit_borrowed(
            LogLevel::Warn,
            "effect_server::http",
            "http.request.rejected",
            &[
                ("method", SinkFieldValue::Str(summary.method)),
                ("route", SinkFieldValue::Str(summary.route)),
                ("status", SinkFieldValue::I64(i64::from(summary.status))),
            ],
        );
    }
    let is_failed = summary.status >= 500
        || matches!(obs.primary, SpanOutcome::Failed | SpanOutcome::Defected);
    if is_failed {
        let phase = if obs.committed { "body_stream" } else { "handler" };
        core.env.otel_emit_borrowed(
            LogLevel::Error,
            "effect_server::http",
            "http.request.failed",
            &[
                ("method", SinkFieldValue::Str(summary.method)),
                ("route", SinkFieldValue::Str(summary.route)),
                ("status", SinkFieldValue::I64(i64::from(summary.status))),
                ("phase", SinkFieldValue::Str(phase)),
                ("committed", SinkFieldValue::Bool(obs.committed)),
            ],
        );
    }
}

fn emit_http_observation_metrics(
    core: &SharedServerCore,
    obs: &RequestObservation,
    summary: &HttpObsSummary<'_>,
) {
    let status_class = http_status_class(summary.status);
    core.env.otel_record_metric_once(
        "http_requests_total",
        MetricKind::Counter,
        &[
            ("method", summary.method),
            ("route", summary.route),
            ("status_class", status_class),
        ],
        MetricValue::Counter(1),
    );
    if let Some(elapsed) = obs.elapsed {
        core.env.otel_record_metric_once(
            "http_request_duration_ms",
            MetricKind::Latency,
            &[("method", summary.method), ("route", summary.route)],
            MetricValue::Latency(elapsed),
        );
    }
    if let Some(ttfb) = obs.ttfb {
        core.env.otel_record_metric_once(
            "http_ttfb_ms",
            MetricKind::Latency,
            &[("method", summary.method), ("route", summary.route)],
            MetricValue::Latency(ttfb),
        );
    }
    let in_flight = core.in_flight_requests.load(Ordering::Acquire);
    let in_flight_f64 = f64::from(u32::try_from(in_flight).unwrap_or(u32::MAX));
    core.env.otel_record_metric_once(
        "http_in_flight_requests",
        MetricKind::Gauge,
        &[],
        MetricValue::Gauge(GaugeValue::Float(in_flight_f64)),
    );
}

fn install_otel_server_hooks(
    mem: &PreparedMemory<'static>,
    storage: &EffectConstruction<OtelServerEnv, HttpBridgeError>,
    srv: Server<HttpBridgeError, OtelServerEnv>,
    propagation: Propagation,
    core: Arc<SharedServerCore>,
    obs_cfg: Option<(String, u32)>,
) -> BridgeResult<Server<HttpBridgeError, OtelServerEnv>> {
    let hooks_storage = storage
        .try_clone()
        .map_err(|e| (map_memory_status(e), "OTel Observability storage clone refused"))?;
    let metadata = |req: &Request, emit: &mut dyn FnMut(PreparedRequestSpan<'_>)| {
        let method = static_http_method(req.method());
        let route = matched_route_template(req);
        let mut name = StackFmt::<128>::new();
        let _ = write!(name, "{method} {}", route.as_str());
        let attrs = [KeyValue::new("http.request.method", method)];
        emit(PreparedRequestSpan {
            name: name.as_str(),
            attributes: &attrs,
        });
    };
    let observe = move |obs: RequestObservation| {
        let step_storage = match hooks_storage.try_clone() {
            Ok(s) => s,
            Err(e) => return Effect::construction_refused(&hooks_storage, e),
        };
        let core_obs = Arc::clone(&core);
        effect_future! {
            exit_with_context;
            storage: &hooks_storage,
            body: move |env: Arc<OtelServerEnv>, native| {
                let span_event = build_http_completed_span_event(&step_storage, &obs);
                let core_inner = Arc::clone(&core_obs);
                let obs_owned = obs.clone();
                async move {
                    let _ = native.run(span_event, Arc::clone(&env)).await;
                    let summary = HttpObsSummary::from_observation(&env, &obs_owned);
                    emit_http_observation_logs(&core_inner, &obs_owned, &summary);
                    emit_http_observation_metrics(&core_inner, &obs_owned, &summary);
                    Exit::Success(())
                }
            },
        }
    };
    let (core_span_name, max_spans) = match obs_cfg {
        Some((name, max)) => {
            let span_name = if name.trim().is_empty() {
                Arc::<str>::from("http.server.request")
            } else {
                Arc::<str>::from(name)
            };
            (span_name, Some(max))
        }
        None => (Arc::<str>::from("http.server.request"), None),
    };
    let hooks_layout =
        Observability::<HttpBridgeError, OtelServerEnv>::control_frame_layout(&metadata, &observe);
    let hooks_frames = mem
        .frames(REGION_SERVER, 1, hooks_layout)
        .map_err(|e| (map_memory_status(e), "Observability frame pool refused"))?;
    let mut observability = Observability::new_prepared(
        &hooks_frames,
        storage,
        propagation,
        core_span_name,
        metadata,
        observe,
        map_otel_native_error,
    )
    .map_err(|e| (map_memory_status(e), "Observability::new_prepared construction refused"))?;
    if let Some(max) = max_spans
        && max > 0
    {
        let max_nz = usize::try_from(max)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((
                MandrillStatus::InvalidConfig,
                "Observability max_concurrent_spans out of range",
            ))?;
        let adm = PreparedProviderAdmission::prepare(mem, REGION_SERVER, max_nz, 0)
            .map_err(|e| (map_memory_status(e), "Observability span admission refused"))?;
        observability = observability.with_prepared_admission(adm, |err| match err {
            PreparedAdmissionError::Memory(mem) => HttpBridgeError::Server(ServerError::Memory(mem)),
            PreparedAdmissionError::Admission(_) => HttpBridgeError::Server(ServerError::Invalid(
                String::from("observability span admission refused"),
            )),
        });
    }
    observability
        .install_prepared(srv)
        .map_err(|err| match err {
            HttpBridgeError::Server(e) => map_server_config_error(&e),
            HttpBridgeError::WsRejected(_) | HttpBridgeError::WebSocket(_) => {
                (MandrillStatus::InternalDefect, "Observability install_prepared failed")
            }
        })
}

fn build_root_server_env<R: HttpServerEnv>(
    rt: &MandrillRuntimeInner,
    ctx: &R::Context,
) -> BridgeResult<Arc<R>> {
    let req_cancel = rt
        .env
        .cancellation
        .try_clone()
        .map_err(|e| (map_memory_status(e), "root request Cancellation clone refused"))?;
    let request = Request::from_native(http::Request::new(Body::empty()), req_cancel)
        .map_err(|e| (map_memory_status(e), "root placeholder Request refused"))?;
    R::build_env(&rt.env, request, ctx)
        .map_err(|e| (map_memory_status(e), "root server environment construction refused"))
}

fn render_bridge_error_reply<R: HttpServerEnv>(err: HttpBridgeError) -> Reply<HttpBridgeError, R> {
    match err {
        HttpBridgeError::WsRejected(resp) => reply! { native(*resp) },
        HttpBridgeError::Server(e) => {
            let mut msg = StackFmt::<256>::new();
            let _ = write!(msg, "{e}");
            reply! {
                native(build_native_bytes_response(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    &[],
                    "text/plain",
                    Bytes::copy_from_slice(msg.as_str().as_bytes()),
                ))
            }
        }
        HttpBridgeError::WebSocket(e) => {
            let mut msg = StackFmt::<256>::new();
            let _ = write!(msg, "{e:?}");
            reply! {
                native(build_native_bytes_response(
                    StatusCode::BAD_REQUEST,
                    &[],
                    "text/plain",
                    Bytes::copy_from_slice(msg.as_str().as_bytes()),
                ))
            }
        }
    }
}

fn build_server_policy<R: HttpServerEnv>(
    core: &Arc<SharedServerCore>,
    cfg: &ServerConfig,
) -> ServerPolicy<HttpBridgeError, R> {
    let base = server! {
        policy;
        body_policy: BodyPolicy { frames: cfg.body_frames, chunk_bytes: cfg.body_chunk_bytes },
        host_policy: HostPolicy { drain: cfg.drain_timeout },
        native_error: HttpBridgeError::Server,
        on_error: |err: HttpBridgeError| effect_sync! { once; body: move || render_bridge_error_reply(err), },
    };
    let core_exit = Arc::clone(core);
    server! {
        policy;
        source: base,
        on_exit: move |_env: &R, req: &Request, completion: &RequestCompletion<HttpBridgeError>| {
            let core = Arc::clone(&core_exit);
            let method = static_http_method(req.method());
            let route = matched_route_template(req);
            let on_exit_gate = req.with_extensions(|ext| {
                ext.get::<SynthRequestExt>()
                    .and_then(|s| s.on_exit_gate.try_clone().ok())
            });
            let outcome = match &completion.exit {
                Exit::Success(()) => "success",
                Exit::Fail(_) => "fail",
                Exit::Die(_) => "die",
                Exit::Interrupted => "interrupted",
                Exit::FinalizationFailed(_) => "finalization_failed",
            };
            let body_outcome = match completion.body {
                BodyOutcome::Open => "open",
                BodyOutcome::Completed => "completed",
                BodyOutcome::Disconnected => "disconnected",
                BodyOutcome::Failed => "failed",
            };
            let committed = completion.committed;
            effect_sync! {
                once;
                body: move || {
                    let _ = core.in_flight_requests.try_update(
                        Ordering::AcqRel,
                        Ordering::Acquire,
                        |n| Some(n.saturating_sub(1)),
                    );
                    core.record_on_exit(method, route, outcome, body_outcome, committed);
                    if let Some(gate) = on_exit_gate {
                        let _ = gate.publish_now(Exit::Success(()));
                    }
                },
            }
        },
    }
}

fn build_inert_server<R: HttpServerEnv>(
    core: &Arc<SharedServerCore>,
    rt: &MandrillRuntimeInner,
    listen: SocketAddr,
    cfg: &ServerConfig,
    eff_router: Router<HttpBridgeError, R>,
    ctx: Arc<R::Context>,
    router_slot: Arc<MetadataLock<Option<AxumRouter>>>,
) -> BridgeResult<Server<HttpBridgeError, R>> {
    let core_before = Arc::clone(core);
    let core_after = Arc::clone(core);
    let core_configure = Arc::clone(core);
    let rt_env = Arc::clone(&rt.env);
    let policy = build_server_policy::<R>(core, cfg);
    let binding = server! {
        request_binding;
        body: move |req: Request| {
            let rt_env = Arc::clone(&rt_env);
            let ctx = Arc::clone(&ctx);
            effect_try_sync! {
                once;
                body: move || {
                    req.with_extensions(|ext| {
                        if let Some(s) = ext.get::<SynthRequestExt>() {
                            s.entered_boundary.store(true, Ordering::Release);
                        }
                    });
                    R::build_env(&rt_env, req, &ctx)
                        .map_err(|e| HttpBridgeError::Server(ServerError::Memory(e)))
                },
                on_error: core::convert::identity,
            }
        },
    };
    let mut srv = server! {
        policy: policy,
        environment: binding,
        listen: listen,
        protocols: cfg.protocols,
        routes: eff_router,
        before_routing: move |routing: RoutingRequest, _scope| {
            let core = Arc::clone(&core_before);
            effect_sync! {
                once;
                body: move || apply_before_routing(&core, routing),
            }
        },
        after_response: move |req: Request, resp: http::Response<Body>| {
            let core = Arc::clone(&core_after);
            effect_sync! {
                once;
                body: move || apply_after_response(&core, &req, resp),
            }
        },
        configure_app: move |app: AxumRouter| {
            let app = match core_configure.web_hooks.with(|slot| slot.clone()) {
                Some(hooks) => hooks.mount_extra_routes(app),
                None => app,
            };
            router_slot.with(|slot| *slot = Some(app.clone()));
            Ok(app)
        },
    }
    .map_err(|err| map_server_config_error(&err))?;
    if let Some(h1_to) = cfg.http1_header_timeout {
        srv = server! { source: srv, http1_header_timeout: h1_to, };
    }
    if let Some(overload) = cfg.overload_reply {
        srv = server! { source: srv, overload: overload, };
    }
    Ok(srv)
}

fn configure_prepared_server<R: HttpServerEnv>(
    mut prepared: PreparedServer<HttpBridgeError, R>,
    mem: &PreparedMemory<'static>,
    cfg: &ServerConfig,
    capacity: PreparedHostCapacity,
) -> BridgeResult<PreparedServer<HttpBridgeError, R>> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "PreparedServer storage preparation failed");
    let requests = capacity.connections.saturating_mul(capacity.requests_per_connection).max(1);
    let storage_requests = requests.saturating_add(1);
    let snapshots = PreparedRequestStorageCapacity::builtin_snapshots_for(storage_requests)
        .map_err(map_mem)?
        .saturating_add(storage_requests.saturating_mul(2));
    let req_storage = PreparedRequestStoragePool::prepare(
        mem,
        REGION_SERVER,
        PreparedRequestStorageCapacity {
            requests: storage_requests,
            snapshots,
        },
    )
    .map_err(map_mem)?;
    prepared = server! { prepared_configure; source: prepared, request_storage(req_storage) }
        .map_err(map_mem)?;
    prepared = install_endpoint_byte_pools(prepared, mem, storage_requests)?;
    prepared = install_observer_batch_admission(prepared, mem, requests)?;
    let resp_headers = Arc::new(
        PreparedResponseHeadersPool::prepare(mem, REGION_SERVER, storage_requests).map_err(map_mem)?,
    );
    prepared = server! { prepared_configure; source: prepared, response_headers_pool(resp_headers) };
    if cfg.http1_limits.is_some() || cfg.http2_limits.is_some() {
        let limits = PreparedHttpLimits {
            http1: cfg.http1_limits,
            http2: cfg.http2_limits,
        };
        prepared = server! { prepared_configure; source: prepared, http_limits(limits) }
            .map_err(|err| map_server_config_error(&err))?;
    }
    if let Some(reset) = cfg.http2_reset_limits {
        prepared = server! { prepared_configure; source: prepared, http2_reset_limits(reset) }
            .map_err(|err| map_server_config_error(&err))?;
    }
    if cfg.first_head_timeout.is_some() || cfg.idle_timeout.is_some() {
        let timeouts = PreparedHttpTimeouts {
            first_head: cfg.first_head_timeout,
            idle: cfg.idle_timeout,
        };
        prepared = server! { prepared_configure; source: prepared, http_timeouts(timeouts) };
    }
    if let Some(resp_limits) = cfg.response_limits {
        prepared = server! { prepared_configure; source: prepared, response_limits(resp_limits) };
    }
    if let Some(q) = cfg.request_queue {
        let gate = Arc::new(
            PreparedSemaphore::prepare(mem, REGION_SERVER, q.capacity, 1, q.waiters)
                .map_err(|_| (MandrillStatus::MemoryUnderbudget, "request_queue semaphore refused"))?,
        );
        prepared = server! { prepared_configure; source: prepared, request_queue(gate, q.wait) };
    }
    if cfg.enable_body_channels {
        prepared = install_prepared_body_pools(prepared, mem, cfg, requests)?;
    }
    Ok(prepared)
}

fn install_optional_body_pools<R: HttpServerEnv>(
    mut prepared: PreparedServer<HttpBridgeError, R>,
    mem: &PreparedMemory<'static>,
    cfg: &ServerConfig,
    requests: usize,
) -> BridgeResult<PreparedServer<HttpBridgeError, R>> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "PreparedServer body pool setup failed");
    if cfg.enable_native_bytes_pool {
        let nb = PreparedNativeBytesPool::prepare(
            mem,
            REGION_SERVER,
            PreparedNativeBytesCapacity {
                buffers: requests.max(2),
                bytes_per_buffer: cfg.body_chunk_bytes.get(),
            },
        )
        .map_err(map_mem)?;
        prepared = server! { prepared_configure; source: prepared, native_bytes_pool(nb) }
            .map_err(map_mem)?;
    }
    if cfg.enable_json_writer_pool {
        let jw_cap = PreparedJsonWriterCapacity {
            writers: requests.max(1),
            output_bytes: 0,
            name_bytes: 1024,
            names: 32,
            depth: 32,
            tree_frames: 32,
            boundaries: 8,
        };
        let sink_frames = mem
            .frames(
                REGION_SERVER,
                requests.max(1),
                PreparedServer::<HttpBridgeError, R>::json_writer_sink_layout(),
            )
            .map_err(map_mem)?;
        let jw = Arc::new(
            PreparedJsonWriterPool::prepare(mem, REGION_SERVER, jw_cap, sink_frames)
                .map_err(map_mem)?,
        );
        prepared = server! { prepared_configure; source: prepared, json_writer_pool(jw) }
            .map_err(map_mem)?;
    }
    Ok(prepared)
}

fn install_prepared_body_pools<R: HttpServerEnv>(
    mut prepared: PreparedServer<HttpBridgeError, R>,
    mem: &PreparedMemory<'static>,
    cfg: &ServerConfig,
    requests: usize,
) -> BridgeResult<PreparedServer<HttpBridgeError, R>> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "PreparedServer body pool setup failed");
    let bc_cap = PreparedBodyChannelCapacity {
        channels: requests,
        payloads_per_channel: cfg.body_frames.get(),
        writers_per_channel: 2,
        blocking_sinks_per_channel: 1,
    };
    let bc_demand = prepared.body_channel_demand(bc_cap).map_err(map_mem)?;
    let q_clean_bufs = requests
        .saturating_mul(
            bc_demand
                .shutdown_cleanup_buffers_per_channel
                .saturating_add(bc_demand.receiver_cleanup_buffers_per_channel)
                .saturating_add(bc_demand.cleanup_buffers_per_writer.saturating_mul(2)),
        )
        .max(4);
    let q_panics = requests
        .saturating_mul(
            bc_demand
                .shutdown_diagnostics_per_channel
                .saturating_add(bc_demand.receiver_diagnostics_per_channel)
                .saturating_add(bc_demand.diagnostics_per_writer.saturating_mul(2)),
        )
        .max(4);
    let q_cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<QueueError>::prepare(mem, REGION_SERVER, q_clean_bufs, 4)
            .map_err(map_mem)?,
        mem.frames(REGION_SERVER, q_clean_bufs, PreparedCleanupPool::<QueueError>::frame_layout())
            .map_err(map_mem)?,
    );
    let q_panic_pool = PreparedPanicPool::prepare(
        mem,
        REGION_SERVER,
        PreparedPanicConfig {
            slots: q_panics,
            bytes_per_message: MemBytes::new(256),
            overflow: PanicMessageOverflow::Utf8Prefix,
        },
    )
    .map_err(map_mem)?;
    prepared = server! {
        prepared_configure;
        source: prepared,
        body_channels(mem, REGION_SERVER, bc_cap, &q_cleanup, &q_panic_pool)
    }
    .map_err(map_mem)?;
    install_optional_body_pools(prepared, mem, cfg, requests)
}

fn apply_before_routing(core: &SharedServerCore, mut routing: RoutingRequest) -> RoutingRequest {
    let _ = core.in_flight_requests.fetch_add(1, Ordering::AcqRel);
    let (csp_nonce, locale_tag, trace_hi, trace_lo, trace_span_id) =
        core.apply_before_stages(&mut routing.parts_mut().headers);
    let peer_addr = routing.parts().extensions.get::<SocketAddr>().copied();
    let port = u16::try_from(core.bound_port.load(Ordering::Relaxed)).unwrap_or(0);
    if let Ok(req) = routing.try_request() {
        req.insert_extension(RequestMetaExt {
            csp_nonce,
            locale_tag,
            trace_hi,
            trace_lo,
            trace_span_id,
            server_port: port,
            peer_addr,
            started_at: Some(Instant::now()),
        });
    }
    routing
}

fn apply_after_response(
    core: &SharedServerCore,
    req: &Request,
    mut resp: http::Response<Body>,
) -> http::Response<Body> {
    let (nonce, peer_addr, started_at) = req.with_extensions(|e| {
        let meta = e.get::<RequestMetaExt>();
        let n = meta.map_or_default(|m| m.csp_nonce.clone());
        let p = e
            .get::<SocketAddr>()
            .copied()
            .or_else(|| meta.and_then(|m| m.peer_addr));
        let s = meta.and_then(|m| m.started_at);
        (n, p, s)
    });
    let ctx = WebResponseContext {
        nonce: &nonce,
        method: req.method(),
        path: req.uri().path(),
        query: req.uri().query(),
        req_headers: req.headers(),
        peer_addr,
    };
    core.apply_after_stages(&ctx, &mut resp);
    record_response_status(req, resp.status().as_u16());
    if let Some(cl_len) = resp
        .headers()
        .get(CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.parse::<u64>().ok())
    {
        record_encoded_body_size(req, cl_len);
    }
    if let Some(started) = started_at {
        record_ttfb(req, started.elapsed());
    }
    resp
}

struct HostReadyControls {
    port_ready: Deferred<(ServerHost, AxumRouter), MandrillStatus>,
    router_slot: Arc<MetadataLock<Option<AxumRouter>>>,
    stop_signal: Cancellation,
    core: Arc<SharedServerCore>,
    update_bound_port: bool,
}

fn build_prepared_host_effect<R: HttpServerEnv>(
    prepared: PreparedServer<HttpBridgeError, R>,
    storage: &EffectConstruction<R, HttpBridgeError>,
    execution: &PreparedScopedExecution<HttpBridgeError>,
    ready: HostReadyControls,
) -> BridgeResult<Effect<PreparedHostResult<(), HttpBridgeError, R>, Infallible, R>> {
    let HostReadyControls {
        port_ready,
        router_slot,
        stop_signal,
        core,
        update_bound_port,
    } = ready;
    server! {
        with_host;
        source: prepared,
        storage: storage,
        execution: execution,
        body: move |host: ServerHost| {
            let port_ready = port_ready.clone();
            let router_slot = Arc::clone(&router_slot);
            let stop_signal = stop_signal.try_clone().ok();
            let core = Arc::clone(&core);
            let wait_host = host.try_clone();
            effect_try_future! {
                once;
                body: move |cancel| async move {
                    if update_bound_port {
                        core.bound_port
                            .store(u64::from(host.address.port()), Ordering::Relaxed);
                    }
                    let mounted = router_slot.with(Option::take);
                    if let Some(router) = mounted {
                        let _ = core
                            .env
                            .complete_deferred_now(&port_ready, Exit::Success((host, router)));
                    } else {
                        let _ = core.env.complete_deferred_now(
                            &port_ready,
                            Exit::Fail(MandrillStatus::InternalDefect),
                        );
                    }
                    if let Some(sig) = stop_signal {
                        let _ = race_futures(cancel.cancelled(), sig.cancelled()).await;
                    } else {
                        let _ = cancel.cancelled().await;
                    }
                    if let Ok(h) = wait_host {
                        h.stop();
                    }
                    Ok::<(), HttpBridgeError>(())
                },
                on_error: core::convert::identity,
            }
        },
    }
    .map_err(|e| (map_memory_status(e), "PreparedServer::with_host admission refused"))
}

const fn map_server_host_exit_status(exit: &Exit<(), HttpBridgeError>) -> MandrillStatus {
    match exit {
        Exit::Fail(HttpBridgeError::Server(ServerError::Memory(mem))) => map_memory_status(*mem),
        Exit::Fail(HttpBridgeError::Server(ServerError::Io(_))) => MandrillStatus::IoError,
        Exit::Fail(
            HttpBridgeError::Server(_)
            | HttpBridgeError::WsRejected(_)
            | HttpBridgeError::WebSocket(_),
        ) => MandrillStatus::ProtocolError,
        Exit::Interrupted => MandrillStatus::Cancelled,
        Exit::Die(_) | Exit::FinalizationFailed(_) | Exit::Success(()) => {
            MandrillStatus::InternalDefect
        }
    }
}

const fn map_server_config_error(err: &ServerError) -> (MandrillStatus, &'static str) {
    match err {
        ServerError::Memory(mem) => (map_memory_status(*mem), "effect_server memory refusal"),
        ServerError::Configuration(_) | ServerError::StaticConfiguration(_) => {
            (MandrillStatus::InvalidConfig, "effect_server configuration rejected")
        }
        ServerError::Io(_) => (MandrillStatus::IoError, "effect_server I/O error"),
        ServerError::Missing(_)
        | ServerError::Duplicate(_)
        | ServerError::Invalid(_)
        | ServerError::Limit(_)
        | ServerError::OutputLimit(_)
        | ServerError::BodyClaimed
        | ServerError::FormPolicyConflict
        | ServerError::Disconnected
        | ServerError::Provider(_)
        | ServerError::Transport(_)
        | ServerError::WebSocketUpgrade(_)
        | ServerError::Multipart(_)
        | ServerError::MultipartRejection(_)
        | ServerError::SharedInput(_)
        | ServerError::Schema(_) => (MandrillStatus::ProtocolError, "effect_server protocol error"),
    }
}

fn collect_http_headers(headers: &HeaderMap) -> Vec<(String, String)> {
    headers
        .iter()
        .filter_map(|(k, v)| {
            v.to_str()
                .ok()
                .map(|val| (k.as_str().to_owned(), val.to_owned()))
        })
        .collect()
}

struct SelectedHostPlan {
    capacity: PreparedHostCapacity,
    controls: PreparedRequestControlCapacity,
    exec: PreparedHostExecutionDemand,
    work_layout: Layout,
    cleanup_layout: Layout,
    recipe_layout: Layout,
    cb_layout: Layout,
    panic_cfg: PreparedPanicConfig,
    ws_conns: usize,
}

fn build_request_controls(requests: usize) -> PreparedRequestControlCapacity {
    PreparedRequestControlCapacity {
        inner_responses: 1,
        classification_receivers: 3,
        classification_versions: 3,
        selection_receivers: 2,
        selection_versions: 2,
        body_records: requests
            .saturating_mul(PreparedHostExecutionDemand::BODY_RECORDS_PER_REQUEST)
            .max(PreparedHostExecutionDemand::BODY_RECORDS_PER_REQUEST),
        body_listeners: 2,
    }
}

struct WsBundleShape {
    transport_layout: Layout,
    recipe_frames: usize,
    cleanup_buffers: usize,
    cleanup_entries: usize,
    meta_cap: WebSocketMetadataCapacity,
    mem_cap: WebSocketMemoryCapacity,
}

fn ws_bundle_shape<R: HttpServerEnv>(
    ws_cfg: &WsConfig,
    ws_conns: usize,
    ws_routes: usize,
) -> Result<WsBundleShape, MemoryError> {
    let layouts = WebSocketPolicy::<HttpBridgeError, R>::frame_layouts()?;
    let min_transport = Layout::from_size_align(1024, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let transport_layout = layout_envelope(&[layouts.transport_frame, min_transport])?;
    let recipe_frames = ws_conns
        .saturating_mul(layouts.transport_frames_per_upgrade.saturating_add(6))
        .saturating_add(4);
    let cleanup_buffers = ws_conns.saturating_mul(2).saturating_add(4);
    let meta_cap = WebSocketMetadataCapacity {
        uris: 1,
        uri_bytes: 64,
        protocol_sets: ws_routes.saturating_add(2),
        protocols_per_set: ws_cfg.protocols.len().max(1),
        protocol_bytes: ws_cfg.max_protocol_bytes(),
        close_descriptions: ws_conns.saturating_mul(2).saturating_add(2),
        close_description_bytes: 256,
    };
    let mem_cap = WebSocketMemoryCapacity {
        connections: ws_conns,
        operations: NonZeroUsize::MIN.saturating_add(3),
        send_waiters: 4,
        receive_waiters: 4,
        close_waiters: 2,
        drain_listeners: 2,
        retained_messages: ws_conns.max(1),
        message_bytes: ws_cfg.max_message_bytes.get(),
    };
    Ok(WsBundleShape {
        transport_layout,
        recipe_frames,
        cleanup_buffers,
        cleanup_entries: 4,
        meta_cap,
        mem_cap,
    })
}

fn ws_extra_partition_bytes<R: HttpServerEnv>(
    ws_cfg: &WsConfig,
    ws_conns: usize,
    ws_routes: usize,
) -> Result<usize, MemoryError> {
    if ws_routes == 0 {
        return Ok(0);
    }
    let shape = ws_bundle_shape::<R>(ws_cfg, ws_conns, ws_routes)?;
    let d = WebSocketUpgradeMemory::partition_demand(ws_conns, 4)?
        .checked_add(frame_pool_demand(shape.recipe_frames, shape.transport_layout)?)?
        .checked_add(prepared_cleanup_pool_demand::<WebSocketError>(
            shape.cleanup_buffers,
            shape.cleanup_entries,
        )?)?
        .checked_add(frame_pool_demand(
            shape.cleanup_buffers,
            PreparedCleanupPool::<WebSocketError>::frame_layout(),
        )?)?;
    Ok(d.bytes
        .get()
        .saturating_add(WebSocketMetadataMemory::storage_bytes(shape.meta_cap)?.get())
        .saturating_add(WebSocketMemory::storage_bytes(shape.mem_cap)?.get()))
}

fn prepared_deferred_unit_demand() -> Result<PartitionDemand, MemoryError> {
    let payload = PreparedDeferred::<(), ()>::storage_bytes(1)?;
    let headers = PartitionDemand::for_repeated_layout(Layout::new::<usize>(), 4)?;
    Ok(PartitionDemand {
        bytes: payload.checked_add(headers.bytes)?,
        alignment: headers.alignment,
        allocations: 4,
    })
}

fn estimate_plan_bytes<R: HttpServerEnv>(
    plan: &SelectedHostPlan,
    cfg: &ServerConfig,
    ws_cfg: &WsConfig,
    ws_routes: usize,
    observers: usize,
    is_live_listener: bool,
) -> Result<usize, MemoryError> {
    let requests = plan
        .capacity
        .connections
        .saturating_mul(plan.capacity.requests_per_connection)
        .max(1);
    let storage_requests = requests.saturating_add(1);
    let snapshots = PreparedRequestStorageCapacity::builtin_snapshots_for(storage_requests)?
        .saturating_add(storage_requests.saturating_mul(2));
    let scope_demand = plan.exec.scope_limits.pool_demand::<HttpBridgeError>(plan.exec.scopes)?;
    let mut d = PreparedServer::<HttpBridgeError, R>::host_partition_demand_with_request_controls(
        plan.capacity,
        plan.controls,
        observers,
    )?
    .checked_add(PreparedRequestStoragePool::partition_demand(
        PreparedRequestStorageCapacity {
            requests: storage_requests,
            snapshots,
        },
    )?)?
    .checked_add(endpoint_byte_pools_demand(storage_requests)?)?
    .checked_add(observer_batch_admission_demand()?)?
    .checked_add(PreparedResponseHeadersPool::partition_demand(storage_requests)?)?
    .checked_add(frame_pool_demand(plan.exec.result_frames, plan.exec.result_frame_layout)?)?
    .checked_add(frame_pool_demand(plan.exec.recipe_frames, plan.recipe_layout)?)?
    .checked_add(frame_pool_demand(plan.exec.scope_callback_frames, plan.cb_layout)?)?
    .checked_add(frame_pool_demand(plan.exec.cleanup_buffers, plan.exec.cleanup_frame_layout)?)?
    .checked_add(run_frames_demand(
        plan.exec.work_frames,
        plan.work_layout,
        plan.exec.cleanup_run_frames,
        plan.cleanup_layout,
        plan.exec.detached_cancellation_slots,
        plan.exec.cancellation_listeners_per_slot,
        plan.exec.child_cancellation_nodes,
        plan.exec.child_cancellation_groups,
    )?)?
    .checked_add(prepared_cleanup_pool_demand::<HttpBridgeError>(
        plan.exec.cleanup_buffers,
        plan.exec.cleanup_entries_per_buffer,
    )?)?
    .checked_add(prepared_panic_pool_demand(plan.panic_cfg)?)?;
    if observers > 1 {
        let hook_layout = otel_hooks_control_frame_layout_estimate();
        d = d.checked_add(frame_pool_demand(1, hook_layout)?)?;
        d = d.checked_add(observability_admission_demand()?)?;
    }
    if !is_live_listener {
        d = d.checked_add(
            prepared_deferred_unit_demand()?.checked_mul(requests.saturating_mul(3))?,
        )?;
    }
    if cfg.enable_body_channels {
        let bc_cap = PreparedBodyChannelCapacity {
            channels: requests,
            payloads_per_channel: cfg.body_frames.get(),
            writers_per_channel: 2,
            blocking_sinks_per_channel: 1,
        };
        let policy = BodyPolicy {
            frames: cfg.body_frames,
            chunk_bytes: cfg.body_chunk_bytes,
        };
        d = d.checked_add(bc_cap.partition_demand(policy)?)?;
        if cfg.enable_native_bytes_pool {
            d = d.checked_add(
                PreparedNativeBytesCapacity {
                    buffers: requests.max(2),
                    bytes_per_buffer: cfg.body_chunk_bytes.get(),
                }
                .partition_demand()?,
            )?;
        }
    }
    let mut total = d
        .bytes
        .get()
        .saturating_add(scope_demand.storage_payload.get())
        .saturating_add(ws_extra_partition_bytes::<R>(ws_cfg, plan.ws_conns, ws_routes)?);
    if let Some(q) = cfg.request_queue {
        total = total.saturating_add(PreparedSemaphore::storage_bytes(q.waiters)?.get());
    }
    if cfg.enable_json_writer_pool {
        total = total.saturating_add(64 * 1024 * requests);
    }
    Ok(total)
}

fn compute_plan_layouts<R: HttpServerEnv>(
    exec: &PreparedHostExecutionDemand,
    ws_routes: usize,
    observers: usize,
) -> Result<(Layout, Layout, Layout), MemoryError> {
    let min_work = Layout::from_size_align(2048, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let sleep_layout = TokioClock::sleep_frame_layout();
    let work_layout = layout_envelope(&[exec.work_frame_layout, sleep_layout, min_work])?;
    let cleanup_layout = layout_envelope(&[exec.cleanup_run_frame_layout, sleep_layout, min_work])?;
    let mut recipe_layout = exec.recipe_frame_layout;
    let min_recipe = Layout::from_size_align(1024, 64).map_err(|_| MemoryError::InvalidLayout)?;
    if observers > 1 {
        recipe_layout =
            layout_envelope(&[recipe_layout, Otel::span_hook_frame_layout(), min_recipe])?;
    }
    if ws_routes > 0 {
        let ws_layouts = WebSocketPolicy::<HttpBridgeError, R>::frame_layouts()?;
        recipe_layout = layout_envelope(&[recipe_layout, ws_layouts.policy_capture, min_recipe])?;
    }
    Ok((work_layout, cleanup_layout, recipe_layout))
}

/// `RequestHooks::install` (`around_selection`) per-request recipe frames:
/// `select_request_span` (1) + `bind` (1) + `capture_active_request_in` (1) +
/// `Otel::span_staged_in` (`parent_span` 1 + `bind` 1 + `with_span_in` 2) = 7.
const OTEL_AROUND_SELECTION_RECIPES: usize = 7;
/// Optional `Observability::with_prepared_admission` (`prepared_independent`) per-request recipes:
/// `acquire` (1) + `bind` (1) + `release` (1) = 3.
const OTEL_ADMISSION_RECIPES: usize = 3;
/// One active sequential `phase_span_in` (`Otel::child_span_in`) recipe frames:
/// `parent_span` (1) + `bind` (1) + `observed` (1) + `with_span_in` (2) = 5.
const OTEL_PHASE_SPAN_RECIPES: usize = 5;
/// Peak simultaneous `EffectConstruction` recipe frames per concurrent request added by
/// `effect_otel::server` hooks beyond `PreparedServer::host_execution_demand` (which only
/// accounts for `observers` in cleanup-failure buffer entries).
const OTEL_RECIPE_FRAMES_PER_REQUEST: usize =
    OTEL_AROUND_SELECTION_RECIPES + OTEL_ADMISSION_RECIPES + OTEL_PHASE_SPAN_RECIPES;
/// Host-level `EffectConstruction` recipe headroom for `observe_completion_with_hooks`
/// (`summary` 1 + `bind` 1 + `Otel::envelope_in` 4 + `observe` 1 + `otel! { event; ... }` 1 = 8)
/// overlapping with request teardown.
const OTEL_HOST_RECIPE_HEADROOM: usize = 8;
/// Additional `RunFrames` per concurrent request for `capture_active_request_in` /
/// `phase_span_in` `exit_with_context` + `native.run` nesting beyond `host_execution_demand`.
/// Structured logs and metrics run zero-frame via `otel_emit_borrowed` / `otel_record_metric_once`.
const OTEL_RUN_FRAMES_PER_REQUEST: usize = 10;
/// Host-level `RunFrames` headroom for post-response `observe_completion_with_hooks` `otel! { event; ... }`.
const OTEL_HOST_RUN_FRAME_HEADROOM: usize = 8;

/// Compiler-derived `Observability::control_frame_layout` upper bound matching
/// `install_otel_server_hooks` (`metadata` captures `()`, `observe` captures
/// `(EffectConstruction<OtelServerEnv, HttpBridgeError>, Arc<SharedServerCore>)`).
fn otel_hooks_control_frame_layout_estimate() -> Layout {
    let sample_meta = |_req: &Request, _emit: &mut dyn FnMut(PreparedRequestSpan<'_>)| {};
    let sample_cap: Option<(
        EffectConstruction<OtelServerEnv, HttpBridgeError>,
        Arc<SharedServerCore>,
    )> = None;
    let sample_obs =
        move |_obs: RequestObservation| -> Effect<(), HttpBridgeError, OtelServerEnv> {
            let _ = sample_cap.is_some();
            effect_sync! { once; body: || (), }
        };
    Observability::<HttpBridgeError, OtelServerEnv>::control_frame_layout(
        &sample_meta,
        &sample_obs,
    )
}

/// Partition demand for `PreparedProviderAdmission::prepare(mem, REGION_SERVER, max_nz, 0)`
/// when `Observability` span admission is configured.
fn observability_admission_demand() -> Result<PartitionDemand, MemoryError> {
    effect_server::partition_demand::provider_admission_demand(0)
}

fn build_host_plan_for_capacity<R: HttpServerEnv>(
    cap: PreparedHostCapacity,
    ws_routes: usize,
    observers: usize,
    is_live_listener: bool,
) -> Result<SelectedHostPlan, MemoryError> {
    let requests = cap
        .connections
        .checked_mul(cap.requests_per_connection)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let controls = build_request_controls(requests);
    let mut exec =
        PreparedServer::<HttpBridgeError, R>::host_execution_demand::<()>(cap, controls, observers)?;
    let ws_conns = if ws_routes > 0 { cap.connections } else { 0 };
    let otel_recipes = if observers > 1 {
        requests
            .saturating_mul(OTEL_RECIPE_FRAMES_PER_REQUEST)
            .saturating_add(OTEL_HOST_RECIPE_HEADROOM)
    } else {
        0
    };
    let otel_frames = if observers > 1 {
        requests
            .saturating_mul(OTEL_RUN_FRAMES_PER_REQUEST)
            .saturating_add(OTEL_HOST_RUN_FRAME_HEADROOM)
    } else {
        0
    };
    let ws_extra_recipes = ws_routes.saturating_mul(6).saturating_add(ws_conns.saturating_mul(6));
    exec.recipe_frames = exec.recipe_frames.saturating_add(requests * 2 + 4 + ws_extra_recipes + otel_recipes);
    if is_live_listener {
        let ws_frames = if ws_routes > 0 { ws_conns.saturating_mul(4).saturating_add(2) } else { 2 };
        exec.work_frames = exec.work_frames.saturating_add(ws_frames);
        exec.cleanup_run_frames = exec
            .cleanup_run_frames
            .saturating_add(ws_frames)
            .saturating_add(otel_frames);
    } else {
        // Synthetic requests invoke `mounted_router.call(http_req)` directly on `boundary.context`
        // (`cleanup == false`), drawing request frames from `RunFrames::work` instead of
        // `RunFrames::cleanup`, while zero TCP connections enter `serve_connections`.
        let unused_conn_work = cap.connections.saturating_mul(17);
        let synth_req_work = requests.saturating_mul(92).saturating_add(otel_frames);
        let synth_cleanup = 56usize.saturating_add(requests.saturating_mul(16));
        exec.work_frames = exec
            .work_frames
            .saturating_sub(unused_conn_work)
            .saturating_add(synth_req_work);
        exec.cleanup_run_frames = exec.cleanup_run_frames.min(synth_cleanup);
    }
    exec.scopes = exec.scopes.saturating_add(ws_conns);
    exec.scope_callback_frames = exec.scope_callback_frames.saturating_add(ws_conns.saturating_mul(2).saturating_add(4));
    let extra_cancels = requests.saturating_add(ws_conns.saturating_mul(2)).saturating_add(2);
    exec.detached_cancellation_slots = exec.detached_cancellation_slots.saturating_add(extra_cancels);
    exec.child_cancellation_nodes = exec.child_cancellation_nodes.saturating_add(extra_cancels);
    exec.child_cancellation_groups = exec.child_cancellation_groups.saturating_add(ws_conns + 2);
    exec.child_cancellation_links_per_group = exec.child_cancellation_links_per_group.saturating_add(extra_cancels);
    exec.cancellation_listeners_per_slot = exec.cancellation_listeners_per_slot.max(8);
    exec.cleanup_buffers = exec.cleanup_buffers.saturating_add(ws_conns.saturating_mul(2).saturating_add(2));
    exec.panic_slots = exec.panic_slots.saturating_add(ws_conns.saturating_mul(4).saturating_add(4));
    let (work_layout, cleanup_layout, recipe_layout) = compute_plan_layouts::<R>(&exec, ws_routes, observers)?;
    let cb_layout = exec.scope_callback_frame_layout;
    let panic_cfg = PreparedPanicConfig {
        slots: exec.panic_slots.max(4),
        bytes_per_message: MemBytes::new(256),
        overflow: PanicMessageOverflow::Utf8Prefix,
    };
    Ok(SelectedHostPlan {
        capacity: cap,
        controls,
        exec,
        work_layout,
        cleanup_layout,
        recipe_layout,
        cb_layout,
        panic_cfg,
        ws_conns: cap.connections.max(1),
    })
}

fn unallocated_tables_bytes(core: &SharedServerCore) -> usize {
    let cap = core.env.handle_capacity();
    let add = |empty: bool, d: Result<effect_server::partition_demand::PartitionDemand, MemoryError>| {
        if empty { d.map_or(0, |x| x.bytes.get()) } else { 0 }
    };
    add(core.routes.len() == 0, fixed_vector_demand::<RegisteredRoute>(cap))
        .saturating_add(add(core.route_validators.is_empty(), fixed_index_demand::<u32, ResourceValidators>(cap)))
        .saturating_add(add(core.stages.len() == 0, fixed_vector_demand::<PipelineStage>(cap)))
        .saturating_add(add(core.on_exit_log.len() == 0, fixed_vector_demand::<OnExitRecord>(cap)))
        .saturating_add(add(core.active_requests.is_empty(), fixed_index_demand::<u64, ActiveHttpRequest>(cap)))
        .saturating_add(add(core.active_streams.is_empty(), fixed_index_demand::<u64, AsyncQueue<StreamItem>>(cap)))
        .saturating_add(add(core.active_ws.is_empty(), fixed_index_demand::<u64, AsyncQueue<OutboundWsCmd>>(cap)))
        .saturating_add(add(core.synthetic_responses.is_empty(), fixed_index_demand::<u64, SettledSyntheticResponse>(cap)))
        .saturating_add(add(core.synthetic_pending.is_empty(), fixed_index_demand::<u64, PreparedDeferred<(), ()>>(cap)))
        .saturating_add(add(core.synthetic_tasks.is_empty(), fixed_index_demand::<u64, TrackedTask>(cap)))
}

fn select_server_host_plan<R: HttpServerEnv>(
    server_budget: usize,
    spec: &HostStartSpec<'_>,
) -> BridgeResult<SelectedHostPlan> {
    if let Some(explicit_cap) = spec.cfg.host_capacity {
        let plan = build_host_plan_for_capacity::<R>(
            explicit_cap,
            spec.ws_routes,
            spec.observers,
            spec.is_live_listener,
        )
        .map_err(|e| (map_memory_status(e), "explicit host capacity overflow"))?;
        let need = estimate_plan_bytes::<R>(
            &plan,
            spec.cfg,
            spec.ws_cfg,
            spec.ws_routes,
            spec.observers,
            spec.is_live_listener,
        )
            .map_err(|e| (map_memory_status(e), "explicit host demand overflow"))?;
        if need <= server_budget {
            return Ok(plan);
        }
        return Err((
            MandrillStatus::MemoryUnderbudget,
            "server_bytes insufficient for explicitly configured host capacity",
        ));
    }
    let estimated_connections = server_budget / (256 * 1024);
    let mut connections = match estimated_connections {
        0 => 1,
        1..=32 => estimated_connections,
        33.. => 32,
    };
    while connections >= 1 {
        let cap = PreparedHostCapacity {
            connections,
            requests_per_connection: 1,
            children_per_connection: 2,
            terminal_origins: connections.saturating_add(1),
        };
        if let Ok(plan) = build_host_plan_for_capacity::<R>(
            cap,
            spec.ws_routes,
            spec.observers,
            spec.is_live_listener,
        ) && estimate_plan_bytes::<R>(
            &plan,
            spec.cfg,
            spec.ws_cfg,
            spec.ws_routes,
            spec.observers,
            spec.is_live_listener,
        )
            .is_ok_and(|need| need <= server_budget)
        {
            return Ok(plan);
        }
        connections = if connections > 4 {
            connections * 3 / 4
        } else {
            connections - 1
        };
    }
    Err((
        MandrillStatus::MemoryUnderbudget,
        "server_bytes insufficient for effect_server PreparedServer demand",
    ))
}

fn prepare_server_run_frames(
    mem: &PreparedMemory<'static>,
    exec: &PreparedHostExecutionDemand,
    work_layout: Layout,
    cleanup_layout: Layout,
) -> Result<RunFrames, MemoryError> {
    let groups = NonZeroUsize::new(exec.child_cancellation_groups).unwrap_or(NonZeroUsize::MIN);
    let links =
        NonZeroUsize::new(exec.child_cancellation_links_per_group).unwrap_or(NonZeroUsize::MIN);
    RunFrames::new(
        mem.frames(REGION_SERVER, exec.work_frames, work_layout)?,
        mem.frames(REGION_SERVER, exec.cleanup_run_frames, cleanup_layout)?,
    )
    .and_then(|rf| {
        rf.with_cancellation(
            mem,
            REGION_SERVER,
            exec.detached_cancellation_slots,
            exec.cancellation_listeners_per_slot,
        )
    })
    .and_then(|rf| {
        rf.with_child_cancellation_groups(
            mem,
            REGION_SERVER,
            exec.child_cancellation_nodes,
            exec.cancellation_listeners_per_slot,
            groups,
            links,
        )
    })
}

fn prepare_ws_bundle<R: HttpServerEnv>(
    mem: &PreparedMemory<'static>,
    ws_cfg: &WsConfig,
    ws_conns: usize,
    ws_routes: usize,
) -> Result<WsPreparedBundle, MemoryError> {
    let shape = ws_bundle_shape::<R>(ws_cfg, ws_conns, ws_routes)?;
    let ws_recipes = mem.frames(REGION_SERVER, shape.recipe_frames, shape.transport_layout)?;
    let ws_cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<WebSocketError>::prepare(
            mem,
            REGION_SERVER,
            shape.cleanup_buffers,
            shape.cleanup_entries,
        )?,
        mem.frames(
            REGION_SERVER,
            shape.cleanup_buffers,
            PreparedCleanupPool::<WebSocketError>::frame_layout(),
        )?,
    );
    let metadata = WebSocketMetadataMemory::prepare(mem, REGION_SERVER, shape.meta_cap)?;
    let memory = WebSocketMemory::prepare(
        mem,
        REGION_SERVER,
        shape.mem_cap,
        &ws_recipes,
        &ws_cleanup,
        &metadata,
    )?;
    let upgrades = WebSocketUpgradeMemory::prepare(mem, REGION_SERVER, ws_conns, 4)?;
    Ok(WsPreparedBundle {
        metadata,
        memory,
        upgrades,
        config: ws_cfg.clone(),
    })
}

fn prepare_scope_cleanup_and_execution(
    mem: &PreparedMemory<'static>,
    plan: &SelectedHostPlan,
    server_frames: &RunFrames,
) -> Result<(PreparedCleanupConfig<HttpBridgeError>, PreparedScopedExecution<HttpBridgeError>), MemoryError> {
    let listeners = plan.exec.cleanup_return_listeners.max(2);
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<HttpBridgeError>::prepare_with_return_listeners(
            mem,
            REGION_SERVER,
            plan.exec.cleanup_buffers,
            plan.exec.cleanup_entries_per_buffer,
            listeners,
        )?,
        mem.frames_with_return_listeners(
            REGION_SERVER,
            plan.exec.cleanup_buffers,
            plan.exec.cleanup_frame_layout,
            listeners,
        )?,
    );
    let panics = PreparedPanicPool::prepare(mem, REGION_SERVER, plan.panic_cfg)?;
    let pool = effect_scope! {
        prepare_pool;
        memory: mem,
        metadata: REGION_SERVER,
        scopes: plan.exec.scopes,
        limits: plan.exec.scope_limits,
        callbacks: mem.frames(REGION_SERVER, plan.exec.scope_callback_frames, plan.cb_layout)?,
        cleanup: cleanup.try_clone()?,
        panic_diagnostics: panics,
    }?;
    let execution = effect_scope! { prepare_execution; scopes: &pool, frames: server_frames, }?;
    Ok((cleanup, execution))
}

fn prepare_server_scope_memory<R: HttpServerEnv>(
    rt: &MandrillRuntimeInner,
    core: &SharedServerCore,
    spec: &HostStartSpec<'_>,
) -> BridgeResult<PreparedHostScope<R>> {
    if rt.config.server_bytes == 0 {
        return Err((MandrillStatus::SubsystemDisabled, "server subsystem disabled (server_bytes == 0)"));
    }
    let map_mem = |e: MemoryError| (map_memory_status(e), "server scope memory refused");
    let usage = rt.memory.usage(REGION_SERVER).map_err(map_mem)?;
    let raw_budget = usage.committed.get().saturating_sub(usage.active_backing.get());
    let plan = if spec.cfg.host_capacity.is_some() {
        select_server_host_plan::<R>(raw_budget, spec)?
    } else {
        let headroom = raw_budget.saturating_sub(unallocated_tables_bytes(core));
        select_server_host_plan::<R>(headroom, spec)
            .or_else(|_| select_server_host_plan::<R>(raw_budget, spec))?
    };
    let mem = &rt.memory;
    let recipes = mem.frames(REGION_SERVER, plan.exec.recipe_frames, plan.recipe_layout).map_err(map_mem)?;
    let server_frames = prepare_server_run_frames(mem, &plan.exec, plan.work_layout, plan.cleanup_layout).map_err(map_mem)?;
    let result_frames = mem.frames(REGION_SERVER, plan.exec.result_frames, plan.exec.result_frame_layout).map_err(map_mem)?;
    let (cleanup, execution) = prepare_scope_cleanup_and_execution(mem, &plan, &server_frames).map_err(map_mem)?;
    let storage = effect! {
        construction;
        pool: &recipes,
        on_capacity: |e| HttpBridgeError::Server(ServerError::Memory(e)),
    }
    .map_err(map_mem)?;
    let ws = if spec.ws_routes > 0 {
        Some(prepare_ws_bundle::<R>(mem, spec.ws_cfg, plan.ws_conns, spec.ws_routes).map_err(map_mem)?)
    } else {
        None
    };
    // Each synthetic `mounted_router.call` forks onto the host scope, which retains one fiber +
    // `CleanupReservation` until epoch close; recycle cleanly after `2 * requests` dispatches
    // (capped at `finalizers - 2`) so long-running suites never exhaust host-scope cleanup frames.
    let synth_requests = plan
        .capacity
        .connections
        .saturating_mul(plan.capacity.requests_per_connection)
        .max(1);
    let synth_max_dispatches = plan
        .exec
        .scope_limits
        .finalizers
        .saturating_sub(2)
        .min(synth_requests.saturating_mul(2))
        .max(1);
    Ok(PreparedHostScope {
        storage,
        execution,
        server_frames,
        result_frames,
        cleanup,
        capacity: plan.capacity,
        controls: plan.controls,
        synth_max_dispatches,
        ws,
    })
}

fn build_synthetic_http_request(
    method: &str,
    path: &str,
    query: &str,
    headers: &[(&str, &str)],
    body: &[u8],
) -> BridgeResult<http::Request<Body>> {
    let http_method = Method::from_str(&method.to_ascii_uppercase())
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid synthetic HTTP method"))?;
    let uri = if query.is_empty() {
        http::Uri::from_str(path)
    } else if path.len().saturating_add(query.len()).saturating_add(1) <= 512 {
        let mut buf = StackFmt::<512>::new();
        let _ = write!(buf, "{path}?{query}");
        http::Uri::from_str(buf.as_str())
    } else {
        let mut s =
            String::with_capacity(path.len().saturating_add(query.len()).saturating_add(1));
        s.push_str(path);
        s.push('?');
        s.push_str(query);
        http::Uri::from_str(&s)
    }
    .map_err(|_| (MandrillStatus::InvalidArg, "invalid synthetic URI"))?;
    let mut req_builder = http::Request::builder().method(http_method).uri(uri);
    for &(k, v) in headers {
        let hn = HeaderName::from_bytes(k.as_bytes())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid synthetic header name"))?;
        let hv = HeaderValue::from_str(v)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid synthetic header value"))?;
        req_builder = req_builder.header(hn, hv);
    }
    req_builder
        .body(Body::from(Bytes::copy_from_slice(body)))
        .map_err(|_| (MandrillStatus::InvalidArg, "failed to build synthetic request"))
}

fn push_len_bytes(out: &mut Vec<u8>, bytes: &[u8]) {
    let len = u32::try_from(bytes.len()).unwrap_or(u32::MAX);
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(bytes);
}

fn push_len_str(out: &mut Vec<u8>, s: &str) {
    push_len_bytes(out, s.as_bytes());
}

fn push_pairs(out: &mut Vec<u8>, pairs: &[(String, String)]) {
    let cnt = u32::try_from(pairs.len()).unwrap_or(u32::MAX);
    out.extend_from_slice(&cnt.to_le_bytes());
    for (k, v) in pairs {
        push_len_str(out, k);
        push_len_str(out, v);
    }
}

fn install_endpoint_byte_pools<R: HttpServerEnv>(
    prepared: PreparedServer<HttpBridgeError, R>,
    mem: &PreparedMemory<'static>,
    slots: usize,
) -> BridgeResult<PreparedServer<HttpBridgeError, R>> {
    let map_mem = |e: MemoryError| {
        (
            map_memory_status(e),
            "PreparedEndpointBytePools preparation failed",
        )
    };
    let output_pool = mem
        .buffers(REGION_SERVER, slots, MemBytes::new(ENDPOINT_OUTPUT_BUFFER_BYTES))
        .map_err(map_mem)?;
    let resp_header_pool = mem
        .buffers(
            REGION_SERVER,
            slots,
            MemBytes::new(ENDPOINT_RESPONSE_HEADER_BUFFER_BYTES),
        )
        .map_err(map_mem)?;
    let byte_pools = Arc::new(
        PreparedEndpointBytePools::output_only(output_pool)
            .with_response_header_buffer(resp_header_pool),
    );
    server! { prepared_configure; source: prepared, request_byte_pools(byte_pools) }
        .map_err(map_mem)
}

fn install_observer_batch_admission<R: HttpServerEnv>(
    prepared: PreparedServer<HttpBridgeError, R>,
    mem: &PreparedMemory<'static>,
    requests: usize,
) -> BridgeResult<PreparedServer<HttpBridgeError, R>> {
    let map_mem = |e: MemoryError| {
        (
            map_memory_status(e),
            "ObserverBatchPool admission preparation failed",
        )
    };
    let admission = Admission::<1>::prepare(
        mem,
        REGION_SERVER,
        [ResourceCapacity {
            unit: CapacityUnit::Slots,
            work: requests,
            control: 0,
        }],
    )
    .map_err(map_mem)?;
    server! { prepared_configure; source: prepared, observer_batch_admission(admission) }
        .map_err(map_mem)
}

fn endpoint_buffer_pool_demand(
    slots: usize,
    bytes_per_slot: usize,
) -> Result<PartitionDemand, MemoryError> {
    let buf_layout = Layout::array::<u8>(bytes_per_slot).map_err(|_| MemoryError::InvalidLayout)?;
    slot_pool_demand::<Buffer<'static>>(slots)?
        .checked_add(PartitionDemand::for_repeated_layout(buf_layout, slots)?)
}

fn endpoint_byte_pools_demand(slots: usize) -> Result<PartitionDemand, MemoryError> {
    endpoint_buffer_pool_demand(slots, ENDPOINT_OUTPUT_BUFFER_BYTES)?.checked_add(
        endpoint_buffer_pool_demand(slots, ENDPOINT_RESPONSE_HEADER_BUFFER_BYTES)?,
    )
}

fn observer_batch_admission_demand() -> Result<PartitionDemand, MemoryError> {
    let size = Admission::<1>::storage_bytes()?.get();
    let layout = Layout::from_size_align(size, core::mem::align_of::<usize>())
        .map_err(|_| MemoryError::InvalidLayout)?;
    PartitionDemand::for_layout(layout)
}

const fn is_cookie_token_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric()
        || matches!(
            b,
            b'!' | b'#'
                | b'$'
                | b'%'
                | b'&'
                | b'\''
                | b'*'
                | b'+'
                | b'-'
                | b'.'
                | b'^'
                | b'_'
                | b'`'
                | b'|'
                | b'~'
        )
}

const fn is_cookie_octet(b: u8) -> bool {
    b >= 0x21 && b <= 0x7E && !matches!(b, b'"' | b',' | b';' | b'\\')
}

fn is_valid_cookie_value(val: &str) -> bool {
    if val.is_empty() {
        return true;
    }
    let inner = val
        .strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .unwrap_or(val);
    inner.bytes().all(is_cookie_octet)
}

#[derive(Clone, Copy, Default)]
struct CookieAttrFlags(u8);

impl CookieAttrFlags {
    const SECURE: u8 = 1 << 0;
    const DOMAIN: u8 = 1 << 1;
    const ROOT_PATH: u8 = 1 << 2;
    const SAMESITE_NONE: u8 = 1 << 3;
    const REMOVAL: u8 = 1 << 4;

    const fn has(self, bit: u8) -> bool {
        (self.0 & bit) != 0
    }

    const fn set(&mut self, bit: u8, enabled: bool) {
        if enabled {
            self.0 |= bit;
        } else {
            self.0 &= !bit;
        }
    }
}

fn apply_cookie_kv_attr(
    attr_name: &str,
    attr_val: &str,
    flags: &mut CookieAttrFlags,
) -> BridgeResult<()> {
    if attr_name.eq_ignore_ascii_case("path") {
        if attr_val.is_empty() || !attr_val.bytes().all(|b| (0x20..=0x7E).contains(&b) && b != b';')
        {
            return Err((MandrillStatus::InvalidArg, "invalid Set-Cookie Path attribute"));
        }
        flags.set(CookieAttrFlags::ROOT_PATH, attr_val == "/");
        return Ok(());
    }
    if attr_name.eq_ignore_ascii_case("domain") {
        if attr_val.is_empty() || !attr_val.bytes().all(|b| (0x21..=0x7E).contains(&b) && b != b';')
        {
            return Err((MandrillStatus::InvalidArg, "invalid Set-Cookie Domain attribute"));
        }
        flags.set(CookieAttrFlags::DOMAIN, true);
        return Ok(());
    }
    if attr_name.eq_ignore_ascii_case("max-age") {
        if attr_val.is_empty() || attr_val.starts_with('+') {
            return Err((MandrillStatus::InvalidArg, "invalid Set-Cookie Max-Age attribute"));
        }
        let secs = attr_val
            .parse::<i64>()
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid Set-Cookie Max-Age integer"))?;
        if secs <= 0 {
            flags.set(CookieAttrFlags::REMOVAL, true);
        }
        return Ok(());
    }
    if attr_name.eq_ignore_ascii_case("expires") {
        if attr_val.is_empty() || !attr_val.bytes().all(|b| (0x20..=0x7E).contains(&b) && b != b';')
        {
            return Err((MandrillStatus::InvalidArg, "invalid Set-Cookie Expires attribute"));
        }
        if attr_val.eq_ignore_ascii_case("Thu, 01 Jan 1970 00:00:00 GMT") {
            flags.set(CookieAttrFlags::REMOVAL, true);
        }
        return Ok(());
    }
    if attr_name.eq_ignore_ascii_case("samesite") {
        if attr_val.eq_ignore_ascii_case("none") {
            flags.set(CookieAttrFlags::SAMESITE_NONE, true);
            return Ok(());
        }
        if attr_val.eq_ignore_ascii_case("lax") || attr_val.eq_ignore_ascii_case("strict") {
            return Ok(());
        }
        return Err((MandrillStatus::InvalidArg, "invalid Set-Cookie SameSite attribute"));
    }
    Err((MandrillStatus::InvalidArg, "unsupported Set-Cookie attribute"))
}

fn apply_cookie_attr(raw_attr: &str, flags: &mut CookieAttrFlags) -> BridgeResult<()> {
    let attr = raw_attr.trim();
    if attr.is_empty() {
        return Err((MandrillStatus::InvalidArg, "empty Set-Cookie attribute"));
    }
    match attr.split_once('=') {
        Some((name, val)) => apply_cookie_kv_attr(name.trim(), val.trim(), flags),
        None if attr.eq_ignore_ascii_case("secure") => {
            flags.set(CookieAttrFlags::SECURE, true);
            Ok(())
        }
        None if attr.eq_ignore_ascii_case("httponly")
            || attr.eq_ignore_ascii_case("partitioned") =>
        {
            Ok(())
        }
        None => Err((MandrillStatus::InvalidArg, "unknown Set-Cookie flag attribute")),
    }
}

fn validate_set_cookie_entry(raw: &str) -> BridgeResult<(HeaderValue, bool)> {
    let _checked = crate::http_helpers::validate_set_cookie_header(raw)
        .map_err(|st| (st, "invalid Set-Cookie header"))?;
    let mut parts = raw.split(';');
    let first = parts
        .next()
        .ok_or((MandrillStatus::InvalidArg, "empty Set-Cookie header"))?;
    let (raw_name, raw_val) = first
        .split_once('=')
        .ok_or((MandrillStatus::InvalidArg, "Set-Cookie missing '='"))?;
    let name = raw_name.trim();
    let val = raw_val.trim();
    if name.is_empty() || !name.bytes().all(is_cookie_token_byte) {
        return Err((MandrillStatus::InvalidArg, "invalid Set-Cookie name token"));
    }
    if !is_valid_cookie_value(val) {
        return Err((MandrillStatus::InvalidArg, "invalid Set-Cookie value"));
    }
    let mut flags = CookieAttrFlags::default();
    for attr in parts {
        apply_cookie_attr(attr, &mut flags)?;
    }
    if flags.has(CookieAttrFlags::SAMESITE_NONE) && !flags.has(CookieAttrFlags::SECURE) {
        return Err((MandrillStatus::InvalidArg, "SameSite=None cookie requires Secure"));
    }
    if name.starts_with("__Secure-") && !flags.has(CookieAttrFlags::SECURE) {
        return Err((MandrillStatus::InvalidArg, "__Secure- cookie requires Secure"));
    }
    if name.starts_with("__Host-")
        && (!flags.has(CookieAttrFlags::SECURE)
            || flags.has(CookieAttrFlags::DOMAIN)
            || !flags.has(CookieAttrFlags::ROOT_PATH))
    {
        return Err((
            MandrillStatus::InvalidArg,
            "__Host- cookie requires Secure, Path=/, and no Domain",
        ));
    }
    let hv = HeaderValue::from_str(raw)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid Set-Cookie HeaderValue"))?;
    Ok((hv, flags.has(CookieAttrFlags::REMOVAL)))
}

fn validate_delete_cookie_entry(raw: &str) -> BridgeResult<HeaderValue> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err((MandrillStatus::InvalidArg, "empty delete_cookie entry"));
    }
    if trimmed.contains('=') {
        let (hv, is_removal) = validate_set_cookie_entry(trimmed)?;
        if !is_removal {
            return Err((
                MandrillStatus::InvalidArg,
                "delete_cookie must specify Max-Age<=0 or epoch Expires",
            ));
        }
        return Ok(hv);
    }
    let formatted = crate::http_helpers::format_deletion_cookie(
        trimmed,
        "/",
        None,
        true,
        true,
        Some("Lax"),
    )
    .map_err(|st| (st, "invalid delete_cookie name"))?;
    HeaderValue::from_str(&formatted)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid delete_cookie HeaderValue"))
}
