//! Thin C-ABI export of `crates/effect_server` (`PreparedServer`, `server!`, `router!`, `route!`,
//! `endpoint!`, `reply!`, `stream!`, `WebSocketPolicy`, `ResourceValidators`, and real
//! `axum::Router` synthetic parity).
//!
//! Live TCP/H1/H2/WS listeners AND zero-port synthetic requests execute through the SAME
//! `effect_server` route table, 4-phase (`Before`/`Preconditions`/`After`/`OnExit`) pipeline,
//! RFC 9110 range/trailer semantics, and linear one-shot `ClResponse` settlement handle.

use crate::abi::{
    MANDRILL_RESPONSE_FLAG_SSE, MANDRILL_RESPONSE_FLAG_STREAM, MANDRILL_ROUTE_FLAG_TRAVERSE,
    MANDRILL_ROUTE_FLAG_WEBSOCKET, MandrillEvent, MandrillEventKind, MandrillHeaderPair,
    MandrillHttpRequestHead, MandrillMultipartPolicy, MandrillPipelinePhase, MandrillServerConfig,
    MandrillSsePolicy, MandrillStatus, MandrillWsOptions,
};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::http_helpers::{encode_url_part, format_url, string_scalar};
use crate::memory::REGION_SERVER;
use crate::runtime::{
    Either, MandrillRuntimeEnv, MandrillRuntimeInner, TrackedTask, race_futures, timeout_on_clock,
};
use effect::memory::{Bytes as MemBytes, FramePool, MemoryError, MetadataLock, PreparedMemory, RunFrames};
use effect::{
    AsyncQueue, Cancellation, Deferred, Effect, EffectConstruction, EffectEnvironment, Exit,
    PanicMessageOverflow, PreparedCleanupConfig, PreparedCleanupPool, PreparedJsonWriterCapacity,
    PreparedJsonWriterPool, PreparedPanicConfig, PreparedPanicPool, PreparedScopedExecution,
    PreparedSemaphore, QueueCapacity, QueueError, QueueShutdown, ResourceValue, WebSocketConnection,
    WebSocketError, WebSocketLimits, WebSocketMemory, WebSocketMemoryCapacity, WebSocketMessage,
    WebSocketMetadataCapacity, WebSocketMetadataMemory, WebSocketReceive, effect, effect_future,
    effect_scope, effect_sync, effect_try_future, effect_try_sync,
};
use effect_server::native::axum::Router as AxumRouter;
use effect_server::native::axum::body::{Body, to_bytes};
use effect_server::native::axum::extract::{FromRequestParts, Path as AxumPath};
use effect_server::native::bytes::Bytes;
use effect_server::native::headers::ETag;
use effect_server::native::http::header::{
    ACCEPT_RANGES, ALLOW, CONTENT_LENGTH, CONTENT_RANGE, CONTENT_TYPE, HeaderName, HeaderValue,
    IF_RANGE, RANGE,
};
use effect_server::native::http::{self, HeaderMap, Method, StatusCode};
use effect_server::native::tower::{Service, service_fn};
use effect_server::partition_demand::{
    frame_pool_demand, layout_envelope, prepared_cleanup_pool_demand,
    prepared_panic_pool_demand, run_frames_demand,
};
use effect_server::{
    BodyLimit, BodyOutcome, BodyPolicy, BodyStatus, ByteRangeOutcome, ConditionalOutcome,
    HasRequest, HostPolicy, HttpMethodSet, HttpProtocols, HttpStatus, MultipartPolicy,
    PreparedBodyChannelCapacity, PreparedHostCapacity, PreparedHostExecutionDemand,
    PreparedHostResult, PreparedHttp1Limits, PreparedHttp2Limits, PreparedHttp2ResetLimits,
    PreparedHttpLimits, PreparedHttpTimeouts, PreparedNativeBytesCapacity, PreparedNativeBytesPool,
    PreparedRequestControlCapacity, PreparedRequestStorageCapacity, PreparedRequestStoragePool,
    PreparedResponseHeadersPool, PreparedResponseLimits, PreparedServer, Reply, Request,
    RequestCompletion, ResourceValidators, Route, Router, RoutingRequest, Server, ServerError,
    ServerHost, ServerPolicy, SsePolicy, StaticOverloadReply, UpgradeSlot, WebSocketOptions,
    WebSocketPolicy, WebSocketUpgradeMemory, endpoint, reply, resolve_single_byte_range, route,
    router, server, stream,
};
use effect_tokio::{TokioBlocking, TokioClock, TokioTasks};
use std::alloc::Layout;
use std::collections::BTreeMap;
use std::convert::Infallible;
use std::future::Future;
use std::io::SeekFrom;
use std::net::SocketAddr;
use std::num::NonZeroUsize;
use std::path::{Path, PathBuf};
use std::pin::{Pin, pin};
use std::str::FromStr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// Default HTTP request body cap when `WebRequestHooks` has not been configured.
const DEFAULT_HTTP_MAX_BODY_BYTES: usize = 16 * 1024 * 1024;
/// Minimum HTTP/1 incomplete-head read buffer required by `effect_server::host`.
const MIN_HTTP1_READ_BUFFER_BYTES: usize = 8_192;
/// Minimum HTTP/2 max frame size per RFC 9113 §4.2.
const MIN_HTTP2_MAX_FRAME_BYTES: u32 = 16_384;
/// Maximum HTTP/2 max frame size per RFC 9113 §4.2.
const MAX_HTTP2_MAX_FRAME_BYTES: u32 = 16_777_215;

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

/// Audit entry captured by `ServerPolicy::on_exit` (and synthetic post-commit).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OnExitRecord {
    pub method: String,
    pub path: String,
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
}

/// Extension linking an authorized WebSocket request to its `conn_id` inside `session`.
#[derive(Clone, Copy)]
struct WsConnIdExt(u64);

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

/// Self-wake tracker for driving synchronous multi-step `Effect` trampolines (`Step::More` -> `Step::Done`)
/// through `effect! { run_with_frames; ... }` without invoking `Runtime::block_on`.
struct SyncWake(AtomicBool);

impl std::task::Wake for SyncWake {
    fn wake(self: Arc<Self>) {
        self.0.store(true, Ordering::Release);
    }

    fn wake_by_ref(self: &Arc<Self>) {
        self.0.store(true, Ordering::Release);
    }
}

fn poll_sync_framed<A, E>(
    env: &Arc<MandrillRuntimeEnv>,
    program: &Effect<A, E, MandrillRuntimeEnv>,
) -> Option<Exit<A, E>>
where
    A: Send + 'static,
    E: Send + 'static,
{
    let frames = env.run_frames.try_clone().ok()?;
    let mut fut = pin!(effect! {
        run_with_frames;
        program: program,
        environment: Arc::clone(env),
        frames: frames,
    });
    let flag = Arc::new(SyncWake(AtomicBool::new(false)));
    let waker = std::task::Waker::from(Arc::clone(&flag));
    let mut cx = std::task::Context::from_waker(&waker);
    for _ in 0..16 {
        flag.0.store(false, Ordering::Release);
        match fut.as_mut().poll(&mut cx) {
            std::task::Poll::Ready(exit) => return Some(exit),
            std::task::Poll::Pending => {
                if !flag.0.load(Ordering::Acquire) {
                    return None;
                }
            }
        }
    }
    None
}

fn complete_deferred_framed<A, E>(
    env: &Arc<MandrillRuntimeEnv>,
    deferred: &Deferred<A, E>,
    exit: Exit<A, E>,
) -> bool
where
    A: Send + 'static,
    E: Send + 'static,
{
    let eff = deferred.complete::<MandrillRuntimeEnv>(exit);
    matches!(poll_sync_framed(env, &eff), Some(Exit::Success(true)))
}

fn try_offer_queue_framed<A>(
    env: &Arc<MandrillRuntimeEnv>,
    queue: &AsyncQueue<A>,
    value: A,
) -> Result<(), MandrillStatus>
where
    A: Send + 'static,
{
    let eff = queue.offer::<MandrillRuntimeEnv>(value);
    match poll_sync_framed(env, &eff) {
        Some(Exit::Success(())) => Ok(()),
        Some(Exit::Fail(QueueError::Shutdown)) => Err(MandrillStatus::Closed),
        Some(Exit::Interrupted) => Err(MandrillStatus::Cancelled),
        Some(Exit::Die(_) | Exit::FinalizationFailed(_)) => Err(MandrillStatus::InternalDefect),
        None => Err(MandrillStatus::NoSlot),
    }
}

fn shutdown_queue_framed<A>(
    env: &Arc<MandrillRuntimeEnv>,
    queue: &AsyncQueue<A>,
    mode: QueueShutdown,
) where
    A: Send + 'static,
{
    let eff = queue.shutdown::<MandrillRuntimeEnv>(mode);
    let _ = poll_sync_framed(env, &eff);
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
                    let slash = format!("/{lit}");
                    route! { prefix(r), literal(&slash) }
                        .map_err(|_| (MandrillStatus::InvalidArg, "invalid literal route segment"))?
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

    fn axum_pattern(segments: &[RouteSegment]) -> String {
        if segments.is_empty() {
            return String::from("/");
        }
        let mut out = String::new();
        for seg in segments {
            out.push('/');
            match seg {
                RouteSegment::Literal(lit) => out.push_str(lit),
                RouteSegment::Capture(name) => {
                    out.push('{');
                    out.push_str(name);
                    out.push('}');
                }
                RouteSegment::CatchAll(name) => {
                    out.push_str("{*");
                    out.push_str(name);
                    out.push('}');
                }
            }
        }
        out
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
    Close,
}

enum ClResponse {
    Bytes {
        status: StatusCode,
        headers: Vec<(String, String)>,
        content_type: String,
        body: Bytes,
        trailers: HeaderMap,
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

/// Complete `EffectEnvironment` for running `effect_server::PreparedServer` and `Router::websocket`.
#[derive(EffectEnvironment)]
#[effect_environment(
    request = request,
    tokio = self.tasks.runtime().handle(),
    server_error(error = HttpBridgeError, map = HttpBridgeError::Server),
    cancellation = cancellation,
    task_spawner(provider = TokioTasks, get = tasks),
    blocking_executor(provider = TokioBlocking, get = blocking),
    clock(provider = TokioClock, get = clock),
)]
struct ServerEnv {
    cancellation: Cancellation,
    tasks: TokioTasks,
    blocking: TokioBlocking,
    clock: TokioClock,
    request: Request,
}

struct LiveServer {
    host: ServerHost,
    stop_signal: Cancellation,
    join_handle: Option<TrackedTask>,
}

struct SharedServerCore {
    env: Arc<MandrillRuntimeEnv>,
    server_config: MetadataLock<ServerConfig>,
    ws_config: MetadataLock<WsConfig>,
    multipart_policy: MetadataLock<Option<MultipartPolicy>>,
    sse_policy: MetadataLock<Option<SsePolicy>>,
    routes: MetadataLock<Vec<RegisteredRoute>>,
    route_validators: MetadataLock<BTreeMap<u32, ResourceValidators>>,
    stages: MetadataLock<Vec<PipelineStage>>,
    on_exit_log: MetadataLock<Vec<OnExitRecord>>,
    on_exit_count: AtomicU64,
    web_hooks: MetadataLock<Option<Arc<dyn WebRequestHooks>>>,
    active_requests: MetadataLock<BTreeMap<u64, ActiveHttpRequest>>,
    active_streams: MetadataLock<BTreeMap<u64, AsyncQueue<StreamItem>>>,
    active_ws: MetadataLock<BTreeMap<u64, AsyncQueue<OutboundWsCmd>>>,
    synthetic_responses: MetadataLock<BTreeMap<u64, SettledSyntheticResponse>>,
    synthetic_pending: MetadataLock<BTreeMap<u64, Deferred<(), ()>>>,
    synthetic_tasks: MetadataLock<Vec<TrackedTask>>,
    next_req_id: AtomicU64,
    bound_port: AtomicU64,
    shutting_down: AtomicBool,
}

struct WsPreparedBundle {
    metadata: WebSocketMetadataMemory,
    memory: WebSocketMemory,
    upgrades: WebSocketUpgradeMemory,
    config: WsConfig,
}

struct PreparedHostScope {
    storage: EffectConstruction<ServerEnv, HttpBridgeError>,
    execution: PreparedScopedExecution<HttpBridgeError>,
    server_frames: RunFrames,
    result_frames: FramePool<'static>,
    cleanup: PreparedCleanupConfig<HttpBridgeError>,
    capacity: PreparedHostCapacity,
    controls: PreparedRequestControlCapacity,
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
    validators: &ResourceValidators,
    method: &Method,
    headers: &HeaderMap,
) -> Option<http::Response<Body>> {
    match validators.evaluate_headers(method, headers) {
        Ok(ConditionalOutcome::Proceed) => None,
        Ok(ConditionalOutcome::NotModified) => {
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

impl SharedServerCore {
    fn snapshot_stages(&self, phase: MandrillPipelinePhase) -> Vec<PipelineStage> {
        self.stages.with(|list| {
            let mut filtered: Vec<PipelineStage> =
                list.iter().filter(|s| s.phase == phase).cloned().collect();
            filtered.sort_by_key(|s| s.order);
            filtered
        })
    }

    fn resolve_validators(&self, route_id: u32) -> Option<ResourceValidators> {
        if let Some(v) = self
            .route_validators
            .with(|m| m.get(&route_id).or_else(|| m.get(&0)).cloned())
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
        // Apply `effect_server_web::Security` defaults first so app-declared `After` pipeline stages
        // override targeted headers cleanly while preserving sibling defaults.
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
        method: String,
        path: String,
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
        self.on_exit_log.with(|log| {
            if log.len() >= 1024 {
                let _ = log.remove(0);
            }
            log.push(OnExitRecord {
                method,
                path,
                outcome,
                body_outcome,
                committed,
                stage_keys,
            });
        });
    }

    fn effective_max_body_bytes(&self) -> usize {
        self.web_hooks
            .with(|slot| slot.as_ref().map(|h| h.max_body_bytes()))
            .filter(|&n| n > 0)
            .unwrap_or(DEFAULT_HTTP_MAX_BODY_BYTES)
    }

    fn mount_ws_route(
        self: &Arc<Self>,
        r: Router<HttpBridgeError, ServerEnv>,
        reg: &RegisteredRoute,
        scope: &PreparedHostScope,
    ) -> BridgeResult<Router<HttpBridgeError, ServerEnv>> {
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
        let flags = reg.flags;
        let policy = WebSocketPolicy::new(
            &resources,
            &ws.upgrades,
            ws_opts,
            move |req: Request| authorize_ws_request(Arc::clone(&auth_core), req, route_id, flags),
            HttpBridgeError::WebSocket,
            HttpBridgeError::Server,
        )
        .map_err(|err| map_server_config_error(&err))?;
        let sess_core = Arc::clone(self);
        let literal = reg.literal_path();
        router! {
            source: r,
            websocket(&literal, policy, move |socket: ResourceValue<WebSocketConnection>| {
                drive_effect_ws_session(Arc::clone(&sess_core), &socket)
            });
        }
        .map_err(|err| map_server_config_error(&err))
    }

    fn mount_http_route(
        self: &Arc<Self>,
        mut r: Router<HttpBridgeError, ServerEnv>,
        routes: &[RegisteredRoute],
        reg: &RegisteredRoute,
    ) -> BridgeResult<Router<HttpBridgeError, ServerEnv>> {
        let method_set = parse_method_set(&reg.method)?;
        let eff_route = RegisteredRoute::build_effect_route(&reg.segments)?;
        let core = Arc::clone(self);
        let route_id = reg.route_id;
        let flags = reg.flags;
        let cap_names = Arc::new(reg.capture_names.clone());
        r = r.methods(method_set.clone(), eff_route, move |vals: Vec<String>| {
            let pairs: Vec<(String, String)> = cap_names.iter().cloned().zip(vals).collect();
            make_cl_endpoint(Arc::clone(&core), route_id, flags, pairs)
        });
        if (flags & MANDRILL_ROUTE_FLAG_TRAVERSE) == 0 {
            return Ok(r);
        }
        if let Some((RouteSegment::CatchAll(tail_name), prefix_segs)) = reg.segments.split_last() {
            if !has_matching_bare_route(routes, reg, prefix_segs) && !prefix_segs.is_empty() {
                if let Ok(bare_route) = RegisteredRoute::build_effect_route(prefix_segs) {
                    let core = Arc::clone(self);
                    let cap_names = Arc::new(reg.capture_names.clone());
                    let tail = tail_name.clone();
                    r = r.methods(method_set.clone(), bare_route, move |vals: Vec<String>| {
                        let mut pairs: Vec<(String, String)> =
                            cap_names.iter().cloned().zip(vals).collect();
                        pairs.push((tail.clone(), String::new()));
                        make_cl_endpoint(Arc::clone(&core), route_id, flags, pairs)
                    });
                }
                if let Ok(slash_route) =
                    RegisteredRoute::build_effect_route_trailing_slash(prefix_segs)
                {
                    let core = Arc::clone(self);
                    let cap_names = Arc::new(reg.capture_names.clone());
                    let tail = tail_name.clone();
                    r = r.methods(method_set, slash_route, move |vals: Vec<String>| {
                        let mut pairs: Vec<(String, String)> =
                            cap_names.iter().cloned().zip(vals).collect();
                        pairs.push((tail.clone(), String::new()));
                        make_cl_endpoint(Arc::clone(&core), route_id, flags, pairs)
                    });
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
                r = r.methods(method_set, trav_route, move |vals: Vec<String>| {
                    let pairs: Vec<(String, String)> = cap_names.iter().cloned().zip(vals).collect();
                    make_cl_endpoint(Arc::clone(&core), route_id, flags, pairs)
                });
            }
        }
        Ok(r)
    }

    fn build_effect_router(
        self: &Arc<Self>,
        scope: &PreparedHostScope,
    ) -> BridgeResult<Router<HttpBridgeError, ServerEnv>> {
        let routes = self.routes.with(|v| v.clone());
        let mut r: Router<HttpBridgeError, ServerEnv> = router! {}
            .map_err(|_| (MandrillStatus::InternalDefect, "effect_server router init failed"))?;
        for reg in &routes {
            if (reg.flags & MANDRILL_ROUTE_FLAG_WEBSOCKET) != 0 {
                r = self.mount_ws_route(r, reg, scope)?;
            } else {
                r = self.mount_http_route(r, &routes, reg)?;
            }
        }
        let fallback_core = Arc::clone(self);
        r = r.fallback(make_cl_endpoint(fallback_core, 0, 0, Vec::new()));
        Ok(r)
    }

    async fn read_cl_request_body(
        &self,
        req: &Request,
        is_websocket: bool,
    ) -> Result<Vec<u8>, StatusCode> {
        if is_websocket {
            return Ok(Vec::new());
        }
        let max_bytes = self.effective_max_body_bytes();
        let limit = BodyLimit::new(NonZeroUsize::new(max_bytes).unwrap_or(NonZeroUsize::MIN));
        match req.read_bytes(limit).await {
            Ok(b) => Ok(b.to_vec()),
            Err(ServerError::Limit(_)) => Err(StatusCode::PAYLOAD_TOO_LARGE),
            Err(_) => Ok(Vec::new()),
        }
    }

    async fn push_cl_request_event(
        &self,
        req: &Request,
        req_id: u64,
        route_id: u32,
        is_websocket: bool,
        trace_hi: u64,
        trace_lo: u64,
    ) -> bool {
        let ev_kind = if is_websocket {
            MandrillEventKind::WsConnect
        } else {
            MandrillEventKind::HttpRequest
        };
        let event = MandrillEvent {
            kind: ev_kind as u32,
            status: MandrillStatus::Ok.as_i32(),
            resource_id: req_id,
            aux_id: u64::from(route_id),
            trace_id_hi: trace_hi,
            trace_id_lo: trace_lo,
            ..MandrillEvent::empty()
        };
        match req.cancellation().try_cancelled() {
            Ok(cancelled) => matches!(
                race_futures(self.env.event_ring.push_async(event), cancelled).await,
                Either::Left(Ok(()))
            ),
            Err(_) => self.env.event_ring.push_async(event).await.is_ok(),
        }
    }

    async fn dispatch_cl_request(
        self: &Arc<Self>,
        req: Request,
        route_id: u32,
        captures: Vec<(String, String)>,
        is_websocket: bool,
    ) -> Result<(u64, ClResponse), StatusCode> {
        if self.shutting_down.load(Ordering::Acquire) {
            return Err(StatusCode::SERVICE_UNAVAILABLE);
        }
        let req_id = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        let meta = req
            .with_extensions(|ext| ext.get::<RequestMetaExt>().cloned())
            .unwrap_or_default();
        let peer = req
            .with_extensions(|ext| ext.get::<SocketAddr>().copied())
            .or(meta.peer_addr);
        let secure_transport = self.resolve_secure_transport(peer, req.headers());
        let remote_addr = peer.map_or_else(String::new, |addr| addr.ip().to_string());
        let _inflight = crate::event_ring::InFlightGuard::begin(
            Arc::clone(&self.env),
            crate::event_ring::InFlightMeta {
                op_id: crate::event_ring::HTTP_LIVE_OP_BASE | req_id,
                subsystem: "http",
                label: if is_websocket { "ws_request" } else { "live_request" },
                resource_id: req_id,
                trace_id_hi: meta.trace_hi,
                trace_id_lo: meta.trace_lo,
                span_id: meta.trace_span_id,
            },
        );
        let body = self.read_cl_request_body(&req, is_websocket).await?;
        let responder = Deferred::<ClResponse, MandrillStatus>::new();
        let active = ActiveHttpRequest {
            request_id: req_id,
            route_id,
            method: req.method().as_str().to_owned(),
            path: req.uri().path().to_owned(),
            query: req.uri().query().unwrap_or("").to_owned(),
            csp_nonce: meta.csp_nonce,
            locale_tag: meta.locale_tag,
            trace_hi: meta.trace_hi,
            trace_lo: meta.trace_lo,
            headers: collect_http_headers(req.headers()),
            captures,
            body,
            server_port: meta.server_port,
            is_websocket,
            secure_transport,
            remote_addr,
            protocol: format!("{:?}", req.version()),
            responder: Some(responder.clone()),
        };
        self.active_requests.with(|m| {
            let _ = m.insert(req_id, active);
        });
        if !self
            .push_cl_request_event(&req, req_id, route_id, is_websocket, meta.trace_hi, meta.trace_lo)
            .await
        {
            self.active_requests.with(|m| {
                let _ = m.remove(&req_id);
            });
            return Err(StatusCode::SERVICE_UNAVAILABLE);
        }
        let wait_cancel = req
            .cancellation()
            .try_clone()
            .or_else(|_| self.env.op_cancel_pool.reserve())
            .or_else(|_| self.env.cancellation.try_clone())
            .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
        let response = self.env.await_deferred(&responder, wait_cancel).await;
        self.active_requests.with(|m| {
            let _ = m.remove(&req_id);
        });
        let Exit::Success(cl_resp) = response else {
            return Err(StatusCode::INTERNAL_SERVER_ERROR);
        };
        Ok((req_id, cl_resp))
    }

    async fn handle_request(
        self: Arc<Self>,
        req: Request,
        route_id: u32,
        captures: Vec<(String, String)>,
    ) -> Result<Reply<HttpBridgeError, ServerEnv>, HttpBridgeError> {
        if let Some(validators) = self.resolve_validators(route_id)
            && let Some(short_resp) =
                evaluate_validators_short_circuit(&validators, req.method(), req.headers())
        {
            return Ok(reply! { native(short_resp) });
        }
        let hooks = self.web_hooks.with(|v| v.clone());
        if let Some(h) = &hooks
            && let Some(short_resp) = h
                .check_before_request(
                    req.method(),
                    req.uri().path(),
                    req.uri().query(),
                    req.headers(),
                )
                .await
        {
            return Ok(reply! { native(short_resp) });
        }
        let req_method = req.method().clone();
        let req_path = req.uri().path().to_owned();
        let req_query = req.uri().query().map(str::to_owned);
        let req_headers = req.headers().clone();
        let meta = req
            .with_extensions(|ext| ext.get::<RequestMetaExt>().cloned())
            .unwrap_or_default();
        let peer_addr = req
            .with_extensions(|ext| ext.get::<SocketAddr>().copied())
            .or(meta.peer_addr);
        let (req_id, mut cl_resp) =
            match self.dispatch_cl_request(req, route_id, captures, false).await {
                Ok(settled) => settled,
                Err(status) => {
                    return Ok(reply! {
                        native(build_native_bytes_response(status, &[], "", Bytes::new()))
                    });
                }
            };
        if let Some(h) = &hooks
            && let ClResponse::Bytes {
                status,
                headers,
                content_type,
                body,
                trailers,
            } = &mut cl_resp
            && trailers.is_empty()
        {
            let ctx = WebResponseContext {
                nonce: &meta.csp_nonce,
                method: &req_method,
                path: &req_path,
                query: req_query.as_deref(),
                req_headers: &req_headers,
                peer_addr,
            };
            h.postprocess_finite_response(&ctx, status, headers, content_type, body)
                .await;
        }
        Ok(build_reply_from_cl(self, req_id, cl_resp))
    }
}

fn build_reply_from_cl(
    core: Arc<SharedServerCore>,
    req_id: u64,
    cl_resp: ClResponse,
) -> Reply<HttpBridgeError, ServerEnv> {
    match cl_resp {
        ClResponse::Bytes {
            status,
            headers,
            content_type,
            body,
            trailers,
        } => {
            if trailers.is_empty() {
                return reply! {
                    native(build_native_bytes_response(status, &headers, &content_type, body))
                };
            }
            let Ok(bs) = HttpStatus::new(status) else {
                return reply! {
                    native(build_native_bytes_response(status, &headers, &content_type, body))
                };
            };
            let media_str = if content_type.is_empty() {
                "application/octet-stream"
            } else {
                content_type.as_str()
            };
            let media = HeaderValue::from_str(media_str)
                .unwrap_or_else(|_| HeaderValue::from_static("application/octet-stream"));
            let mut rep = reply! { status(bs), bytes(body, media) };
            for (k, v) in headers {
                if let (Ok(hn), Ok(hv)) =
                    (HeaderName::from_bytes(k.as_bytes()), HeaderValue::from_str(&v))
                {
                    rep = reply! { append_header(hn, hv), source(rep) };
                }
            }
            for (k, v) in &trailers {
                rep = reply! { trailer(k.clone(), v.clone()), source(rep) };
            }
            rep
        }
        ClResponse::Stream {
            status,
            flags,
            headers,
            content_type,
            rx,
        } => build_stream_reply(core, req_id, status, flags, headers, content_type, rx),
        ClResponse::File {
            path,
            content_type,
            headers,
            ..
        } => {
            let media_str = if content_type.is_empty() {
                "application/octet-stream"
            } else {
                content_type.as_str()
            };
            let media = HeaderValue::from_str(media_str)
                .unwrap_or_else(|_| HeaderValue::from_static("application/octet-stream"));
            let mut rep = reply! { file_path(path, media) };
            for (k, v) in headers {
                if let (Ok(hn), Ok(hv)) =
                    (HeaderName::from_bytes(k.as_bytes()), HeaderValue::from_str(&v))
                {
                    rep = reply! { append_header(hn, hv), source(rep) };
                }
            }
            rep
        }
    }
}

fn authorize_ws_request(
    core: Arc<SharedServerCore>,
    req: Request,
    route_id: u32,
    _flags: u32,
) -> Effect<(), HttpBridgeError, ServerEnv> {
    effect_future! {
        exit_with_context;
        body: move |_env: Arc<ServerEnv>, _ctx| {
            let core = Arc::clone(&core);
            let req = req.try_clone();
            async move {
                let Ok(req) = req else {
                    return Exit::Fail(HttpBridgeError::Server(ServerError::Invalid(
                        "WS request clone failed".into(),
                    )));
                };
                if let Some(validators) = core.resolve_validators(route_id)
                    && let Some(short_resp) =
                        evaluate_validators_short_circuit(&validators, req.method(), req.headers())
                {
                    return Exit::Fail(HttpBridgeError::WsRejected(Box::new(short_resp)));
                }
                let is_upgrade =
                    req.with_extensions(|ext| ext.get::<UpgradeSlot>().is_some());
                let (req_id, cl_resp) = match core
                    .dispatch_cl_request(
                        match req.try_clone() {
                            Ok(r) => r,
                            Err(e) => return Exit::Fail(HttpBridgeError::Server(ServerError::Memory(e))),
                        },
                        route_id,
                        Vec::new(),
                        is_upgrade,
                    )
                    .await
                {
                    Ok(v) => v,
                    Err(status) => {
                        return Exit::Fail(HttpBridgeError::WsRejected(Box::new(
                            build_native_bytes_response(status, &[], "", Bytes::new()),
                        )));
                    }
                };
                match cl_resp {
                    ClResponse::Bytes {
                        status: StatusCode::SWITCHING_PROTOCOLS,
                        ..
                    } if is_upgrade => {
                        req.insert_extension(WsConnIdExt(req_id));
                        Exit::Success(())
                    }
                    ClResponse::Bytes {
                        status,
                        headers,
                        content_type,
                        body,
                        ..
                    } => Exit::Fail(HttpBridgeError::WsRejected(Box::new(
                        build_native_bytes_response(status, &headers, &content_type, body),
                    ))),
                    ClResponse::Stream { .. } | ClResponse::File { .. } => {
                        Exit::Fail(HttpBridgeError::WsRejected(Box::new(
                            build_native_bytes_response(
                                StatusCode::BAD_REQUEST,
                                &[],
                                "text/plain",
                                Bytes::from_static(b"invalid WebSocket authorization reply"),
                            ),
                        )))
                    }
                }
            }
        },
    }
}

fn drive_effect_ws_session(
    core: Arc<SharedServerCore>,
    socket: &ResourceValue<WebSocketConnection>,
) -> Effect<(), HttpBridgeError, ServerEnv> {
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
        body: move |env: Arc<ServerEnv>, ctx| {
            let core = Arc::clone(&core);
            let socket = socket.try_clone();
            async move {
                let Ok(socket) = socket else {
                    return Exit::Success(());
                };
                let conn_id = env
                    .request()
                    .with_extensions(|ext| ext.get::<WsConnIdExt>().map(|c| c.0))
                    .unwrap_or(0);
                if conn_id == 0 {
                    return Exit::Success(());
                }
                run_ws_duplex_loop(&core, conn_id, &socket, &env, ctx).await;
                Exit::Success(())
            }
        },
    }
}

async fn run_ws_duplex_loop(
    core: &SharedServerCore,
    conn_id: u64,
    socket: &ResourceValue<WebSocketConnection>,
    env: &Arc<ServerEnv>,
    ctx: effect::NativeContext,
) {
    let outbound = AsyncQueue::<OutboundWsCmd>::new(QueueCapacity::Bounded(
        NonZeroUsize::MIN.saturating_add(255),
    ));
    core.active_ws.with(|m| {
        let _ = m.insert(conn_id, outbound.clone());
    });
    let mut pending_close = false;
    'session: loop {
        let Ok(recv_eff) = socket.with(WebSocketConnection::receive::<ServerEnv>) else {
            break;
        };
        let recv_ctx = ctx.clone();
        let recv_fut = effect! {
            run_in_context;
            context: recv_ctx,
            program: recv_eff,
            environment: Arc::clone(env),
        };
        let mut recv_fut = pin!(recv_fut);
        loop {
            let Ok(step_cancel) = env
                .request()
                .cancellation()
                .try_clone()
                .or_else(|_| core.env.op_cancel_pool.reserve())
                .or_else(|_| core.env.cancellation.try_clone())
            else {
                break 'session;
            };
            let take_fut = core.env.take_queue(&outbound, step_cancel);
            match race_futures(take_fut, &mut recv_fut).await {
                Either::Left(Exit::Success(OutboundWsCmd::Close)) => {
                    pending_close = true;
                    break 'session;
                }
                Either::Left(Exit::Success(cmd)) => {
                    if !handle_ws_outbound_cmd(socket, env, ctx.clone(), cmd).await {
                        break 'session;
                    }
                }
                Either::Left(_)
                | Either::Right(
                    Exit::Success(WebSocketReceive::Closed(_))
                    | Exit::Fail(_)
                    | Exit::Die(_)
                    | Exit::Interrupted
                    | Exit::FinalizationFailed(_),
                ) => break 'session,
                Either::Right(Exit::Success(WebSocketReceive::Message(msg))) => {
                    emit_ws_received_message(core, conn_id, env.request().cancellation(), msg)
                        .await;
                    break;
                }
            }
        }
    }
    if pending_close {
        let _ = handle_ws_outbound_cmd(socket, env, ctx, OutboundWsCmd::Close).await;
    }
    core.active_ws.with(|m| {
        let _ = m.remove(&conn_id);
    });
    if !core.shutting_down.load(Ordering::Acquire) {
        let ev = MandrillEvent {
            kind: MandrillEventKind::WsDisconnect as u32,
            status: MandrillStatus::Ok.as_i32(),
            resource_id: conn_id,
            ..MandrillEvent::empty()
        };
        if let Ok(timer_cancel) = Cancellation::try_new() {
            let _ = timeout_on_clock(
                &core.env.prepared_clock,
                Duration::from_millis(25),
                timer_cancel,
                core.env.event_ring.push_async(ev),
            )
            .await;
        }
    }
}

async fn emit_ws_received_message(
    core: &SharedServerCore,
    conn_id: u64,
    cancel: &Cancellation,
    msg: WebSocketMessage,
) {
    match msg {
        WebSocketMessage::Text(text) => {
            emit_ws_payload(
                core,
                conn_id,
                cancel,
                MandrillEventKind::WsMessageText,
                text.as_bytes(),
            )
            .await;
        }
        WebSocketMessage::Binary(bin) => {
            emit_ws_payload(
                core,
                conn_id,
                cancel,
                MandrillEventKind::WsMessageBytes,
                &bin,
            )
            .await;
        }
    }
}

async fn handle_ws_outbound_cmd(
    socket: &ResourceValue<WebSocketConnection>,
    env: &Arc<ServerEnv>,
    ctx: effect::NativeContext,
    cmd: OutboundWsCmd,
) -> bool {
    match cmd {
        OutboundWsCmd::Text(text) => {
            let Ok(eff) = socket.with(|c| c.send::<ServerEnv>(WebSocketMessage::Text(text.into())))
            else {
                return false;
            };
            matches!(
                effect! { run_in_context; context: ctx, program: eff, environment: Arc::clone(env), }
                    .await,
                Exit::Success(())
            )
        }
        OutboundWsCmd::Binary(bin) => {
            let Ok(eff) =
                socket.with(|c| c.send::<ServerEnv>(WebSocketMessage::Binary(bin.into())))
            else {
                return false;
            };
            matches!(
                effect! { run_in_context; context: ctx, program: eff, environment: Arc::clone(env), }
                    .await,
                Exit::Success(())
            )
        }
        OutboundWsCmd::Close => {
            if let Ok(eff) = socket.with(WebSocketConnection::close::<ServerEnv>) {
                let _ = effect! {
                    run_in_context;
                    context: ctx,
                    program: eff,
                    environment: Arc::clone(env),
                }
                .await;
            }
            false
        }
    }
}

async fn notify_stream_disconnect(core: &SharedServerCore, req_id: u64) {
    let was_open = core.active_streams.with(|m| m.remove(&req_id).is_some());
    if was_open && !core.shutting_down.load(Ordering::Acquire) {
        let ev = MandrillEvent {
            kind: MandrillEventKind::HttpClientDisconnect as u32,
            status: MandrillStatus::Ok.as_i32(),
            resource_id: req_id,
            ..MandrillEvent::empty()
        };
        if let Ok(timer_cancel) = Cancellation::try_new() {
            let _ = timeout_on_clock(
                &core.env.prepared_clock,
                Duration::from_millis(25),
                timer_cancel,
                core.env.event_ring.push_async(ev),
            )
            .await;
        }
    }
}

fn build_stream_reply(
    core: Arc<SharedServerCore>,
    req_id: u64,
    status: StatusCode,
    flags: u16,
    headers: Vec<(String, String)>,
    content_type: String,
    rx: AsyncQueue<StreamItem>,
) -> Reply<HttpBridgeError, ServerEnv> {
    let rx = Arc::new(rx);
    let body_prog = stream! {
        body |writer| {
            let core = Arc::clone(&core);
            let rx = Arc::clone(&rx);
            loop {
                let core_wait = Arc::clone(&core);
                let rx_wait = (*rx).clone();
                let item = effect_try_future! {
                    once;
                    body: move |cancel| async move {
                        let next = match core_wait.env.take_queue(&rx_wait, cancel).await {
                            Exit::Success(val) => Some(val),
                            Exit::Interrupted => {
                                notify_stream_disconnect(&core_wait, req_id).await;
                                None
                            }
                            Exit::Fail(_) | Exit::Die(_) | Exit::FinalizationFailed(_) => None,
                        };
                        Ok::<_, HttpBridgeError>(next)
                    },
                    on_error: core::convert::identity,
                }?;
                match item {
                    Some(StreamItem::Data(bytes)) => {
                        stream! { write; writer: writer, bytes: bytes }?;
                    }
                    Some(StreamItem::Trailers(trailers)) => {
                        writer.trailers(trailers)?;
                        break;
                    }
                    None => break,
                }
            }
            ()
        }
    };
    let is_sse = (flags & MANDRILL_RESPONSE_FLAG_SSE) != 0;
    let media_str = if !content_type.is_empty() {
        content_type
    } else if is_sse {
        String::from("text/event-stream; charset=utf-8")
    } else {
        String::from("application/octet-stream")
    };
    let media = HeaderValue::from_str(&media_str)
        .unwrap_or_else(|_| HeaderValue::from_static("application/octet-stream"));
    let body_reply = if is_sse {
        reply! { sse(body_prog) }
    } else {
        reply! { stream(body_prog, media) }
    };
    let mut final_reply = if let Ok(bs) = HttpStatus::new(status) {
        reply! { status(bs); source(body_reply); }
    } else {
        body_reply
    };
    for (k, v) in headers {
        if let (Ok(hn), Ok(hv)) =
            (HeaderName::from_bytes(k.as_bytes()), HeaderValue::from_str(&v))
        {
            final_reply = reply! { append_header(hn, hv); source(final_reply); };
        }
    }
    final_reply
}

fn make_cl_endpoint(
    core: Arc<SharedServerCore>,
    route_id: u32,
    _flags: u32,
    captures: Vec<(String, String)>,
) -> effect_server::Endpoint<HttpBridgeError, ServerEnv> {
    let captures = Arc::new(captures);
    endpoint! {
        let core = Arc::clone(&core);
        let captures = Arc::clone(&captures);
        effect_future! {
            exit_with_context;
            body: move |env: Arc<ServerEnv>, _ctx| {
                let core = Arc::clone(&core);
                let captures = Arc::clone(&captures);
                let req = env.request().try_clone().ok();
                async move {
                    let Some(req) = req else {
                        return Exit::Fail(HttpBridgeError::Server(ServerError::Invalid(
                            "request clone failed in ServerEnv".into(),
                        )));
                    };
                    match core.handle_request(req, route_id, (*captures).clone()).await {
                        Ok(reply) => Exit::Success(reply),
                        Err(err) => Exit::Fail(err),
                    }
                }
            },
        }?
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

async fn emit_ws_payload(
    core: &SharedServerCore,
    conn_id: u64,
    cancel: &Cancellation,
    kind: MandrillEventKind,
    data: &[u8],
) {
    if core.shutting_down.load(Ordering::Acquire) {
        return;
    }
    let (aux_id, payload_ptr, payload_len) = core
        .env
        .payloads
        .pin(data)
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
            race_futures(core.env.event_ring.push_async(ev), cancelled).await,
            Either::Left(Ok(()))
        ),
        Err(_) => core.env.event_ring.push_async(ev).await.is_ok(),
    };
    // ACL2 Domain 12: release pinned WS payload if EventRing push fails (e.g., shutdown).
    if !pushed && aux_id > 0 {
        let _ = core.env.payloads.release(aux_id);
    }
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

impl ServerState {
    #[must_use]
    pub fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        Self {
            core: Arc::new(SharedServerCore {
                env,
                server_config: MetadataLock::new(ServerConfig::default()),
                ws_config: MetadataLock::new(WsConfig::default()),
                multipart_policy: MetadataLock::new(None),
                sse_policy: MetadataLock::new(None),
                routes: MetadataLock::new(Vec::new()),
                route_validators: MetadataLock::new(BTreeMap::new()),
                stages: MetadataLock::new(Vec::new()),
                on_exit_log: MetadataLock::new(Vec::new()),
                on_exit_count: AtomicU64::new(0),
                web_hooks: MetadataLock::new(None),
                active_requests: MetadataLock::new(BTreeMap::new()),
                active_streams: MetadataLock::new(BTreeMap::new()),
                active_ws: MetadataLock::new(BTreeMap::new()),
                synthetic_responses: MetadataLock::new(BTreeMap::new()),
                synthetic_pending: MetadataLock::new(BTreeMap::new()),
                synthetic_tasks: MetadataLock::new(Vec::new()),
                next_req_id: AtomicU64::new(1),
                bound_port: AtomicU64::new(0),
                shutting_down: AtomicBool::new(false),
            }),
            live: MetadataLock::new(None),
        }
    }

    /// Install `effect_server_web` request/response hooks.
    pub fn set_web_hooks(&self, hooks: Arc<dyn WebRequestHooks>) {
        self.core.web_hooks.with(|slot| {
            *slot = Some(hooks);
        });
    }

    /// Validate and store `PreparedServer` configuration fail-closed before `start_listener`.
    pub fn configure_server(&self, cfg: &MandrillServerConfig) -> BridgeResult<()> {
        if self.live.with(|o| o.is_some()) {
            return Err((MandrillStatus::Conflict, "server listener already running"));
        }
        let validated = ServerConfig::from_abi(cfg)?;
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
        let parsed_etag = match etag {
            Some(s) if !s.is_empty() => Some(
                s.parse::<ETag>()
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid RFC 9110 ETag syntax"))?,
            ),
            Some(_) | None => None,
        };
        let last_modified = last_modified_unix_secs.map(parse_unix_secs_time);
        self.core.route_validators.with(|map| {
            let _ = map.insert(
                route_id,
                ResourceValidators {
                    exists,
                    etag: parsed_etag,
                    last_modified,
                },
            );
        });
        Ok(())
    }

    /// Drain recorded `OnExit` audit entries collected by `ServerPolicy::on_exit`.
    #[must_use]
    pub fn drain_on_exit_log(&self) -> Vec<OnExitRecord> {
        self.core.on_exit_log.with(core::mem::take)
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
        let reg = RegisteredRoute::parse(route_id, flags, name, pattern, method)?;
        self.core.routes.with(|list| {
            list.push(reg);
        });
        Ok(())
    }

    pub fn reverse_route(&self, name: &str, params: &[(&str, &str)]) -> BridgeResult<String> {
        let found = self
            .core
            .routes
            .with(|list| list.iter().find(|r| r.name == name).cloned())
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
        let phase = match phase_raw {
            0 => MandrillPipelinePhase::Before,
            1 => MandrillPipelinePhase::Preconditions,
            2 => MandrillPipelinePhase::After,
            3 => MandrillPipelinePhase::OnExit,
            _ => return Err((MandrillStatus::InvalidArg, "invalid pipeline phase")),
        };
        self.core.stages.with(|list| {
            list.push(PipelineStage {
                phase,
                order,
                key: key.to_owned(),
                value: value.to_owned(),
            });
        });
        Ok(())
    }

    fn assemble_prepared_server(
        &self,
        rt: &MandrillRuntimeInner,
        listen: SocketAddr,
        cfg: &ServerConfig,
        scope: &PreparedHostScope,
    ) -> BridgeResult<PreparedServer<HttpBridgeError, ServerEnv>> {
        let eff_router = self.core.build_effect_router(scope)?;
        let eff_server = build_inert_server(&self.core, rt, listen, cfg, eff_router)?;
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
        configure_prepared_server(prepared, &rt.memory, cfg, scope.capacity)
    }

    fn spawn_listener_actor(
        rt: &MandrillRuntimeInner,
        host_eff: Effect<PreparedHostResult<(), HttpBridgeError, ServerEnv>, Infallible, ServerEnv>,
        root_env: Arc<ServerEnv>,
        server_frames: RunFrames,
        port_ready_err: Deferred<ServerHost, MandrillStatus>,
    ) -> crate::runtime::TrackedTask {
        let env_err = Arc::clone(&rt.env);
        let (trace_hi, trace_lo, span_id) = rt.env.current_trace_ids();
        let inflight = crate::event_ring::InFlightGuard::begin_actor(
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
        );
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
            let _ = complete_deferred_framed(&env_err, &port_ready_err, Exit::Fail(err_status));
        })
    }

    /// Start a real `effect_server::PreparedServer` on `addr_str`.
    pub fn start_listener(&self, rt: &MandrillRuntimeInner, addr_str: &str) -> BridgeResult<u16> {
        let listen = SocketAddr::from_str(addr_str)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid listen socket address"))?;
        let cfg = self.core.server_config.with(|v| v.clone());
        let ws_cfg = self.core.ws_config.with(|v| v.clone());
        let ws_routes = self
            .core
            .routes
            .with(|list| list.iter().filter(|r| (r.flags & MANDRILL_ROUTE_FLAG_WEBSOCKET) != 0).count());
        let scope = prepare_server_scope_memory(rt, &cfg, &ws_cfg, ws_routes)?;
        let prepared = self.assemble_prepared_server(rt, listen, &cfg, &scope)?;
        let port_ready = Deferred::<ServerHost, MandrillStatus>::new();
        let stop_signal = Cancellation::try_new()
            .map_err(|e| (map_memory_status(e), "server stop Cancellation refused"))?;
        let stop_for_host = stop_signal
            .try_clone()
            .map_err(|e| (map_memory_status(e), "server stop Cancellation clone refused"))?;
        let root_env = build_root_server_env(rt)?;
        let host_eff = build_prepared_host_effect(
            prepared,
            &scope.storage,
            &scope.execution,
            port_ready.clone(),
            stop_for_host,
            Arc::clone(&self.core),
        )?;
        let join_handle = Self::spawn_listener_actor(
            rt,
            host_eff,
            root_env,
            scope.server_frames,
            port_ready.clone(),
        );
        let wait_cancel = rt
            .env
            .cancellation
            .try_clone()
            .map_err(|e| (map_memory_status(e), "Cancellation clone refused"))?;
        let bound_res = rt
            .env
            .block_on_timeout(
                Duration::from_secs(5),
                rt.env.await_deferred(&port_ready, wait_cancel),
            )
            .map_err(|_| (MandrillStatus::Timeout, "effect_server listener startup timed out"))
            .and_then(|bound_exit| match bound_exit {
                Exit::Success(h) => Ok(h),
                Exit::Fail(st) => Err((st, "effect_server listener startup failed")),
                Exit::Interrupted => {
                    Err((MandrillStatus::Cancelled, "effect_server startup cancelled"))
                }
                Exit::Die(_) | Exit::FinalizationFailed(_) => {
                    Err((MandrillStatus::IoError, "effect_server listener failed to bind"))
                }
            });
        let bound_host = match bound_res {
            Ok(h) => h,
            Err(err) => {
                let _ = stop_signal.request();
                rt.env.join_task_sync(&join_handle, Duration::from_secs(2));
                return Err(err);
            }
        };
        let port = bound_host.address.port();
        self.live.with(|slot| {
            *slot = Some(LiveServer {
                host: bound_host,
                stop_signal,
                join_handle: Some(join_handle),
            });
        });
        Ok(port)
    }

    /// Inject a zero-port synthetic HTTP request executed through a real `axum::Router` + 4-phase pipeline.
    pub fn inject_synthetic_request(
        &self,
        rt: &MandrillRuntimeInner,
        req: &SyntheticHttpRequest<'_>,
    ) -> BridgeResult<u64> {
        if rt.env.is_shutdown_requested() || self.core.shutting_down.load(Ordering::Acquire) {
            return Err((MandrillStatus::Closed, "runtime shutdown requested"));
        }
        let mut http_req =
            build_synthetic_http_request(req.method, req.path, req.query, req.headers, req.body)?;
        let (csp_nonce, locale_tag, trace_hi, trace_lo, trace_span_id) =
            self.core.apply_before_stages(http_req.headers_mut());
        let req_id = self.core.next_req_id.fetch_add(1, Ordering::Relaxed);
        let ready_gate = Deferred::<(), ()>::new();
        let done_gate = Deferred::<(), ()>::new();
        self.core.synthetic_pending.with(|m| {
            let _ = m.insert(req_id, done_gate.clone());
        });
        let synth_router = build_synthetic_axum_router(
            &self.core,
            SynthDispatchMeta {
                req_id,
                csp_nonce: csp_nonce.clone(),
                locale_tag,
                trace_hi,
                trace_lo,
                ready_gate: ready_gate.clone(),
            },
        )?;
        let core = Arc::clone(&self.core);
        let ready_on_done = ready_gate.clone();
        let guard = crate::event_ring::InFlightGuard::begin(
            Arc::clone(&rt.env),
            crate::event_ring::InFlightMeta {
                op_id: crate::event_ring::HTTP_SYNTH_OP_BASE | req_id,
                subsystem: "http",
                label: "synthetic_request",
                resource_id: req_id,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id: trace_span_id,
            },
        );
        let task = rt.env.spawn_tracked_handle(async move {
            let _guard = guard;
            run_synthetic_through_axum(
                core,
                synth_router,
                http_req,
                req_id,
                csp_nonce,
                ready_on_done,
                done_gate,
            )
            .await;
        });
        self.core.synthetic_tasks.with(|tasks| {
            tasks.retain(|t| !t.is_finished());
            tasks.push(task);
        });
        if let Ok(wait_cancel) = rt.env.cancellation.try_clone() {
            let _ = rt.env.block_on_timeout(
                Duration::from_secs(5),
                rt.env.await_deferred(&ready_gate, wait_cancel),
            );
        }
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
        if let Some(done) = self.core.synthetic_pending.with(|m| m.remove(&request_id))
            && let Ok(wait_cancel) = self.core.env.cancellation.try_clone()
        {
            let _ = self.core.env.block_on_timeout(
                Duration::from_secs(5),
                self.core.env.await_deferred(&done, wait_cancel),
            );
        }
        self.core.synthetic_responses.with(|m| {
            let Some(resp) = m.get(&request_id) else {
                return Err((MandrillStatus::NotFound, "synthetic response not found"));
            };
            let hdr_bytes = if packed {
                crate::http_helpers::pack_headers_binary(&resp.headers)
                    .map_err(|st| (st, "packed header encoding failed"))?
            } else {
                crate::http_helpers::format_headers_text(&resp.headers).into_bytes()
            };
            let fits = headers_cap >= hdr_bytes.len() && body_cap >= resp.body.len();
            let status = resp.status;
            let body = resp.body.clone();
            if fits {
                let _ = m.remove(&request_id);
            }
            Ok((status, hdr_bytes, body, fits))
        })
    }

    pub fn request_head(&self, request_id: u64) -> BridgeResult<MandrillHttpRequestHead> {
        self.core.active_requests.with(|m| {
            let req = m
                .get(&request_id)
                .ok_or((MandrillStatus::NotFound, "active HTTP request not found"))?;
            Ok(MandrillHttpRequestHead {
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
        })
    }

    pub fn request_header(&self, request_id: u64, index: u32) -> BridgeResult<MandrillHeaderPair> {
        self.core.active_requests.with(|m| {
            let req = m
                .get(&request_id)
                .ok_or((MandrillStatus::NotFound, "active HTTP request not found"))?;
            let idx = usize::try_from(index).map_err(|_| (MandrillStatus::InvalidArg, "index"))?;
            let (k, v) = req
                .headers
                .get(idx)
                .ok_or((MandrillStatus::NotFound, "header index out of bounds"))?;
            Ok(MandrillHeaderPair {
                name: native_interop::BorrowedSlice::from_slice(k.as_bytes()),
                value: native_interop::BorrowedSlice::from_slice(v.as_bytes()),
            })
        })
    }

    pub fn request_route_param(&self, request_id: u64, key: &str) -> BridgeResult<String> {
        self.core.active_requests.with(|m| {
            let req = m
                .get(&request_id)
                .ok_or((MandrillStatus::NotFound, "active HTTP request not found"))?;
            req.captures
                .iter()
                .find(|(k, _)| k == key)
                .map(|(_, v)| v.clone())
                .ok_or((MandrillStatus::NotFound, "route capture not found"))
        })
    }

    pub fn request_body(&self, request_id: u64) -> BridgeResult<Vec<u8>> {
        self.core.active_requests.with(|m| {
            let req = m
                .get(&request_id)
                .ok_or((MandrillStatus::NotFound, "active HTTP request not found"))?;
            Ok(req.body.clone())
        })
    }

    /// Pack the complete active request snapshot matching `cl/mandrill_ffi/http.lisp:%decode-request-snapshot`.
    pub fn request_snapshot(&self, request_id: u64) -> BridgeResult<Vec<u8>> {
        self.core.active_requests.with(|m| {
            let req = m
                .get(&request_id)
                .ok_or((MandrillStatus::NotFound, "active HTTP request not found"))?;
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
            Ok(out)
        })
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

    /// Linearly settle an active request with a finite byte body and optional HTTP trailers.
    pub fn respond_with_trailers(
        &self,
        request_id: u64,
        payload: ResponsePayload,
        trailers: &[(String, String)],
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
        let trailer_map = parse_header_map(trailers, "invalid HTTP trailer")?;
        if !trailer_map.is_empty() && BodyStatus::new(status).is_err() {
            return Err((
                MandrillStatus::InvalidArg,
                "body-forbidden status cannot emit trailers",
            ));
        }
        let responder = self.core.active_requests.with(|m| {
            m.get_mut(&request_id)
                .and_then(|req| req.responder.take())
                .ok_or((MandrillStatus::Closed, "HTTP request handle already settled or missing"))
        })?;
        if complete_deferred_framed(
            &self.core.env,
            &responder,
            Exit::Success(ClResponse::Bytes {
                status,
                headers,
                content_type,
                body: Bytes::from(body),
                trailers: trailer_map,
            }),
        ) {
            Ok(())
        } else {
            Err((MandrillStatus::Closed, "HTTP request client disconnected"))
        }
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
        let responder = self.core.active_requests.with(|m| {
            m.get_mut(&request_id)
                .and_then(|req| req.responder.take())
                .ok_or((MandrillStatus::Closed, "HTTP request handle already settled or missing"))
        })?;
        let path_buf = PathBuf::from(path);
        let opened_file = std::fs::File::open(&path_buf).ok();
        if complete_deferred_framed(
            &self.core.env,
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
        let status = StatusCode::from_u16(status_code)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid HTTP status code"))?;
        let responder = self.core.active_requests.with(|m| {
            m.get_mut(&request_id)
                .and_then(|req| req.responder.take())
                .ok_or((MandrillStatus::Closed, "HTTP request handle already settled or missing"))
        })?;
        let chunk_queue = AsyncQueue::<StreamItem>::new(QueueCapacity::Bounded(
            NonZeroUsize::MIN.saturating_add(63),
        ));
        self.core.active_streams.with(|m| {
            let _ = m.insert(request_id, chunk_queue.clone());
        });
        let stream_flags = flags | MANDRILL_RESPONSE_FLAG_STREAM;
        if complete_deferred_framed(
            &self.core.env,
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
            self.core.active_streams.with(|m| {
                if let Some(q) = m.remove(&request_id) {
                    shutdown_queue_framed(&self.core.env, &q, QueueShutdown::Discard);
                }
            });
            Err((MandrillStatus::Closed, "HTTP stream client disconnected"))
        }
    }

    pub fn stream_push_chunk(&self, request_id: u64, data: &[u8]) -> BridgeResult<()> {
        let queue = self
            .core
            .active_streams
            .with(|m| m.get(&request_id).cloned())
            .ok_or((MandrillStatus::NotFound, "HTTP stream handle not found"))?;
        try_offer_queue_framed(
            &self.core.env,
            &queue,
            StreamItem::Data(Bytes::copy_from_slice(data)),
        )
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
        let removed = self.core.active_streams.with(|m| m.remove(&request_id));
        let Some(queue) = removed else {
            return Err((MandrillStatus::NotFound, "HTTP stream handle not found"));
        };
        if !trailer_map.is_empty() {
            let _ = try_offer_queue_framed(&self.core.env, &queue, StreamItem::Trailers(trailer_map));
        }
        shutdown_queue_framed(&self.core.env, &queue, QueueShutdown::Drain);
        Ok(())
    }

    fn ws_send_cmd(&self, conn_id: u64, cmd: OutboundWsCmd) -> BridgeResult<()> {
        let is_close = matches!(cmd, OutboundWsCmd::Close);
        let queue = self
            .core
            .active_ws
            .with(|m| m.get(&conn_id).cloned())
            .ok_or((MandrillStatus::NotFound, "WebSocket connection not found"))?;
        try_offer_queue_framed(&self.core.env, &queue, cmd).map_err(|st| {
            if st == MandrillStatus::NoSlot {
                (st, "WebSocket outbound queue full")
            } else {
                (st, "WebSocket connection closed")
            }
        })?;
        if is_close {
            self.core.active_ws.with(|m| {
                if let Some(q) = m.remove(&conn_id) {
                    shutdown_queue_framed(&self.core.env, &q, QueueShutdown::Drain);
                }
            });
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

    pub fn ws_close(&self, conn_id: u64, _code: u16, _reason: &str) -> BridgeResult<()> {
        self.ws_send_cmd(conn_id, OutboundWsCmd::Close)
    }

    /// Gracefully stop any running `effect_server::PreparedServer` and clear active state before leak audit.
    pub fn shutdown(&self) {
        self.core.shutting_down.store(true, Ordering::Release);
        for q in self
            .core
            .active_ws
            .with(|m| core::mem::take(m).into_values().collect::<Vec<_>>())
        {
            shutdown_queue_framed(&self.core.env, &q, QueueShutdown::Discard);
        }
        for q in self
            .core
            .active_streams
            .with(|m| core::mem::take(m).into_values().collect::<Vec<_>>())
        {
            shutdown_queue_framed(&self.core.env, &q, QueueShutdown::Discard);
        }
        for req in self
            .core
            .active_requests
            .with(|m| core::mem::take(m).into_values().collect::<Vec<_>>())
        {
            if let Some(responder) = req.responder {
                let _ = complete_deferred_framed(
                    &self.core.env,
                    &responder,
                    Exit::Fail(MandrillStatus::Closed),
                );
            }
        }
        if let Some(mut live) = self.live.with(Option::take) {
            let _ = live.stop_signal.request();
            live.host.stop();
            let join_handle = live.join_handle.take();
            drop(live);
            if let Some(join) = join_handle {
                self.core.env.join_task_sync(&join, Duration::from_secs(10));
            }
        }
        for task in self.core.synthetic_tasks.with(core::mem::take) {
            self.core.env.join_task_sync(&task, Duration::from_secs(5));
        }
        for done in self
            .core
            .synthetic_pending
            .with(|m| core::mem::take(m).into_values().collect::<Vec<_>>())
        {
            let _ = complete_deferred_framed(&self.core.env, &done, Exit::Fail(()));
        }
        self.core.synthetic_responses.with(BTreeMap::clear);
    }
}

fn build_root_server_env(rt: &MandrillRuntimeInner) -> BridgeResult<Arc<ServerEnv>> {
    let cancel = rt
        .env
        .cancellation
        .try_clone()
        .map_err(|e| (map_memory_status(e), "Cancellation clone refused"))?;
    let req_cancel = cancel
        .try_clone()
        .map_err(|e| (map_memory_status(e), "root request Cancellation clone refused"))?;
    let request = Request::from_native(http::Request::new(Body::empty()), req_cancel)
        .map_err(|e| (map_memory_status(e), "root placeholder Request refused"))?;
    Ok(Arc::new(ServerEnv {
        cancellation: cancel,
        tasks: rt
            .env
            .tasks
            .try_clone()
            .map_err(|e| (map_memory_status(e), "TokioTasks clone refused"))?,
        blocking: rt
            .env
            .blocking
            .try_clone()
            .map_err(|e| (map_memory_status(e), "TokioBlocking clone refused"))?,
        clock: rt
            .env
            .clock
            .try_clone()
            .map_err(|e| (map_memory_status(e), "TokioClock clone refused"))?,
        request,
    }))
}

fn build_server_policy(
    core: &Arc<SharedServerCore>,
    cfg: &ServerConfig,
) -> ServerPolicy<HttpBridgeError, ServerEnv> {
    let base = server! {
        policy;
        body_policy: BodyPolicy {
            frames: cfg.body_frames,
            chunk_bytes: cfg.body_chunk_bytes,
        },
        host_policy: HostPolicy {
            drain: cfg.drain_timeout,
        },
        native_error: HttpBridgeError::Server,
        on_error: |err: HttpBridgeError| {
            effect_sync! {
                once;
                body: move || match err {
                    HttpBridgeError::WsRejected(resp) => reply! { native(*resp) },
                    HttpBridgeError::Server(e) => reply! {
                        native(build_native_bytes_response(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            &[],
                            "text/plain",
                            Bytes::from(format!("{e}")),
                        ))
                    },
                    HttpBridgeError::WebSocket(e) => reply! {
                        native(build_native_bytes_response(
                            StatusCode::BAD_REQUEST,
                            &[],
                            "text/plain",
                            Bytes::from(format!("{e:?}")),
                        ))
                    },
                },
            }
        },
    };
    let core_exit = Arc::clone(core);
    server! {
        policy;
        source: base,
        on_exit: move |_env: &ServerEnv, req: &Request, completion: &RequestCompletion<HttpBridgeError>| {
            let core = Arc::clone(&core_exit);
            let method = req.method().as_str().to_owned();
            let path = req.uri().path().to_owned();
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
                    core.record_on_exit(method, path, outcome, body_outcome, committed);
                },
            }
        },
    }
}

fn build_inert_server(
    core: &Arc<SharedServerCore>,
    rt: &MandrillRuntimeInner,
    listen: SocketAddr,
    cfg: &ServerConfig,
    eff_router: Router<HttpBridgeError, ServerEnv>,
) -> BridgeResult<Server<HttpBridgeError, ServerEnv>> {
    let core_before = Arc::clone(core);
    let core_after = Arc::clone(core);
    let tasks = rt
        .env
        .tasks
        .try_clone()
        .map_err(|e| (map_memory_status(e), "TokioTasks clone refused"))?;
    let blocking = rt
        .env
        .blocking
        .try_clone()
        .map_err(|e| (map_memory_status(e), "TokioBlocking clone refused"))?;
    let clock = rt
        .env
        .clock
        .try_clone()
        .map_err(|e| (map_memory_status(e), "TokioClock clone refused"))?;
    let policy = build_server_policy(core, cfg);
    let binding = server! {
        request_binding;
        body: move |req: Request| {
            let tasks = tasks.try_clone();
            let blocking = blocking.try_clone();
            let clock = clock.try_clone();
            effect_try_sync! {
                once;
                body: move || {
                    let tasks = tasks.map_err(|e| HttpBridgeError::Server(ServerError::Memory(e)))?;
                    let blocking = blocking.map_err(|e| HttpBridgeError::Server(ServerError::Memory(e)))?;
                    let clock = clock.map_err(|e| HttpBridgeError::Server(ServerError::Memory(e)))?;
                    let cancellation = req
                        .cancellation()
                        .try_clone()
                        .map_err(|e| HttpBridgeError::Server(ServerError::Memory(e)))?;
                    Ok(Arc::new(ServerEnv {
                        cancellation,
                        tasks,
                        blocking,
                        clock,
                        request: req,
                    }))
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

fn configure_prepared_server(
    mut prepared: PreparedServer<HttpBridgeError, ServerEnv>,
    mem: &PreparedMemory<'static>,
    cfg: &ServerConfig,
    capacity: PreparedHostCapacity,
) -> BridgeResult<PreparedServer<HttpBridgeError, ServerEnv>> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "PreparedServer storage preparation failed");
    let requests = capacity.connections.saturating_mul(capacity.requests_per_connection).max(1);
    let snapshots = PreparedRequestStorageCapacity::builtin_snapshots_for(requests)
        .map_err(map_mem)?
        .saturating_add(requests.saturating_mul(2));
    let req_storage = PreparedRequestStoragePool::prepare(
        mem,
        REGION_SERVER,
        PreparedRequestStorageCapacity { requests, snapshots },
    )
    .map_err(map_mem)?;
    prepared = server! { prepared_configure; source: prepared, request_storage(req_storage) }
        .map_err(map_mem)?;
    let resp_headers = Arc::new(
        PreparedResponseHeadersPool::prepare(mem, REGION_SERVER, requests).map_err(map_mem)?,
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

fn install_prepared_body_pools(
    mut prepared: PreparedServer<HttpBridgeError, ServerEnv>,
    mem: &PreparedMemory<'static>,
    cfg: &ServerConfig,
    requests: usize,
) -> BridgeResult<PreparedServer<HttpBridgeError, ServerEnv>> {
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
                PreparedServer::<HttpBridgeError, ServerEnv>::json_writer_sink_layout(),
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

fn apply_before_routing(core: &SharedServerCore, mut routing: RoutingRequest) -> RoutingRequest {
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
        });
    }
    routing
}

fn apply_after_response(
    core: &SharedServerCore,
    req: &Request,
    mut resp: http::Response<Body>,
) -> http::Response<Body> {
    let (nonce, peer_addr) = req.with_extensions(|e| {
        let meta = e.get::<RequestMetaExt>();
        let n = meta.map_or_default(|m| m.csp_nonce.clone());
        let p = e
            .get::<SocketAddr>()
            .copied()
            .or_else(|| meta.and_then(|m| m.peer_addr));
        (n, p)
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
    resp
}

fn build_prepared_host_effect(
    prepared: PreparedServer<HttpBridgeError, ServerEnv>,
    storage: &EffectConstruction<ServerEnv, HttpBridgeError>,
    execution: &PreparedScopedExecution<HttpBridgeError>,
    port_ready: Deferred<ServerHost, MandrillStatus>,
    stop_signal: Cancellation,
    core_port: Arc<SharedServerCore>,
) -> BridgeResult<Effect<PreparedHostResult<(), HttpBridgeError, ServerEnv>, Infallible, ServerEnv>> {
    server! {
        with_host;
        source: prepared,
        storage: storage,
        execution: execution,
        body: move |host: ServerHost| {
            let port_ready = port_ready.clone();
            let stop_signal = stop_signal.try_clone().ok();
            let core_port = Arc::clone(&core_port);
            let wait_host = host.try_clone();
            effect_try_future! {
                once;
                body: move |cancel| async move {
                    core_port.bound_port.store(u64::from(host.address.port()), Ordering::Relaxed);
                    let _ = complete_deferred_framed(&core_port.env, &port_ready, Exit::Success(host));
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

fn ws_bundle_shape(
    ws_cfg: &WsConfig,
    ws_conns: usize,
    ws_routes: usize,
) -> Result<WsBundleShape, MemoryError> {
    let layouts = WebSocketPolicy::<HttpBridgeError, ServerEnv>::frame_layouts()?;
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

fn ws_extra_partition_bytes(
    ws_cfg: &WsConfig,
    ws_conns: usize,
    ws_routes: usize,
) -> Result<usize, MemoryError> {
    if ws_routes == 0 {
        return Ok(0);
    }
    let shape = ws_bundle_shape(ws_cfg, ws_conns, ws_routes)?;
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
        .saturating_add(WebSocketMemory::storage_bytes(shape.mem_cap)?.get())
        .saturating_add(8 * 1024))
}

fn estimate_plan_bytes(
    plan: &SelectedHostPlan,
    cfg: &ServerConfig,
    ws_cfg: &WsConfig,
    ws_routes: usize,
) -> Result<usize, MemoryError> {
    let requests = plan
        .capacity
        .connections
        .saturating_mul(plan.capacity.requests_per_connection)
        .max(1);
    let snapshots = PreparedRequestStorageCapacity::builtin_snapshots_for(requests)?
        .saturating_add(requests.saturating_mul(2));
    let scope_demand = plan.exec.scope_limits.pool_demand::<HttpBridgeError>(plan.exec.scopes)?;
    let mut d = PreparedServer::<HttpBridgeError, ServerEnv>::host_partition_demand_with_request_controls(
        plan.capacity,
        plan.controls,
        1,
    )?
    .checked_add(PreparedRequestStoragePool::partition_demand(
        PreparedRequestStorageCapacity { requests, snapshots },
    )?)?
    .checked_add(PreparedResponseHeadersPool::partition_demand(requests)?)?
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
        .saturating_add(ws_extra_partition_bytes(ws_cfg, plan.ws_conns, ws_routes)?)
        .saturating_add(16 * 1024);
    if let Some(q) = cfg.request_queue {
        total = total.saturating_add(PreparedSemaphore::storage_bytes(q.waiters)?.get());
    }
    if cfg.enable_json_writer_pool {
        total = total.saturating_add(64 * 1024 * requests);
    }
    Ok(total)
}

fn build_host_plan_for_capacity(
    cap: PreparedHostCapacity,
    ws_routes: usize,
) -> Result<SelectedHostPlan, MemoryError> {
    let requests = cap
        .connections
        .checked_mul(cap.requests_per_connection)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let controls = build_request_controls(requests);
    let mut exec =
        PreparedServer::<HttpBridgeError, ServerEnv>::host_execution_demand::<()>(cap, controls, 1)?;
    let ws_conns = if ws_routes > 0 { cap.connections } else { 0 };
    let ws_extra_recipes = ws_routes
        .saturating_mul(6)
        .saturating_add(ws_conns.saturating_mul(6));
    exec.recipe_frames = exec
        .recipe_frames
        .saturating_add(requests * 2 + 4 + ws_extra_recipes);
    let extra_frames = if ws_routes > 0 {
        ws_conns.saturating_mul(4).saturating_add(2)
    } else {
        2
    };
    exec.work_frames = exec.work_frames.saturating_add(extra_frames);
    exec.cleanup_run_frames = exec.cleanup_run_frames.saturating_add(extra_frames);
    exec.scopes = exec.scopes.saturating_add(ws_conns);
    exec.scope_callback_frames = exec
        .scope_callback_frames
        .saturating_add(ws_conns.saturating_mul(2).saturating_add(4));
    let extra_cancels = requests.saturating_add(ws_conns.saturating_mul(2)).saturating_add(2);
    exec.detached_cancellation_slots = exec.detached_cancellation_slots.saturating_add(extra_cancels);
    exec.child_cancellation_nodes = exec.child_cancellation_nodes.saturating_add(extra_cancels);
    exec.child_cancellation_groups = exec.child_cancellation_groups.saturating_add(ws_conns + 2);
    exec.child_cancellation_links_per_group = exec
        .child_cancellation_links_per_group
        .saturating_add(extra_cancels);
    exec.cancellation_listeners_per_slot = exec.cancellation_listeners_per_slot.max(8);
    exec.cleanup_buffers = exec
        .cleanup_buffers
        .saturating_add(ws_conns.saturating_mul(2).saturating_add(2));
    exec.panic_slots = exec
        .panic_slots
        .saturating_add(ws_conns.saturating_mul(4).saturating_add(4));
    let min_work = Layout::from_size_align(2048, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let sleep_layout = TokioClock::sleep_frame_layout();
    let work_layout = layout_envelope(&[exec.work_frame_layout, sleep_layout, min_work])?;
    let cleanup_layout = layout_envelope(&[exec.cleanup_run_frame_layout, sleep_layout, min_work])?;
    let mut recipe_layout = exec.recipe_frame_layout;
    if ws_routes > 0 {
        let ws_layouts = WebSocketPolicy::<HttpBridgeError, ServerEnv>::frame_layouts()?;
        let min_ws_recipe =
            Layout::from_size_align(1024, 64).map_err(|_| MemoryError::InvalidLayout)?;
        recipe_layout = layout_envelope(&[recipe_layout, ws_layouts.policy_capture, min_ws_recipe])?;
    }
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

fn select_server_host_plan(
    server_budget: usize,
    cfg: &ServerConfig,
    ws_cfg: &WsConfig,
    ws_routes: usize,
) -> BridgeResult<SelectedHostPlan> {
    if let Some(explicit_cap) = cfg.host_capacity {
        let plan = build_host_plan_for_capacity(explicit_cap, ws_routes)
            .map_err(|e| (map_memory_status(e), "explicit host capacity overflow"))?;
        let need = estimate_plan_bytes(&plan, cfg, ws_cfg, ws_routes)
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
        if let Ok(plan) = build_host_plan_for_capacity(cap, ws_routes)
            && estimate_plan_bytes(&plan, cfg, ws_cfg, ws_routes)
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

fn prepare_ws_bundle(
    mem: &PreparedMemory<'static>,
    ws_cfg: &WsConfig,
    ws_conns: usize,
    ws_routes: usize,
) -> Result<WsPreparedBundle, MemoryError> {
    let shape = ws_bundle_shape(ws_cfg, ws_conns, ws_routes)?;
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

fn prepare_server_scope_memory(
    rt: &MandrillRuntimeInner,
    cfg: &ServerConfig,
    ws_cfg: &WsConfig,
    ws_routes: usize,
) -> BridgeResult<PreparedHostScope> {
    if rt.config.server_bytes == 0 {
        return Err((
            MandrillStatus::SubsystemDisabled,
            "server subsystem disabled (server_bytes == 0)",
        ));
    }
    let map_mem = |e: MemoryError| (map_memory_status(e), "server scope memory refused");
    let usage = rt.memory.usage(REGION_SERVER).map_err(map_mem)?;
    let server_budget = usage.committed.get().saturating_sub(usage.active_backing.get());
    let plan = select_server_host_plan(server_budget, cfg, ws_cfg, ws_routes)?;
    let mem = &rt.memory;
    let recipes = mem
        .frames(REGION_SERVER, plan.exec.recipe_frames, plan.recipe_layout)
        .map_err(map_mem)?;
    let server_frames =
        prepare_server_run_frames(mem, &plan.exec, plan.work_layout, plan.cleanup_layout)
            .map_err(map_mem)?;
    let result_frames = mem
        .frames(REGION_SERVER, plan.exec.result_frames, plan.exec.result_frame_layout)
        .map_err(map_mem)?;
    let listeners = plan.exec.cleanup_return_listeners.max(2);
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<HttpBridgeError>::prepare_with_return_listeners(
            mem,
            REGION_SERVER,
            plan.exec.cleanup_buffers,
            plan.exec.cleanup_entries_per_buffer,
            listeners,
        )
        .map_err(map_mem)?,
        mem.frames_with_return_listeners(
            REGION_SERVER,
            plan.exec.cleanup_buffers,
            plan.exec.cleanup_frame_layout,
            listeners,
        )
        .map_err(map_mem)?,
    );
    let panics = PreparedPanicPool::prepare(mem, REGION_SERVER, plan.panic_cfg).map_err(map_mem)?;
    let pool = effect_scope! {
        prepare_pool;
        memory: mem,
        metadata: REGION_SERVER,
        scopes: plan.exec.scopes,
        limits: plan.exec.scope_limits,
        callbacks: mem
            .frames(REGION_SERVER, plan.exec.scope_callback_frames, plan.cb_layout)
            .map_err(map_mem)?,
        cleanup: cleanup.try_clone().map_err(map_mem)?,
        panic_diagnostics: panics,
    }
    .map_err(map_mem)?;
    let execution = effect_scope! {
        prepare_execution;
        scopes: &pool,
        frames: &server_frames,
    }
    .map_err(map_mem)?;
    let storage = effect! {
        construction;
        pool: &recipes,
        on_capacity: |e| HttpBridgeError::Server(ServerError::Memory(e)),
    }
    .map_err(map_mem)?;
    let ws = if ws_routes > 0 {
        Some(prepare_ws_bundle(mem, ws_cfg, plan.ws_conns, ws_routes).map_err(map_mem)?)
    } else {
        None
    };
    Ok(PreparedHostScope {
        storage,
        execution,
        server_frames,
        result_frames,
        cleanup,
        capacity: plan.capacity,
        controls: plan.controls,
        ws,
    })
}

#[derive(Clone)]
struct SynthRouteEntry {
    route_id: u32,
    methods: HttpMethodSet,
    capture_names: Vec<String>,
    empty_tail: Option<String>,
}

#[derive(Clone)]
struct SynthDispatchMeta {
    req_id: u64,
    csp_nonce: String,
    locale_tag: String,
    trace_hi: u64,
    trace_lo: u64,
    ready_gate: Deferred<(), ()>,
}

fn collect_synth_route_groups(
    routes: &[RegisteredRoute],
) -> BridgeResult<BTreeMap<String, Vec<SynthRouteEntry>>> {
    let mut groups: BTreeMap<String, Vec<SynthRouteEntry>> = BTreeMap::new();
    for reg in routes {
        let methods = parse_method_set(&reg.method)?;
        let pattern = RegisteredRoute::axum_pattern(&reg.segments);
        groups.entry(pattern).or_default().push(SynthRouteEntry {
            route_id: reg.route_id,
            methods: methods.clone(),
            capture_names: reg.capture_names.clone(),
            empty_tail: None,
        });
        if (reg.flags & MANDRILL_ROUTE_FLAG_TRAVERSE) == 0 {
            continue;
        }
        if let Some((RouteSegment::CatchAll(tail), prefix)) = reg.segments.split_last() {
            if !has_matching_bare_route(routes, reg, prefix) && !prefix.is_empty() {
                let bare_pat = RegisteredRoute::axum_pattern(prefix);
                let mut base_caps = reg.capture_names.clone();
                let _ = base_caps.pop();
                let bare_entry = SynthRouteEntry {
                    route_id: reg.route_id,
                    methods,
                    capture_names: base_caps,
                    empty_tail: Some(tail.clone()),
                };
                groups.entry(bare_pat.clone()).or_default().push(bare_entry.clone());
                groups.entry(format!("{bare_pat}/")).or_default().push(bare_entry);
            }
        } else {
            let mut trav_segs = reg.segments.clone();
            trav_segs.push(RouteSegment::CatchAll(String::from("subpath")));
            let mut names = reg.capture_names.clone();
            names.push(String::from("subpath"));
            let trav_pat = RegisteredRoute::axum_pattern(&trav_segs);
            groups.entry(trav_pat).or_default().push(SynthRouteEntry {
                route_id: reg.route_id,
                methods,
                capture_names: names,
                empty_tail: None,
            });
        }
    }
    Ok(groups)
}

fn format_allow_header(entries: &[SynthRouteEntry]) -> String {
    const ORDER: &[Method] = &[
        Method::GET,
        Method::HEAD,
        Method::POST,
        Method::PUT,
        Method::PATCH,
        Method::DELETE,
        Method::OPTIONS,
    ];
    let mut allowed = Vec::new();
    for m in ORDER {
        if entries.iter().any(|e| e.methods.methods().contains(m)) {
            allowed.push(m.as_str());
        }
    }
    allowed.join(", ")
}

fn build_synthetic_axum_router(
    core: &Arc<SharedServerCore>,
    meta: SynthDispatchMeta,
) -> BridgeResult<AxumRouter> {
    let routes = core.routes.with(|v| v.clone());
    let groups = collect_synth_route_groups(&routes)?;
    let mut axum_router = AxumRouter::new();
    for (pattern, entries) in groups {
        let entries = Arc::new(entries);
        let svc_core = Arc::clone(core);
        let svc_meta = meta.clone();
        axum_router = axum_router.route_service(
            &pattern,
            service_fn(move |req: http::Request<Body>| {
                let core = Arc::clone(&svc_core);
                let entries = Arc::clone(&entries);
                let meta = svc_meta.clone();
                async move {
                    Ok::<_, Infallible>(handle_synthetic_matched(core, entries, meta, req).await)
                }
            }),
        );
    }
    let fb_core = Arc::clone(core);
    let fb_meta = meta;
    axum_router = axum_router.fallback_service(service_fn(move |req: http::Request<Body>| {
        let core = Arc::clone(&fb_core);
        let meta = fb_meta.clone();
        async move {
            Ok::<_, Infallible>(
                dispatch_synthetic_cl(core, 0, Vec::new(), meta, req, false).await,
            )
        }
    }));
    Ok(axum_router)
}

async fn handle_synthetic_matched(
    core: Arc<SharedServerCore>,
    entries: Arc<Vec<SynthRouteEntry>>,
    meta: SynthDispatchMeta,
    req: http::Request<Body>,
) -> http::Response<Body> {
    let method = req.method().clone();
    let Some(entry) = entries.iter().find(|e| e.methods.methods().contains(&method)) else {
        let allow = format_allow_header(&entries);
        let mut resp = http::Response::new(Body::empty());
        *resp.status_mut() = StatusCode::METHOD_NOT_ALLOWED;
        if let Ok(hv) = HeaderValue::from_str(&allow) {
            resp.headers_mut().insert(ALLOW, hv);
        }
        return resp;
    };
    let (mut parts, body) = req.into_parts();
    let extracted = if entry.capture_names.is_empty() {
        Ok(AxumPath(BTreeMap::new()))
    } else {
        AxumPath::<BTreeMap<String, String>>::from_request_parts(&mut parts, &()).await
    };
    let Ok(AxumPath(cap_map)) = extracted else {
        return build_native_bytes_response(StatusCode::BAD_REQUEST, &[], "", Bytes::new());
    };
    let mut captures: Vec<(String, String)> = entry
        .capture_names
        .iter()
        .filter_map(|name| cap_map.get(name).map(|val| (name.clone(), val.clone())))
        .collect();
    if let Some(tail) = &entry.empty_tail {
        captures.push((tail.clone(), String::new()));
    }
    let rebuilt = http::Request::from_parts(parts, body);
    let suppress_head_body = method == Method::HEAD;
    dispatch_synthetic_cl(core, entry.route_id, captures, meta, rebuilt, suppress_head_body).await
}

async fn postprocess_synthetic_cl(
    hooks: Option<&Arc<dyn WebRequestHooks>>,
    cl_resp: &mut Option<ClResponse>,
    ctx: &WebResponseContext<'_>,
) {
    if let Some(h) = hooks
        && let Some(ClResponse::Bytes {
            status,
            headers,
            content_type,
            body,
            trailers,
        }) = cl_resp
        && trailers.is_empty()
    {
        h.postprocess_finite_response(ctx, status, headers, content_type, body)
            .await;
    }
}

async fn suppress_head_body_if_needed(
    mut resp: http::Response<Body>,
    suppress_head_body: bool,
) -> http::Response<Body> {
    if suppress_head_body {
        let len = resp.headers().get(CONTENT_LENGTH).cloned();
        let (mut rparts, rbody) = resp.into_parts();
        if len.is_none()
            && let Ok(b) = to_bytes(rbody, 16 * 1024 * 1024).await
            && !b.is_empty()
        {
            rparts
                .headers
                .insert(CONTENT_LENGTH, HeaderValue::from(b.len()));
        }
        resp = http::Response::from_parts(rparts, Body::empty());
    }
    resp
}

fn build_synthetic_active_request(
    core: &SharedServerCore,
    route_id: u32,
    captures: Vec<(String, String)>,
    meta: SynthDispatchMeta,
    parts: &http::request::Parts,
    body_bytes: &[u8],
    responder: Deferred<ClResponse, MandrillStatus>,
) -> ActiveHttpRequest {
    let peer = parts.extensions.get::<SocketAddr>().copied();
    let secure_transport = core.resolve_secure_transport(peer, &parts.headers);
    let remote_addr = peer.map_or_else(|| String::from("127.0.0.1"), |a| a.ip().to_string());
    ActiveHttpRequest {
        request_id: meta.req_id,
        route_id,
        method: parts.method.as_str().to_owned(),
        path: parts.uri.path().to_owned(),
        query: parts.uri.query().unwrap_or("").to_owned(),
        csp_nonce: meta.csp_nonce,
        locale_tag: meta.locale_tag,
        trace_hi: meta.trace_hi,
        trace_lo: meta.trace_lo,
        headers: collect_http_headers(&parts.headers),
        captures,
        body: body_bytes.to_vec(),
        server_port: 0,
        is_websocket: false,
        secure_transport,
        remote_addr,
        protocol: format!("{:?}", parts.version),
        responder: Some(responder),
    }
}

async fn dispatch_synthetic_cl(
    core: Arc<SharedServerCore>,
    route_id: u32,
    captures: Vec<(String, String)>,
    meta: SynthDispatchMeta,
    req: http::Request<Body>,
    suppress_head_body: bool,
) -> http::Response<Body> {
    if let Some(validators) = core.resolve_validators(route_id)
        && let Some(short_resp) =
            evaluate_validators_short_circuit(&validators, req.method(), req.headers())
    {
        return short_resp;
    }
    let hooks = core.web_hooks.with(|v| v.clone());
    if let Some(h) = &hooks
        && let Some(short_resp) = h
            .check_before_request(
                req.method(),
                req.uri().path(),
                req.uri().query(),
                req.headers(),
            )
            .await
    {
        let _ = complete_deferred_framed(&core.env, &meta.ready_gate, Exit::Success(()));
        return short_resp;
    }
    let max_bytes = core.effective_max_body_bytes();
    let (parts, body) = req.into_parts();
    let Ok(body_bytes) = to_bytes(body, max_bytes).await else {
        return build_native_bytes_response(StatusCode::PAYLOAD_TOO_LARGE, &[], "", Bytes::new());
    };
    let peer = parts.extensions.get::<SocketAddr>().copied();
    let responder = Deferred::<ClResponse, MandrillStatus>::new();
    let req_headers = parts.headers.clone();
    let req_method = parts.method.clone();
    let req_path = parts.uri.path().to_owned();
    let req_query = parts.uri.query().map(str::to_owned);
    let nonce_for_post = meta.csp_nonce.clone();
    let req_id = meta.req_id;
    let trace_hi = meta.trace_hi;
    let trace_lo = meta.trace_lo;
    let ready_gate = meta.ready_gate.clone();
    let active = build_synthetic_active_request(
        &core,
        route_id,
        captures,
        meta,
        &parts,
        &body_bytes,
        responder.clone(),
    );
    core.active_requests.with(|m| {
        let _ = m.insert(req_id, active);
    });
    let _ = complete_deferred_framed(&core.env, &ready_gate, Exit::Success(()));
    let event = MandrillEvent {
        kind: MandrillEventKind::HttpRequest as u32,
        status: MandrillStatus::Ok.as_i32(),
        resource_id: req_id,
        aux_id: u64::from(route_id),
        trace_id_hi: trace_hi,
        trace_id_lo: trace_lo,
        ..MandrillEvent::empty()
    };
    let mut cl_resp = await_synthetic_cl_response(&core, &responder, event).await;
    core.active_requests.with(|m| {
        let _ = m.remove(&req_id);
    });
    let ctx = WebResponseContext {
        nonce: &nonce_for_post,
        method: &req_method,
        path: &req_path,
        query: req_query.as_deref(),
        req_headers: &req_headers,
        peer_addr: peer,
    };
    postprocess_synthetic_cl(hooks.as_ref(), &mut cl_resp, &ctx).await;
    let resp = settle_synthetic_cl_body(&core, cl_resp, &req_method, &req_headers).await;
    suppress_head_body_if_needed(resp, suppress_head_body).await
}

async fn await_synthetic_cl_response(
    core: &SharedServerCore,
    responder: &Deferred<ClResponse, MandrillStatus>,
    event: MandrillEvent,
) -> Option<ClResponse> {
    let cancel = core
        .env
        .op_cancel_pool
        .reserve()
        .or_else(|_| core.env.cancellation.try_clone())
        .ok()?;
    let resp_fut = core.env.await_deferred(responder, cancel);
    match race_futures(resp_fut, core.env.event_ring.push_async(event)).await {
        Either::Left(Exit::Success(resp)) => Some(resp),
        Either::Left(_) | Either::Right(Err(_)) => None,
        Either::Right(Ok(())) => {
            let c = core
                .env
                .op_cancel_pool
                .reserve()
                .or_else(|_| core.env.cancellation.try_clone())
                .ok()?;
            match core.env.await_deferred(responder, c).await {
                Exit::Success(r) => Some(r),
                Exit::Fail(_)
                | Exit::Die(_)
                | Exit::Interrupted
                | Exit::FinalizationFailed(_) => None,
            }
        }
    }
}

async fn settle_synthetic_cl_body(
    core: &SharedServerCore,
    cl_resp: Option<ClResponse>,
    req_method: &Method,
    req_headers: &HeaderMap,
) -> http::Response<Body> {
    match cl_resp {
        Some(ClResponse::Bytes {
            status,
            headers,
            content_type,
            body,
            trailers,
        }) => {
            let mut resp = build_native_bytes_response(status, &headers, &content_type, body);
            for (k, v) in trailers {
                if let Some(name) = k {
                    resp.headers_mut().append(name, v);
                }
            }
            resp
        }
        Some(ClResponse::Stream {
            status,
            flags,
            headers,
            content_type,
            rx,
        }) => {
            let mut collected = Vec::new();
            let mut trailers = HeaderMap::new();
            while let Ok(c) = core.env.cancellation.try_clone() {
                match core.env.take_queue(&rx, c).await {
                    Exit::Success(StreamItem::Data(chunk)) => collected.extend_from_slice(&chunk),
                    Exit::Success(StreamItem::Trailers(t)) => {
                        trailers = t;
                        break;
                    }
                    Exit::Fail(_)
                    | Exit::Die(_)
                    | Exit::Interrupted
                    | Exit::FinalizationFailed(_) => break,
                }
            }
            let is_sse = (flags & MANDRILL_RESPONSE_FLAG_SSE) != 0;
            let media_str = if !content_type.is_empty() {
                content_type
            } else if is_sse {
                String::from("text/event-stream; charset=utf-8")
            } else {
                String::from("application/octet-stream")
            };
            let mut resp =
                build_native_bytes_response(status, &headers, &media_str, Bytes::from(collected));
            for (k, v) in trailers {
                if let Some(name) = k {
                    resp.headers_mut().append(name, v);
                }
            }
            resp
        }
        Some(ClResponse::File {
            path,
            opened_file,
            content_type,
            headers,
        }) => serve_synthetic_file(
            &path,
            opened_file,
            &content_type,
            &headers,
            req_method,
            req_headers,
        ),
        None => build_native_bytes_response(
            StatusCode::INTERNAL_SERVER_ERROR,
            &[],
            "",
            Bytes::new(),
        ),
    }
}

fn serve_synthetic_file(
    path: &Path,
    opened_file: Option<std::fs::File>,
    content_type: &str,
    headers: &[(String, String)],
    req_method: &Method,
    req_headers: &HeaderMap,
) -> http::Response<Body> {
    let Some(mut file) = opened_file.or_else(|| std::fs::File::open(path).ok()) else {
        return build_native_bytes_response(StatusCode::NOT_FOUND, &[], "text/plain", Bytes::new());
    };
    let Ok(meta) = file.metadata() else {
        return build_native_bytes_response(StatusCode::INTERNAL_SERVER_ERROR, &[], "", Bytes::new());
    };
    let length = meta.len();
    let media = if content_type.is_empty() {
        "application/octet-stream"
    } else {
        content_type
    };
    let range_outcome = if *req_method == Method::GET {
        resolve_single_byte_range(
            req_headers.get(RANGE),
            req_headers.get(IF_RANGE),
            None,
            None,
            length,
        )
    } else {
        Ok(ByteRangeOutcome::Full)
    };
    let (status, start, end, partial) = match range_outcome {
        Ok(ByteRangeOutcome::Full) => (StatusCode::OK, 0_u64, length, false),
        Ok(ByteRangeOutcome::Partial {
            start,
            end_inclusive,
        }) => (
            StatusCode::PARTIAL_CONTENT,
            start,
            end_inclusive.saturating_add(1),
            true,
        ),
        Ok(ByteRangeOutcome::Unsatisfiable) => {
            let mut resp = build_native_bytes_response(
                StatusCode::RANGE_NOT_SATISFIABLE,
                headers,
                media,
                Bytes::new(),
            );
            if let Ok(hv) = HeaderValue::from_str(&format!("bytes */{length}")) {
                resp.headers_mut().insert(CONTENT_RANGE, hv);
            }
            return resp;
        }
        Err(_) => {
            return build_native_bytes_response(
                StatusCode::BAD_REQUEST,
                &[],
                "text/plain",
                Bytes::new(),
            );
        }
    };
    let span = usize::try_from(end.saturating_sub(start)).unwrap_or(0);
    let mut buf = vec![0_u8; span];
    if *req_method != Method::HEAD
        && span > 0
        && (std::io::Seek::seek(&mut file, SeekFrom::Start(start)).is_err()
            || std::io::Read::read_exact(&mut file, &mut buf).is_err())
    {
        return build_native_bytes_response(StatusCode::INTERNAL_SERVER_ERROR, &[], "", Bytes::new());
    }
    let body = if *req_method == Method::HEAD {
        Bytes::new()
    } else {
        Bytes::from(buf)
    };
    let mut resp = build_native_bytes_response(status, headers, media, body);
    resp.headers_mut()
        .insert(ACCEPT_RANGES, HeaderValue::from_static("bytes"));
    resp.headers_mut()
        .insert(CONTENT_LENGTH, HeaderValue::from(span));
    if partial && let Ok(hv) = HeaderValue::from_str(&format!("bytes {start}-{}/{length}", end.saturating_sub(1))) {
        resp.headers_mut().insert(CONTENT_RANGE, hv);
    }
    resp
}

async fn run_synthetic_through_axum(
    core: Arc<SharedServerCore>,
    mut router: AxumRouter,
    http_req: http::Request<Body>,
    req_id: u64,
    csp_nonce: String,
    ready_gate: Deferred<(), ()>,
    done_gate: Deferred<(), ()>,
) {
    let req_method = http_req.method().clone();
    let method_str = req_method.as_str().to_owned();
    let path_str = http_req.uri().path().to_owned();
    let query_str = http_req.uri().query().map(str::to_owned);
    let req_headers = http_req.headers().clone();
    let peer_addr = http_req.extensions().get::<SocketAddr>().copied();
    let mut resp = match router.call(http_req).await {
        Ok(r) => r,
        Err(never) => match never {},
    };
    if resp.status() == StatusCode::NOT_FOUND
        && let Some(h) = core.web_hooks.with(|v| v.clone())
        && let Some(short_resp) = h
            .check_before_request(&req_method, &path_str, query_str.as_deref(), &req_headers)
            .await
    {
        resp = short_resp;
    }
    let ctx = WebResponseContext {
        nonce: &csp_nonce,
        method: &req_method,
        path: &path_str,
        query: query_str.as_deref(),
        req_headers: &req_headers,
        peer_addr,
    };
    core.apply_after_stages(&ctx, &mut resp);
    let status = resp.status().as_u16();
    let resp_headers = collect_http_headers(resp.headers());
    let body_bytes = to_bytes(resp.into_body(), 16 * 1024 * 1024)
        .await
        .map_or_default(|b| b.to_vec());
    core.synthetic_responses.with(|m| {
        let _ = m.insert(
            req_id,
            SettledSyntheticResponse {
                status,
                headers: resp_headers,
                body: body_bytes,
            },
        );
    });
    core.record_on_exit(method_str, path_str, "success", "completed", true);
    let _ = complete_deferred_framed(&core.env, &ready_gate, Exit::Success(()));
    let _ = complete_deferred_framed(&core.env, &done_gate, Exit::Success(()));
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
    let uri_str = if query.is_empty() {
        path.to_owned()
    } else {
        format!("{path}?{query}")
    };
    let uri = http::Uri::from_str(&uri_str)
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
