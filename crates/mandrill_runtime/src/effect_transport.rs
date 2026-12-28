//! Real `crates/effect::http::HttpTransport` (wrapped by `effect_otel::PropagatingTransport`
//! for W3C `traceparent` injection) and real `crates/effect::websocket::WebSocketTransport`
//! (`effect_socket!`) backed by regional `Http*Memory` and `WebSocket*Memory` pools.
//!
//! Supports both pluggable CL/`EventRing` transport settlement and direct in-process loopback
//! execution against `rt.server` (`ServerState::inject_synthetic_request`) when targeting
//! `http://loopback/...` or `http://127.0.0.1:<port>/...`.

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillStatus};
use crate::event_ring::InFlightMeta;
use crate::ffi::{BridgeResult, map_defect_status, map_memory_status};
use crate::http::SyntheticHttpRequest;
use crate::http_helpers::{format_headers_text, pack_headers_binary};
use crate::memory::{
    BASE_ALIGNMENT, exact_payload_demand, prepare_subregion_with_alloc, run_frames_work_layout,
};
use crate::runtime::{Either, MandrillRuntimeEnv, MandrillRuntimeInner, OpEnv, race_futures};
use effect::http::{
    FetchFailure, HasHttpTransport, HttpBody, HttpBodyMemory, HttpBodyMemoryCapacity,
    HttpBodyReadError, HttpBodyStorage, HttpHeaders, HttpHeadersCapacity, HttpHeadersMemory,
    HttpMethod, HttpRequest, HttpRequestMemory, HttpRequestMemoryCapacity, HttpResponse,
    HttpResponseContext, HttpResponseMemory, HttpResponseMemoryCapacity, HttpResponseStorage,
    HttpStatus, HttpTransport, HttpTransportError, OwnedHttpBody, PreparedTransportFuture,
    TransportFuture, text as http_text, with_response,
};
use effect::memory::{
    Bytes, FramePool, Memory, MemoryError, MemoryPolicy, MetadataLock, PreparedMemory,
    RegionAllocator, RegionId, RunFrames, SharedFrameValue,
};
use effect::websocket::{
    HasWebSocketTransport, InvalidWebSocketMessage, OwnedWebSocket, WebSocket,
    WebSocketCloseInfo, WebSocketConnectOptions, WebSocketConnection, WebSocketError,
    WebSocketFragmentKind, WebSocketFrame, WebSocketLimits, WebSocketMemory,
    WebSocketMemoryCapacity, WebSocketMessage, WebSocketMetadataCapacity, WebSocketMetadataMemory,
    WebSocketReceive, WebSocketTextStorage, WebSocketTransport, WebSocketTransportError,
};
use effect::{
    AsyncQueue, Cancellation, ClockError, Defect, DefectKind, Deferred, Effect, EffectEnvironment,
    Exit, LibraryDefect, PanicMessageOverflow, PreparedCleanupConfig, PreparedCleanupPool,
    PreparedPanicConfig, PreparedPanicPool, PreparedProviderAdmission, PreparedScopeLimits,
    PreparedUtf8DiagnosticPool, QueueCapacity, QueueError, QueueShutdown, ResourceValue, effect,
    effect_drop_guard, effect_future, effect_socket, effect_try_sync,
};
use effect_otel::native::TraceContextPropagator;
use effect_otel::{OtelContext, PropagatingTransport, Propagation};
use effect_server::native::http::Uri;
use effect_server::partition_demand::{
    PartitionDemand, frame_pool_demand, layout_envelope, prepared_cancellation_pool_demand,
    prepared_cleanup_pool_demand, prepared_panic_pool_demand, run_frames_demand,
};
use effect_tokio::{PreparedTokioClockError, TokioClock};
use std::alloc::Layout;
use std::collections::BTreeMap;
use std::convert::Infallible;
use std::future::Future;
use std::mem::align_of;
use std::num::NonZeroUsize;
use std::pin::Pin;
use std::str::FromStr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::task::{Context, Poll, Waker};
use std::time::Duration;

const TRANSPORT_REGION: RegionId = RegionId::named("mandrill.effect.transport");
const DEFAULT_MAX_RESPONSE_BYTES: usize = 1024 * 1024;
const OTLP_MAX_RESPONSE_BYTES: usize = 8 * 1024;
/// High-bit tag for internal OTLP export `op_id`s (fits in 62-bit SBCL fixnum, disjoint from user `op_id`s).
const OTLP_OP_ID_BASE: u64 = 1_u64 << 60;
const RESP_HEADER_SLOTS: usize = 32;
const RESP_HEADER_KEY_BYTES: usize = 128;
const RESP_HEADER_VAL_BYTES: usize = 1024;
const WS_CLOSE_DESC_BYTES: usize = 256;
const PANIC_MSG_BYTES: usize = 128;
const CLEANUP_ENTRIES: usize = 4;

/// Outbound HTTP client request parameters passed to `EffectTransportState::http_client_submit`.
pub struct HttpClientRequestSpec<'a> {
    pub method: &'a str,
    pub url: &'a str,
    pub headers: &'a [(&'a str, &'a str)],
    pub body: &'a [u8],
    pub timeout_ms: u32,
    pub max_response_bytes: usize,
}

/// Settlement payload supplied by CL custom `HttpTransport` handlers or loopback completion.
pub struct HttpSettleSpec<'a> {
    pub status_code: u16,
    pub headers: &'a [(&'a str, &'a str)],
    pub body: &'a [u8],
}

/// Outbound WebSocket connection parameters passed to `EffectTransportState::ws_client_connect`.
pub struct WsClientConnectSpec<'a> {
    pub uri: &'a str,
    pub subprotocols: &'a [&'a str],
    pub max_message_bytes: usize,
    pub receive_buffer_bytes: usize,
    pub close_timeout_ms: u64,
}

/// Received outbound WebSocket frame or close notification.
pub enum WsRecvOutcome {
    Text(String),
    Binary(Vec<u8>),
    Closed { status: Option<u16>, description: String },
}

// ===========================================================================
// Exact Regional Demand Helpers
// ===========================================================================

fn prepare_transport_region(
    alloc: &RegionAllocator<'static>,
    demand: PartitionDemand,
) -> BridgeResult<PreparedMemory<'static>> {
    let cloned = crate::memory::clone_region_alloc(alloc, "transport allocator clone refused")?;
    prepare_subregion_with_alloc(
        cloned,
        TRANSPORT_REGION,
        demand,
        MemoryPolicy::PreparedReuse,
        "transport regional memory plan refused",
    )
}

fn headers_demand(cap: HttpHeadersCapacity) -> Result<PartitionDemand, MemoryError> {
    let payload = HttpHeadersMemory::storage_bytes(cap)?;
    let per_table = cap
        .headers
        .checked_mul(2)
        .and_then(|n| n.checked_add(2))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let allocs = cap
        .tables
        .checked_mul(per_table)
        .and_then(|n| n.checked_add(1))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    exact_payload_demand(payload, allocs, align_of::<usize>())
}

fn prepare_cleanup<E: Send + 'static>(
    memory: &PreparedMemory<'static>,
    count: usize,
) -> Result<PreparedCleanupConfig<E>, MemoryError> {
    let pool = PreparedCleanupPool::<E>::prepare(memory, TRANSPORT_REGION, count, CLEANUP_ENTRIES)?;
    let frames = memory.frames(
        TRANSPORT_REGION,
        count,
        PreparedCleanupPool::<E>::frame_layout(),
    )?;
    Ok(PreparedCleanupConfig::new(pool, frames))
}

const fn map_prepared_clock_error(err: &PreparedTokioClockError) -> MandrillStatus {
    match err {
        PreparedTokioClockError::Memory(m) => map_memory_status(*m),
        PreparedTokioClockError::Clock(ClockError::Interrupted) => MandrillStatus::Cancelled,
        PreparedTokioClockError::Clock(ClockError::Overflow) => MandrillStatus::InvalidArg,
        PreparedTokioClockError::Clock(ClockError::Defect(_)) => MandrillStatus::InternalDefect,
    }
}

async fn timeout_with_prepared_clock<F: Future>(
    env: &MandrillRuntimeEnv,
    limit: Duration,
    future: F,
) -> Result<F::Output, MandrillStatus> {
    let sleep = env
        .prepared_clock
        .reserve_sleep(limit)
        .map_err(|e| map_prepared_clock_error(&e))?;
    match race_futures(future, sleep).await {
        Either::Left(val) => Ok(val),
        Either::Right(_) => Err(MandrillStatus::Timeout),
    }
}

fn run_with_prepared_timeout<F, T>(
    env: &Arc<MandrillRuntimeEnv>,
    limit: Duration,
    fut: F,
) -> Result<T, MandrillStatus>
where
    F: Future<Output = T> + Send + 'static,
    T: Send + 'static,
{
    env.block_on_timeout(limit, fut)
}

fn parse_http_url(url: &str) -> BridgeResult<Option<(String, String)>> {
    let uri = Uri::from_str(url).map_err(|_| (MandrillStatus::InvalidArg, "invalid HTTP URL"))?;
    let scheme = uri
        .scheme_str()
        .ok_or((MandrillStatus::InvalidArg, "HTTP URL missing scheme"))?;
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return Err((MandrillStatus::InvalidArg, "URL scheme must be http or https"));
    }
    let auth = uri
        .authority()
        .ok_or((MandrillStatus::InvalidArg, "HTTP URL missing host authority"))?;
    let is_loopback = scheme.eq_ignore_ascii_case("http")
        && (auth.host().eq_ignore_ascii_case("loopback")
            || (auth.host() == "127.0.0.1" && auth.port_u16().is_some_and(|p| p > 0)));
    if is_loopback {
        Ok(Some((
            uri.path().to_owned(),
            uri.query().unwrap_or("").to_owned(),
        )))
    } else {
        Ok(None)
    }
}

fn parse_ws_uri(uri_str: &str) -> BridgeResult<bool> {
    let uri =
        Uri::from_str(uri_str).map_err(|_| (MandrillStatus::InvalidArg, "invalid WebSocket URI"))?;
    let scheme = uri
        .scheme_str()
        .ok_or((MandrillStatus::InvalidArg, "WebSocket URI missing scheme"))?;
    if !scheme.eq_ignore_ascii_case("ws") && !scheme.eq_ignore_ascii_case("wss") {
        return Err((MandrillStatus::InvalidArg, "WebSocket URI scheme must be ws or wss"));
    }
    let auth = uri
        .authority()
        .ok_or((MandrillStatus::InvalidArg, "WebSocket URI missing host authority"))?;
    Ok(scheme.eq_ignore_ascii_case("ws")
        && (auth.host().eq_ignore_ascii_case("loopback")
            || (auth.host() == "127.0.0.1" && auth.port_u16().is_some_and(|p| p > 0))))
}

// ===========================================================================
// Real `effect::http::HttpTransport` + `effect_otel::PropagatingTransport`
// ===========================================================================

struct ResolvedHttpResponse {
    status_code: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

struct PendingHttpOp {
    method: String,
    url: String,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
    synth_req_id: u64,
    resolution: Deferred<ResolvedHttpResponse, MandrillStatus>,
}

struct CompletedHttpResponse {
    status_code: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

struct MandrillHttpBody {
    bytes: Vec<u8>,
    aborted: AtomicBool,
    verified_bytes: Arc<MetadataLock<Option<Vec<u8>>>>,
}

impl HttpBody for MandrillHttpBody {
    fn read(
        &self,
        cancellation: Cancellation,
        frames: &FramePool<'static>,
        mut destination: HttpBodyStorage,
    ) -> Result<TransportFuture<HttpBodyStorage, HttpBodyReadError>, MemoryError> {
        let outcome = if cancellation.is_requested() || self.aborted.load(Ordering::Acquire) {
            Err(HttpBodyReadError::Defect(LibraryDefect::ProviderClosed.into()))
        } else {
            match destination.append(&self.bytes) {
                Ok(()) => {
                    self.verified_bytes.with(|slot| *slot = Some(self.bytes.clone()));
                    Ok(destination)
                }
                Err(err) => Err(HttpBodyReadError::Memory(err)),
            }
        };
        TransportFuture::prepare(frames, move || core::future::ready(outcome))
    }

    fn abort(&self) -> Result<(), Defect> {
        self.aborted.store(true, Ordering::Release);
        Ok(())
    }
}

async fn close_mandrill_http_body(body: SharedFrameValue<MandrillHttpBody>) -> Result<(), Defect> {
    body.value().aborted.store(true, Ordering::Release);
    Ok(())
}

struct ScopedHttpTransport {
    env: Arc<MandrillRuntimeEnv>,
    op_id: u64,
    pending: Arc<MetadataLock<BTreeMap<u64, PendingHttpOp>>>,
    resolution: Deferred<ResolvedHttpResponse, MandrillStatus>,
    verified_bytes: Arc<MetadataLock<Option<Vec<u8>>>>,
}

fn http_method_name(method: &HttpMethod) -> String {
    match method {
        HttpMethod::Get => String::from("GET"),
        HttpMethod::Head => String::from("HEAD"),
        HttpMethod::Post => String::from("POST"),
        HttpMethod::Put => String::from("PUT"),
        HttpMethod::Delete => String::from("DELETE"),
        HttpMethod::Patch => String::from("PATCH"),
        HttpMethod::Options => String::from("OPTIONS"),
        HttpMethod::Extension(ext) => (*ext).to_owned(),
    }
}

async fn build_http_response<F, P>(
    exit: Exit<ResolvedHttpResponse, MandrillStatus>,
    body_frame: effect::memory::FrameReservation<'static, MandrillHttpBody>,
    close_future: PreparedTransportFuture<SharedFrameValue<MandrillHttpBody>, F, P, (), Defect>,
    verified: Arc<MetadataLock<Option<Vec<u8>>>>,
    response_storage: HttpResponseStorage,
) -> Result<HttpResponse, HttpTransportError>
where
    F: FnOnce(SharedFrameValue<MandrillHttpBody>) -> P + Send + 'static,
    P: Future<Output = Result<(), Defect>> + Send + 'static,
{
    match exit {
        Exit::Success(resolved) => {
            let body = body_frame.initialize_shared(MandrillHttpBody {
                bytes: resolved.body,
                aborted: AtomicBool::new(false),
                verified_bytes: verified,
            });
            let close_owner = body
                .try_clone()
                .map_err(|e| HttpTransportError::Defect(Defect::from(e)))?;
            let closing = close_future.bind(close_owner);
            let fields: Vec<(&str, &str)> = resolved
                .headers
                .iter()
                .map(|(k, v)| (k.as_str(), v.as_str()))
                .collect();
            HttpResponse::new(
                HttpStatus(resolved.status_code),
                fields,
                OwnedHttpBody::from_regional(body, closing),
                response_storage,
            )
            .await
        }
        Exit::Fail(st) => Err(HttpTransportError::Defect(Defect::new(format!(
            "http_transport_status:{}",
            st.as_i32()
        )))),
        Exit::Interrupted => Err(HttpTransportError::Defect(
            LibraryDefect::ProviderClosed.into(),
        )),
        Exit::Die(d) => Err(HttpTransportError::Defect(d)),
        Exit::FinalizationFailed(_) => Err(HttpTransportError::Defect(Defect::new(
            "http transport finalization failed",
        ))),
    }
}

impl HttpTransport for ScopedHttpTransport {
    fn send(
        &self,
        request: HttpRequest,
        cancellation: Cancellation,
        response_storage: HttpResponseStorage,
        frames: &FramePool<'static>,
    ) -> Result<TransportFuture<HttpResponse, HttpTransportError>, MemoryError> {
        let headers: Vec<(String, String)> = request
            .options
            .headers
            .iter()
            .map(|(k, v)| (k.to_owned(), v.to_owned()))
            .collect();
        let body_bytes = request
            .options
            .body
            .as_ref()
            .map_or_else(Vec::new, |b| b.as_ref().to_vec());
        self.pending.with(|m| {
            let _ = m.insert(
                self.op_id,
                PendingHttpOp {
                    method: http_method_name(&request.options.method),
                    url: (*request.url).to_owned(),
                    headers,
                    body: body_bytes,
                    synth_req_id: 0,
                    resolution: self.resolution.clone(),
                },
            );
        });
        let body_frame = frames.reserve::<MandrillHttpBody>()?;
        let close_future = PreparedTransportFuture::reserve(frames, close_mandrill_http_body)?;
        let env = Arc::clone(&self.env);
        let resolution = self.resolution.clone();
        let verified = Arc::clone(&self.verified_bytes);
        TransportFuture::prepare(frames, move || async move {
            let exit = env.await_deferred(&resolution, cancellation).await;
            build_http_response(exit, body_frame, close_future, verified, response_storage).await
        })
    }
}

#[derive(EffectEnvironment)]
#[effect_environment(cancellation = cancellation)]
struct HttpTransportEnv {
    cancellation: Cancellation,
    transport: PropagatingTransport<ScopedHttpTransport>,
}

impl HasHttpTransport for HttpTransportEnv {
    type Transport = PropagatingTransport<ScopedHttpTransport>;

    fn http_transport(&self) -> &Self::Transport {
        &self.transport
    }
}

type CapturedHttpMeta = MetadataLock<Option<(u16, Vec<(String, String)>)>>;

struct PreparedHttpBundle {
    memory: Memory<'static>,
    frames: RunFrames,
    program: Effect<effect::http::HttpBodyText, FetchFailure, HttpTransportEnv>,
    transport_env: Arc<HttpTransportEnv>,
    captured_meta: Arc<CapturedHttpMeta>,
    verified_bytes: Arc<MetadataLock<Option<Vec<u8>>>>,
}

struct HttpCaps {
    req_hdr: HttpHeadersCapacity,
    resp_hdr: HttpHeadersCapacity,
    req_mem: HttpRequestMemoryCapacity,
    body_mem: HttpBodyMemoryCapacity,
    resp_mem: HttpResponseMemoryCapacity,
    panic_cfg: PreparedPanicConfig,
    recipe_layout: Layout,
    work_layout: Layout,
}

fn compute_http_caps(spec: &HttpClientRequestSpec<'_>) -> BridgeResult<HttpCaps> {
    let max_body = if spec.max_response_bytes == 0 {
        DEFAULT_MAX_RESPONSE_BYTES
    } else {
        spec.max_response_bytes
    };
    let req_key = spec
        .headers
        .iter()
        .map(|(k, _)| k.len())
        .max()
        .unwrap_or(16)
        .max(32);
    let req_val = spec
        .headers
        .iter()
        .map(|(_, v)| v.len())
        .max()
        .unwrap_or(64)
        .max(256);
    let is_ext = !matches!(
        spec.method.to_ascii_uppercase().as_str(),
        "GET" | "HEAD" | "POST" | "PUT" | "DELETE" | "PATCH" | "OPTIONS"
    );
    let map_mem = |e| (map_memory_status(e), "HTTP transport layout computation refused");
    let recipe_layout = layout_envelope(&[
        HttpResponseStorage::diagnostic_frame_layout().map_err(map_mem)?,
        Propagation::control_frame_layout::<TraceContextPropagator>(),
        Layout::from_size_align(4096, BASE_ALIGNMENT)
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid recipe frame layout"))?,
    ])
    .map_err(map_mem)?;
    let work_layout = layout_envelope(&[
        run_frames_work_layout().map_err(map_mem)?,
        Layout::from_size_align(8192, BASE_ALIGNMENT)
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid work frame layout"))?,
    ])
    .map_err(map_mem)?;
    Ok(HttpCaps {
        req_hdr: HttpHeadersCapacity {
            tables: 2,
            headers: spec.headers.len().saturating_add(4),
            key_bytes: req_key,
            value_bytes: req_val,
        },
        resp_hdr: HttpHeadersCapacity {
            tables: 1,
            headers: RESP_HEADER_SLOTS,
            key_bytes: RESP_HEADER_KEY_BYTES,
            value_bytes: RESP_HEADER_VAL_BYTES,
        },
        req_mem: HttpRequestMemoryCapacity {
            urls: 1,
            url_bytes: spec.url.len().max(1),
            extension_methods: usize::from(is_ext),
            extension_method_bytes: if is_ext { spec.method.len().max(1) } else { 0 },
            bodies: usize::from(!spec.body.is_empty()),
            body_bytes: spec.body.len(),
        },
        body_mem: HttpBodyMemoryCapacity {
            retained_bodies: 1,
            body_bytes: max_body,
        },
        resp_mem: HttpResponseMemoryCapacity {
            responses: 1,
            concurrent_reads: NonZeroUsize::MIN,
            drain_listeners: 2,
            cancellation_listeners: 2,
        },
        panic_cfg: PreparedPanicConfig {
            slots: 12,
            bytes_per_message: Bytes::new(PANIC_MSG_BYTES),
            overflow: PanicMessageOverflow::Utf8Prefix,
        },
        recipe_layout,
        work_layout,
    })
}

fn compute_http_demand(caps: &HttpCaps) -> Result<PartitionDemand, MemoryError> {
    let scope_limits = PreparedScopeLimits {
        finalizers: 2,
        segments: 0,
    };
    let scope_d = scope_limits.pool_demand::<FetchFailure>(1)?;
    let req_allocs = 3_usize
        .saturating_add(caps.req_mem.urls)
        .saturating_add(caps.req_mem.extension_methods)
        .saturating_add(caps.req_mem.bodies);
    let resp_reads_bytes = PreparedProviderAdmission::storage_bytes(caps.resp_mem.drain_listeners)?;
    headers_demand(caps.req_hdr)?
        .checked_add(headers_demand(caps.resp_hdr)?)?
        .checked_add(exact_payload_demand(
            HttpRequestMemory::storage_bytes(caps.req_mem)?,
            req_allocs,
            align_of::<usize>(),
        )?)?
        .checked_add(exact_payload_demand(
            HttpBodyMemory::storage_bytes(caps.body_mem)?,
            2,
            align_of::<usize>(),
        )?)?
        .checked_add(exact_payload_demand(resp_reads_bytes, 6, align_of::<usize>())?)?
        .checked_add(prepared_cancellation_pool_demand(
            caps.resp_mem.responses,
            caps.resp_mem.cancellation_listeners,
        )?)?
        .checked_add(exact_payload_demand(
            PreparedUtf8DiagnosticPool::storage_bytes(2)?,
            6,
            align_of::<usize>(),
        )?)?
        .checked_add(prepared_panic_pool_demand(caps.panic_cfg)?)?
        .checked_add(prepared_cleanup_pool_demand::<FetchFailure>(16, CLEANUP_ENTRIES)?)?
        .checked_add(prepared_cleanup_pool_demand::<Infallible>(8, CLEANUP_ENTRIES)?)?
        .checked_add(frame_pool_demand(48, caps.recipe_layout)?)?
        .checked_add(frame_pool_demand(16, caps.recipe_layout)?)?
        .checked_add(run_frames_demand(
            48,
            caps.work_layout,
            24,
            caps.work_layout,
            8,
            8,
            0,
            0,
        )?)?
        .checked_add(exact_payload_demand(
            scope_d.storage_payload,
            8,
            BASE_ALIGNMENT,
        )?)
}

fn build_effect_http_method(
    req_mem: &HttpRequestMemory,
    method: &str,
) -> Result<HttpMethod, MemoryError> {
    match method.to_ascii_uppercase().as_str() {
        "GET" => Ok(HttpMethod::Get),
        "HEAD" => Ok(HttpMethod::Head),
        "POST" => Ok(HttpMethod::Post),
        "PUT" => Ok(HttpMethod::Put),
        "DELETE" => Ok(HttpMethod::Delete),
        "PATCH" => Ok(HttpMethod::Patch),
        "OPTIONS" => Ok(HttpMethod::Options),
        _ => req_mem.extension_method(method),
    }
}

struct StagedHttpRegion {
    prepared: PreparedMemory<'static>,
    recipes: FramePool<'static>,
    scope_cbs: FramePool<'static>,
    run_frames: RunFrames,
    cleanup: PreparedCleanupConfig<FetchFailure>,
    resp_failures: PreparedCleanupConfig<Infallible>,
    req_headers_mem: HttpHeadersMemory,
    responses: HttpResponseMemory,
    http_req: HttpRequest,
}

fn stage_http_region(
    alloc: &RegionAllocator<'static>,
    spec: &HttpClientRequestSpec<'_>,
) -> BridgeResult<StagedHttpRegion> {
    let caps = compute_http_caps(spec)?;
    let map_mem = |e| (map_memory_status(e), "HTTP regional storage preparation refused");
    let prepared = prepare_transport_region(alloc, compute_http_demand(&caps).map_err(map_mem)?)?;
    let recipes = prepared
        .frames(TRANSPORT_REGION, 48, caps.recipe_layout)
        .map_err(map_mem)?;
    let scope_cbs = prepared
        .frames(TRANSPORT_REGION, 16, caps.recipe_layout)
        .map_err(map_mem)?;
    let run_frames = RunFrames::new(
        prepared
            .frames(TRANSPORT_REGION, 48, caps.work_layout)
            .map_err(map_mem)?,
        prepared
            .frames(TRANSPORT_REGION, 24, caps.work_layout)
            .map_err(map_mem)?,
    )
    .and_then(|rf| rf.with_cancellation(&prepared, TRANSPORT_REGION, 8, 8))
    .map_err(map_mem)?;
    let cleanup = prepare_cleanup::<FetchFailure>(&prepared, 16).map_err(map_mem)?;
    let resp_failures = prepare_cleanup::<Infallible>(&prepared, 8).map_err(map_mem)?;
    let req_headers_mem =
        HttpHeadersMemory::prepare(&prepared, TRANSPORT_REGION, caps.req_hdr).map_err(map_mem)?;
    let resp_headers_mem =
        HttpHeadersMemory::prepare(&prepared, TRANSPORT_REGION, caps.resp_hdr).map_err(map_mem)?;
    let panics =
        PreparedPanicPool::prepare(&prepared, TRANSPORT_REGION, caps.panic_cfg).map_err(map_mem)?;
    let utf8 = PreparedUtf8DiagnosticPool::prepare(&prepared, TRANSPORT_REGION, 2)
        .map_err(map_mem)?;
    let bodies =
        HttpBodyMemory::prepare(&prepared, TRANSPORT_REGION, caps.body_mem).map_err(map_mem)?;
    let responses = HttpResponseMemory::prepare(
        &prepared,
        TRANSPORT_REGION,
        caps.resp_mem,
        &resp_headers_mem,
        &panics,
        &utf8,
        &bodies,
    )
    .map_err(map_mem)?;
    let req_mem =
        HttpRequestMemory::prepare(&prepared, TRANSPORT_REGION, caps.req_mem).map_err(map_mem)?;
    let http_req = stage_http_request(&req_headers_mem, &req_mem, spec).map_err(map_mem)?;
    Ok(StagedHttpRegion {
        prepared,
        recipes,
        scope_cbs,
        run_frames,
        cleanup,
        resp_failures,
        req_headers_mem,
        responses,
        http_req,
    })
}

fn prepare_http_bundle(
    alloc: &RegionAllocator<'static>,
    env: &Arc<MandrillRuntimeEnv>,
    pending: &Arc<MetadataLock<BTreeMap<u64, PendingHttpOp>>>,
    op_id: u64,
    op_cancel: Cancellation,
    spec: &HttpClientRequestSpec<'_>,
) -> BridgeResult<PreparedHttpBundle> {
    let map_mem = |e| (map_memory_status(e), "HTTP regional storage preparation refused");
    let staged = stage_http_region(alloc, spec)?;
    let scopes = effect::effect_scope! {
        prepare_pool;
        memory: staged.prepared,
        metadata: TRANSPORT_REGION,
        scopes: 1,
        limits: PreparedScopeLimits { finalizers: 2, segments: 0 },
        callbacks: staged.scope_cbs,
        cleanup: staged.cleanup.try_clone().map_err(map_mem)?,
    }
    .map_err(map_mem)?;
    let execution = effect::effect_scope! {
        prepare_execution;
        scopes: &scopes,
        frames: &staged.run_frames,
    }
    .map_err(map_mem)?;
    let storage = effect! {
        construction;
        pool: &staged.recipes,
        on_capacity: FetchFailure::Memory,
    }
    .map_err(map_mem)?;
    let propagation =
        Propagation::new(&staged.recipes, TraceContextPropagator::new()).map_err(map_mem)?;
    let verified_bytes = Arc::new(MetadataLock::new(None));
    let raw_transport = Arc::new(ScopedHttpTransport {
        env: Arc::clone(env),
        op_id,
        pending: Arc::clone(pending),
        resolution: Deferred::<ResolvedHttpResponse, MandrillStatus>::new(),
        verified_bytes: Arc::clone(&verified_bytes),
    });
    let decorated = PropagatingTransport::new(raw_transport, propagation, &staged.req_headers_mem)
        .map_err(map_mem)?;
    let sealed = staged.prepared.seal();
    let captured_meta = Arc::new(MetadataLock::new(None));
    let meta_writer = Arc::clone(&captured_meta);
    let body_storage = storage.try_clone().map_err(map_mem)?;
    let program = with_response(
        &storage,
        &HttpResponseContext {
            cleanup: &staged.cleanup,
            response_failures: &staged.resp_failures,
            response_memory: &staged.responses,
        },
        &execution,
        staged.http_req,
        |_| true,
        core::convert::identity,
        move |resp_res: ResourceValue<HttpResponse>| {
            let _ = resp_res.with(|r| {
                let hdrs = r
                    .headers()
                    .iter()
                    .map(|(k, v)| (k.to_owned(), v.to_owned()))
                    .collect();
                meta_writer.with(|slot| *slot = Some((r.status().0, hdrs)));
            });
            http_text(&body_storage, resp_res, core::convert::identity)
        },
    );
    Ok(PreparedHttpBundle {
        memory: sealed,
        frames: staged.run_frames,
        program,
        transport_env: Arc::new(HttpTransportEnv {
            cancellation: op_cancel,
            transport: decorated,
        }),
        captured_meta,
        verified_bytes,
    })
}

fn stage_http_request(
    headers_mem: &HttpHeadersMemory,
    req_mem: &HttpRequestMemory,
    spec: &HttpClientRequestSpec<'_>,
) -> Result<HttpRequest, MemoryError> {
    let headers = if spec.headers.is_empty() {
        HttpHeaders::new()
    } else {
        let mut builder = headers_mem.builder()?;
        for &(k, v) in spec.headers {
            builder.insert(k, v)?;
        }
        builder.finish()?
    };
    let method = build_effect_http_method(req_mem, spec.method)?;
    let body = (!spec.body.is_empty()).then_some(spec.body);
    req_mem.request(spec.url, method, headers, body)
}

fn map_fetch_exit(
    exit: Exit<effect::http::HttpBodyText, FetchFailure>,
    captured_meta: &CapturedHttpMeta,
    verified_bytes: &MetadataLock<Option<Vec<u8>>>,
) -> Result<CompletedHttpResponse, MandrillStatus> {
    let meta = captured_meta.with(Option::take);
    match exit {
        Exit::Success(text) => {
            let (status_code, headers) = meta.unwrap_or((200, Vec::new()));
            let body = text
                .as_str()
                .map_err(map_memory_status)?
                .as_bytes()
                .to_vec();
            drop(text);
            Ok(CompletedHttpResponse {
                status_code,
                headers,
                body,
            })
        }
        Exit::Fail(FetchFailure::Decode(defect))
            if defect.kind() == DefectKind::Library(LibraryDefect::InvalidUtf8) =>
        {
            if let Some(bytes) = verified_bytes.with(Option::take) {
                let (status_code, headers) = meta.unwrap_or((200, Vec::new()));
                return Ok(CompletedHttpResponse {
                    status_code,
                    headers,
                    body: bytes,
                });
            }
            Err(MandrillStatus::ProtocolError)
        }
        Exit::Fail(FetchFailure::Memory(m)) => Err(map_memory_status(m)),
        Exit::Fail(FetchFailure::Http(_) | FetchFailure::Decode(_)) => {
            Err(MandrillStatus::ProtocolError)
        }
        Exit::Fail(FetchFailure::Transport(d)) => Err(parse_transport_defect_status(&d)),
        Exit::Interrupted => Err(MandrillStatus::Cancelled),
        Exit::Die(d) => Err(map_defect_status(&d)),
        Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
    }
}

fn parse_transport_defect_status(defect: &Defect) -> MandrillStatus {
    if let Some(rest) = defect.message().strip_prefix("http_transport_status:")
        && let Ok(code) = rest.parse::<i32>()
    {
        return match code {
            1 => MandrillStatus::InvalidArg,
            2 => MandrillStatus::InvalidConfig,
            3 => MandrillStatus::MemoryUnderbudget,
            4 => MandrillStatus::NoSlot,
            5 => MandrillStatus::Closed,
            6 => MandrillStatus::Timeout,
            7 => MandrillStatus::Cancelled,
            8 => MandrillStatus::NotFound,
            9 => MandrillStatus::Conflict,
            10 => MandrillStatus::Unauthorized,
            11 => MandrillStatus::Forbidden,
            13 => MandrillStatus::IoError,
            14 => MandrillStatus::ProtocolError,
            _ => MandrillStatus::InternalDefect,
        };
    }
    map_defect_status(defect)
}

// ===========================================================================
// Real `effect::websocket::WebSocketTransport` + `effect_socket!`
// ===========================================================================

enum InboundWsFrame {
    Data {
        kind: WebSocketFragmentKind,
        bytes: Vec<u8>,
        end: bool,
    },
    Close {
        status: Option<u16>,
        reason: String,
    },
}

struct MandrillClientSocket {
    env: Arc<MandrillRuntimeEnv>,
    inbound: AsyncQueue<InboundWsFrame>,
    loopback_echo: bool,
    subprotocol: Option<String>,
    aborted: AtomicBool,
}

impl WebSocket for MandrillClientSocket {
    fn send(
        &self,
        message: WebSocketMessage,
        cancellation: Cancellation,
        frames: &FramePool<'static>,
    ) -> Result<TransportFuture<()>, MemoryError> {
        let outcome = if cancellation.is_requested() || self.aborted.load(Ordering::Acquire) {
            Err(Defect::from(LibraryDefect::ProviderClosed))
        } else if self.loopback_echo {
            let frame = match &message {
                WebSocketMessage::Text(t) => InboundWsFrame::Data {
                    kind: WebSocketFragmentKind::Text,
                    bytes: t.as_bytes().to_vec(),
                    end: true,
                },
                WebSocketMessage::Binary(b) => InboundWsFrame::Data {
                    kind: WebSocketFragmentKind::Binary,
                    bytes: b.as_ref().to_vec(),
                    end: true,
                },
            };
            self.env
                .try_offer_queue_now(&self.inbound, frame)
                .map_err(|_| Defect::new("ws loopback echo queue full or closed"))
        } else {
            Ok(())
        };
        drop(message);
        TransportFuture::prepare(frames, move || core::future::ready(outcome))
    }

    fn receive(
        &self,
        _buffer: NonZeroUsize,
        cancellation: Cancellation,
        frames: &FramePool<'static>,
        description: WebSocketTextStorage,
    ) -> Result<TransportFuture<WebSocketFrame, WebSocketTransportError>, MemoryError> {
        let env = Arc::clone(&self.env);
        let inbound = self.inbound.clone();
        TransportFuture::prepare(frames, move || async move {
            match env.take_queue(&inbound, cancellation).await {
                Exit::Success(InboundWsFrame::Data { kind, bytes, end }) => {
                    Ok(WebSocketFrame::Data {
                        kind,
                        bytes: bytes.into(),
                        end,
                    })
                }
                Exit::Success(InboundWsFrame::Close { status, reason }) => {
                    let desc = if reason.is_empty() {
                        None
                    } else {
                        Some(
                            description
                                .finish(&reason)
                                .map_err(WebSocketTransportError::Memory)?,
                        )
                    };
                    Ok(WebSocketFrame::Close(WebSocketCloseInfo {
                        status,
                        description: desc,
                    }))
                }
                Exit::Fail(QueueError::Shutdown) => Ok(WebSocketFrame::Close(WebSocketCloseInfo {
                    status: Some(1000),
                    description: None,
                })),
                Exit::Interrupted => Err(WebSocketTransportError::Defect(
                    LibraryDefect::ProviderClosed.into(),
                )),
                Exit::Die(d) => Err(WebSocketTransportError::Defect(d)),
                Exit::FinalizationFailed(_) => Err(WebSocketTransportError::Defect(Defect::new(
                    "ws receive finalization failed",
                ))),
            }
        })
    }

    fn close(
        &self,
        _cancellation: Cancellation,
        frames: &FramePool<'static>,
    ) -> Result<TransportFuture<()>, MemoryError> {
        self.aborted.store(true, Ordering::Release);
        TransportFuture::prepare(frames, || core::future::ready(Ok(())))
    }

    fn abort(&self) -> Result<(), Defect> {
        self.aborted.store(true, Ordering::Release);
        self.env
            .shutdown_queue_now(&self.inbound, QueueShutdown::Discard);
        Ok(())
    }

    fn subprotocol(&self) -> Option<&str> {
        self.subprotocol.as_deref()
    }
}

async fn dispose_ws_client_socket(socket: Arc<MandrillClientSocket>) -> Result<(), Defect> {
    socket.aborted.store(true, Ordering::Release);
    socket
        .env
        .shutdown_queue_now(&socket.inbound, QueueShutdown::Discard);
    Ok(())
}

struct MandrillWsTransport {
    env: Arc<MandrillRuntimeEnv>,
    inbound: AsyncQueue<InboundWsFrame>,
    loopback_echo: bool,
}

impl WebSocketTransport for MandrillWsTransport {
    fn connect(
        &self,
        options: WebSocketConnectOptions,
        cancellation: Cancellation,
        frames: &FramePool<'static>,
    ) -> Result<TransportFuture<OwnedWebSocket>, MemoryError> {
        let disposing = PreparedTransportFuture::reserve(frames, dispose_ws_client_socket)?;
        let negotiated = options.subprotocols.iter().next().map(str::to_owned);
        let socket = Arc::new(MandrillClientSocket {
            env: Arc::clone(&self.env),
            inbound: self.inbound.clone(),
            loopback_echo: self.loopback_echo,
            subprotocol: negotiated,
            aborted: AtomicBool::new(false),
        });
        let outcome = if cancellation.is_requested() {
            Err(Defect::from(LibraryDefect::ProviderClosed))
        } else {
            let dispose_ref = Arc::clone(&socket);
            Ok(OwnedWebSocket::new(socket, disposing.bind(dispose_ref)))
        };
        TransportFuture::prepare(frames, move || core::future::ready(outcome))
    }
}

#[derive(EffectEnvironment)]
#[effect_environment(
    cancellation = cancellation,
    clock(provider = TokioClock, get = clock),
)]
struct WsTransportEnv {
    cancellation: Cancellation,
    clock: TokioClock,
    transport: MandrillWsTransport,
}

impl HasWebSocketTransport for WsTransportEnv {
    type Transport = MandrillWsTransport;

    fn websocket_transport(&self) -> &Self::Transport {
        &self.transport
    }
}

struct ManagedWsClient {
    connection: WebSocketConnection,
    run_frames: RunFrames,
    inbound: AsyncQueue<InboundWsFrame>,
    pending_recv: Option<WsRecvOutcome>,
    release_signal: Cancellation,
    done: Deferred<(), ()>,
    env: Arc<MandrillRuntimeEnv>,
    memory: Memory<'static>,
}

impl ManagedWsClient {
    fn teardown(self) {
        self.env
            .shutdown_queue_now(&self.inbound, QueueShutdown::Discard);
        let _ = self.release_signal.request();
        let env = Arc::clone(&self.env);
        let done = self.done;
        drop(self.connection);
        drop(self.run_frames);
        if let Ok(cancel) = Cancellation::try_new() {
            let env_wait = Arc::clone(&env);
            let _ = run_with_prepared_timeout(&env, Duration::from_secs(5), async move {
                let _ = env_wait.await_deferred(&done, cancel).await;
            });
        }
        self.memory.close();
        drop(self.memory);
    }
}

fn compute_ws_demand(
    meta_cap: WebSocketMetadataCapacity,
    ws_cap: WebSocketMemoryCapacity,
    recipe_layout: Layout,
    work_layout: Layout,
) -> Result<PartitionDemand, MemoryError> {
    let scope_limits = PreparedScopeLimits {
        finalizers: 2,
        segments: 0,
    };
    let scope_d = scope_limits.pool_demand::<WebSocketError>(1)?;
    let meta_allocs = 3_usize
        .saturating_add(meta_cap.uris)
        .saturating_add(
            meta_cap
                .protocol_sets
                .saturating_mul(meta_cap.protocols_per_set.saturating_add(1)),
        )
        .saturating_add(meta_cap.close_descriptions);
    let ws_allocs = 3_usize
        .saturating_add(ws_cap.connections.saturating_mul(16))
        .saturating_add(ws_cap.retained_messages);
    exact_payload_demand(
        WebSocketMetadataMemory::storage_bytes(meta_cap)?,
        meta_allocs,
        align_of::<usize>(),
    )?
    .checked_add(exact_payload_demand(
        WebSocketMemory::storage_bytes(ws_cap)?,
        ws_allocs,
        BASE_ALIGNMENT,
    )?)?
    .checked_add(prepared_cleanup_pool_demand::<WebSocketError>(16, CLEANUP_ENTRIES)?)?
    .checked_add(frame_pool_demand(64, recipe_layout)?)?
    .checked_add(frame_pool_demand(16, recipe_layout)?)?
    .checked_add(run_frames_demand(
        64,
        work_layout,
        32,
        work_layout,
        8,
        8,
        0,
        0,
    )?)?
    .checked_add(exact_payload_demand(
        scope_d.storage_payload,
        8,
        BASE_ALIGNMENT,
    )?)
}

const fn map_ws_error(err: &WebSocketError) -> (MandrillStatus, &'static str) {
    match err {
        WebSocketError::Memory(m) => (map_memory_status(*m), "WebSocket regional memory refused"),
        WebSocketError::Closed => (MandrillStatus::Closed, "WebSocket connection closed"),
        WebSocketError::InvalidProtocol(_) => {
            (MandrillStatus::ProtocolError, "WebSocket subprotocol negotiation failed")
        }
        WebSocketError::MessageTooLarge { .. } => {
            (MandrillStatus::MemoryUnderbudget, "WebSocket message exceeds max_message_bytes")
        }
        WebSocketError::InvalidMessage(msg) => {
            if matches!(msg, InvalidWebSocketMessage::InvalidUtf8) {
                (MandrillStatus::ProtocolError, "WebSocket invalid UTF-8 text message")
            } else {
                (MandrillStatus::ProtocolError, "WebSocket invalid message framing")
            }
        }
        WebSocketError::Transport { .. } => (MandrillStatus::IoError, "WebSocket transport failure"),
        WebSocketError::CloseTimeout => (MandrillStatus::Timeout, "WebSocket close timed out"),
    }
}

// ===========================================================================
// `EffectTransportState`
// ===========================================================================

/// Runtime-owned HTTP (`PropagatingTransport` + `HttpTransport`) and outbound
/// WebSocket (`WebSocketTransport` + `effect_socket!`) client state.
pub struct EffectTransportState {
    env: Arc<MandrillRuntimeEnv>,
    transport_alloc: RegionAllocator<'static>,
    otel_alloc: Option<RegionAllocator<'static>>,
    next_id: AtomicU64,
    next_otlp_op_id: AtomicU64,
    pending_http: Arc<MetadataLock<BTreeMap<u64, PendingHttpOp>>>,
    completed_http: Arc<MetadataLock<BTreeMap<u64, CompletedHttpResponse>>>,
    ws_clients: MetadataLock<BTreeMap<u64, ManagedWsClient>>,
}

impl EffectTransportState {
    /// Construct outbound HTTP and WebSocket client state budgeted strictly inside
    /// `transport_alloc` (`REGION_SERVER`/`REGION_EVENT_RING`) and `otel_alloc` (`REGION_OTEL`/`REGION_TRACING`).
    #[must_use]
    pub fn new(
        env: Arc<MandrillRuntimeEnv>,
        transport_alloc: RegionAllocator<'static>,
        otel_alloc: Option<RegionAllocator<'static>>,
    ) -> Self {
        Self {
            env,
            transport_alloc,
            otel_alloc,
            next_id: AtomicU64::new(1),
            next_otlp_op_id: AtomicU64::new(1),
            pending_http: Arc::new(MetadataLock::new(BTreeMap::new())),
            completed_http: Arc::new(MetadataLock::new(BTreeMap::new())),
            ws_clients: MetadataLock::new(BTreeMap::new()),
        }
    }

    fn alloc_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    /// Deterministically settle/cancel pending HTTP ops and close all outbound WS clients.
    pub fn shutdown(&self) {
        let pending = self
            .pending_http
            .with(|m| core::mem::take(m).into_values().collect::<Vec<_>>());
        for op in pending {
            let _ = self
                .env
                .complete_deferred_now(&op.resolution, Exit::Fail(MandrillStatus::Closed));
        }
        self.completed_http.with(BTreeMap::clear);
        let clients = self
            .ws_clients
            .with(|m| core::mem::take(m).into_values().collect::<Vec<_>>());
        for client in clients {
            client.teardown();
        }
    }

    // -----------------------------------------------------------------------
    // HTTP Client (`HttpTransport` + `PropagatingTransport`)
    // -----------------------------------------------------------------------

    /// Submit an outbound HTTP request executed through `effect::http::with_response`
    /// and `effect_otel::PropagatingTransport`.
    pub fn http_client_submit(
        &self,
        rt: &MandrillRuntimeInner,
        op_id: u64,
        spec: &HttpClientRequestSpec<'_>,
    ) -> BridgeResult<()> {
        if op_id == 0 || spec.method.trim().is_empty() {
            return Err((
                MandrillStatus::InvalidArg,
                "http_client_submit requires non-zero op_id and method",
            ));
        }
        let loopback_target = parse_http_url(spec.url)?;
        let op_cancel = rt.env.register_op_cancellation(op_id)?;
        let bundle = match prepare_http_bundle(
            &self.transport_alloc,
            &rt.env,
            &self.pending_http,
            op_id,
            op_cancel,
            spec,
        ) {
            Ok(b) => b,
            Err(err) => {
                rt.env.unregister_op_cancellation(op_id);
                return Err(err);
            }
        };
        let (trace_hi, trace_lo, span_id) = rt.env.current_trace_ids();
        let mut fut = Box::pin(effect! {
            run_cancellable_with_frames;
            program: bundle.program,
            environment: bundle.transport_env,
            frames: bundle.frames,
        });
        if let Poll::Ready(exit) = poll_once_with_otel(fut.as_mut(), trace_hi, trace_lo, span_id) {
            drop(fut);
            bundle.memory.close();
            drop(bundle.memory);
            rt.env.unregister_op_cancellation(op_id);
            let ev = self.finalize_http_exit(
                op_id,
                trace_hi,
                trace_lo,
                map_fetch_exit(exit, &bundle.captured_meta, &bundle.verified_bytes),
            );
            let env_push = Arc::clone(&rt.env);
            return rt
                .env
                .spawn_tracked_async_op(op_id, "http_client", "complete", 0, async move {
                    let _ = env_push.event_ring.push_async(ev).await;
                });
        }
        if let Some((path, query)) = loopback_target
            && let Err(err) = self.inject_loopback_request(rt, op_id, &path, &query)
        {
            self.fail_pending_internal(op_id, err.0);
            drop(fut);
            bundle.memory.close();
            drop(bundle.memory);
            rt.env.unregister_op_cancellation(op_id);
            return Err(err);
        }
        let ctx = HttpAwaitContext {
            env: Arc::clone(&rt.env),
            pending: Arc::clone(&self.pending_http),
            completed: Arc::clone(&self.completed_http),
            next_id: self.alloc_id(),
            op_id,
            timeout_ms: spec.timeout_ms,
            trace_hi,
            trace_lo,
            captured_meta: bundle.captured_meta,
            verified_bytes: bundle.verified_bytes,
            memory: bundle.memory,
        };
        rt.env.spawn_tracked_async_op(
            op_id,
            "http_client",
            "http_transport",
            0,
            drive_http_future(fut, ctx),
        )
    }

    /// Synchronously deliver one OTLP/HTTP JSON batch from `PreparedExport`'s sender callback
    /// through real `effect::http::with_response` + `effect_otel::PropagatingTransport` carved
    /// strictly inside `otel_alloc` (`REGION_OTEL`/`REGION_TRACING`), emitting
    /// `MandrillEventKind::OtelExportRequest` (`25`) for host settlement via
    /// `http_transport_pending_inspect` + `http_transport_settle_pending`.
    pub fn dispatch_otlp_batch(
        &self,
        signal_code: u64,
        url: &str,
        payload: &[u8],
        timeout: Duration,
    ) -> Result<u16, MandrillStatus> {
        if self.env.is_shutdown_requested() {
            return Err(MandrillStatus::Closed);
        }
        let otel_alloc = self
            .otel_alloc
            .as_ref()
            .ok_or(MandrillStatus::SubsystemDisabled)?;
        let op_id = OTLP_OP_ID_BASE | self.next_otlp_op_id.fetch_add(1, Ordering::Relaxed);
        let op_cancel = self
            .env
            .register_op_cancellation(op_id)
            .map_err(|(st, _)| st)?;
        let timeout_ms = u32::try_from(timeout.as_millis()).unwrap_or(5_000).max(1);
        let headers = [("content-type", "application/json")];
        let spec = HttpClientRequestSpec {
            method: "POST",
            url,
            headers: &headers,
            body: payload,
            timeout_ms,
            max_response_bytes: OTLP_MAX_RESPONSE_BYTES,
        };
        let bundle = match prepare_http_bundle(
            otel_alloc,
            &self.env,
            &self.pending_http,
            op_id,
            op_cancel,
            &spec,
        ) {
            Ok(b) => b,
            Err((st, _)) => {
                self.env.unregister_op_cancellation(op_id);
                return Err(st);
            }
        };
        let (trace_hi, trace_lo, span_id) = self.env.current_trace_ids();
        let mut fut = Box::pin(effect! {
            run_cancellable_with_frames;
            program: bundle.program,
            environment: bundle.transport_env,
            frames: bundle.frames,
        });
        if let Poll::Ready(exit) = poll_once_with_otel(fut.as_mut(), trace_hi, trace_lo, span_id) {
            drop(fut);
            let _ = self.pending_http.with(|m| m.remove(&op_id));
            bundle.memory.close();
            drop(bundle.memory);
            self.env.unregister_op_cancellation(op_id);
            return map_fetch_exit(exit, &bundle.captured_meta, &bundle.verified_bytes)
                .map(|r| r.status_code);
        }
        self.env.event_ring.begin_inflight_with_trace(InFlightMeta {
            op_id,
            subsystem: "otel",
            label: "otlp_export",
            resource_id: signal_code,
            trace_id_hi: trace_hi,
            trace_id_lo: trace_lo,
            span_id,
        });
        let ev = MandrillEvent {
            kind: MandrillEventKind::OtelExportRequest as u32,
            status: MandrillStatus::Ok.as_i32(),
            op_id,
            resource_id: signal_code,
            aux_id: u64::try_from(payload.len()).unwrap_or(u64::MAX),
            trace_id_hi: trace_hi,
            trace_id_lo: trace_lo,
            ..MandrillEvent::empty()
        };
        self.await_otlp_batch(OtlpAwaitArgs {
            op_id,
            ev,
            timeout,
            fut,
            captured_meta: bundle.captured_meta,
            verified_bytes: bundle.verified_bytes,
            memory: bundle.memory,
        })
    }

    fn await_otlp_batch(&self, args: OtlpAwaitArgs) -> Result<u16, MandrillStatus> {
        type OtlpCleanup = (
            Arc<MandrillRuntimeEnv>,
            Arc<MetadataLock<BTreeMap<u64, PendingHttpOp>>>,
            u64,
            Memory<'static>,
        );
        let OtlpAwaitArgs {
            op_id,
            ev,
            timeout,
            fut,
            captured_meta,
            verified_bytes,
            memory,
        } = args;
        let env = Arc::clone(&self.env);
        let pending = Arc::clone(&self.pending_http);
        let cleanup_fn: fn(OtlpCleanup) = |(env_c, pending_c, id, mem)| {
            if let Some(op) = pending_c.with(|m| m.remove(&id)) {
                let _ = env_c
                    .complete_deferred_now(&op.resolution, Exit::Fail(MandrillStatus::Cancelled));
            }
            mem.close();
            drop(mem);
            env_c.event_ring.end_inflight(id);
            env_c.unregister_op_cancellation(id);
        };
        let outer_limit = timeout.saturating_add(Duration::from_millis(150));
        run_with_prepared_timeout(&self.env, outer_limit, async move {
            let _cleanup = effect_drop_guard! {
                value: (Arc::clone(&env), Arc::clone(&pending), op_id, memory),
                cleanup: cleanup_fn,
            };
            let fut = fut;
            if let Err(st) = env.event_ring.push_async(ev).await {
                drop(fut);
                return Err(st);
            }
            match timeout_with_prepared_clock(&env, timeout, fut).await {
                Ok(exit) => {
                    map_fetch_exit(exit, &captured_meta, &verified_bytes).map(|r| r.status_code)
                }
                Err(st) => {
                    if let Some(op) = pending.with(|m| m.remove(&op_id)) {
                        let _ = env.complete_deferred_now(&op.resolution, Exit::Fail(st));
                    }
                    Err(st)
                }
            }
        })
        .and_then(core::convert::identity)
    }

    fn inject_loopback_request(
        &self,
        rt: &MandrillRuntimeInner,
        op_id: u64,
        path: &str,
        query: &str,
    ) -> BridgeResult<()> {
        let snapshot = self.pending_http.with(|m| {
            m.get(&op_id)
                .map(|p| (p.method.clone(), p.headers.clone(), p.body.clone()))
        });
        let Some((method, headers, body)) = snapshot else {
            return Err((MandrillStatus::NotFound, "pending loopback HTTP op missing"));
        };
        let borrowed: Vec<(&str, &str)> = headers
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_str()))
            .collect();
        let req_id = rt.server.inject_synthetic_request(
            rt,
            &SyntheticHttpRequest {
                method: &method,
                path,
                query,
                headers: &borrowed,
                body: &body,
            },
        )?;
        self.pending_http.with(|m| {
            if let Some(op) = m.get_mut(&op_id) {
                op.synth_req_id = req_id;
            }
        });
        Ok(())
    }

    fn fail_pending_internal(&self, op_id: u64, status: MandrillStatus) {
        if let Some(op) = self.pending_http.with(|m| m.remove(&op_id)) {
            let _ = self
                .env
                .complete_deferred_now(&op.resolution, Exit::Fail(status));
        }
    }

    fn finalize_http_exit(
        &self,
        op_id: u64,
        trace_hi: u64,
        trace_lo: u64,
        result: Result<CompletedHttpResponse, MandrillStatus>,
    ) -> MandrillEvent {
        match result {
            Ok(resp) => {
                let status_code = resp.status_code;
                let handle_id = self.alloc_id();
                self.completed_http.with(|m| {
                    let _ = m.insert(handle_id, resp);
                });
                MandrillEvent {
                    kind: MandrillEventKind::HttpClientComplete as u32,
                    status: MandrillStatus::Ok.as_i32(),
                    op_id,
                    resource_id: handle_id,
                    aux_id: u64::from(status_code),
                    trace_id_hi: trace_hi,
                    trace_id_lo: trace_lo,
                    ..MandrillEvent::empty()
                }
            }
            Err(st) => MandrillEvent {
                kind: MandrillEventKind::HttpClientComplete as u32,
                status: st.as_i32(),
                op_id,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                ..MandrillEvent::empty()
            },
        }
    }

    /// Non-destructive two-phase read of a completed HTTP client response (`handle_id` stays
    /// alive until `http_client_release`).
    pub fn http_client_take_response(
        &self,
        handle_id: u64,
    ) -> BridgeResult<(u16, String, Vec<u8>)> {
        self.completed_http.with(|m| {
            let resp = m
                .get(&handle_id)
                .ok_or((MandrillStatus::NotFound, "HTTP client response handle not found"))?;
            Ok((
                resp.status_code,
                format_headers_text(&resp.headers),
                resp.body.clone(),
            ))
        })
    }

    /// Release a completed HTTP client response handle.
    pub fn http_client_release(&self, handle_id: u64) -> BridgeResult<()> {
        let existed = self.completed_http.with(|m| m.remove(&handle_id).is_some());
        if existed {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "HTTP client response handle not found"))
        }
    }

    /// Binary-pack the captured outgoing propagated HTTP request for `op_id`:
    /// `[u32 method_len][method][u32 url_len][url][packed_headers][u32 body_len][body][u64 synth_req_id]`.
    pub fn http_transport_pending_inspect(&self, op_id: u64) -> BridgeResult<Vec<u8>> {
        self.pending_http.with(|m| {
            let op = m
                .get(&op_id)
                .ok_or((MandrillStatus::NotFound, "pending HTTP transport op not found"))?;
            let packed_hdrs = pack_headers_binary(&op.headers)
                .map_err(|st| (st, "pending HTTP header packing failed"))?;
            let mlen = u32::try_from(op.method.len())
                .map_err(|_| (MandrillStatus::MemoryUnderbudget, "method len overflow"))?;
            let ulen = u32::try_from(op.url.len())
                .map_err(|_| (MandrillStatus::MemoryUnderbudget, "url len overflow"))?;
            let blen = u32::try_from(op.body.len())
                .map_err(|_| (MandrillStatus::MemoryUnderbudget, "body len overflow"))?;
            let mut out = Vec::with_capacity(
                20 + op.method.len() + op.url.len() + packed_hdrs.len() + op.body.len(),
            );
            out.extend_from_slice(&mlen.to_le_bytes());
            out.extend_from_slice(op.method.as_bytes());
            out.extend_from_slice(&ulen.to_le_bytes());
            out.extend_from_slice(op.url.as_bytes());
            out.extend_from_slice(&packed_hdrs);
            out.extend_from_slice(&blen.to_le_bytes());
            out.extend_from_slice(&op.body);
            out.extend_from_slice(&op.synth_req_id.to_le_bytes());
            Ok(out)
        })
    }

    /// Settle a pending CL-handled `HttpTransport` operation with an HTTP response.
    pub fn http_transport_settle_pending(
        &self,
        op_id: u64,
        spec: &HttpSettleSpec<'_>,
    ) -> BridgeResult<()> {
        if spec.status_code < 100 || spec.status_code > 599 {
            return Err((MandrillStatus::InvalidArg, "invalid HTTP response status code"));
        }
        let op = self
            .pending_http
            .with(|m| m.remove(&op_id))
            .ok_or((MandrillStatus::NotFound, "pending HTTP transport op not found"))?;
        let headers = spec
            .headers
            .iter()
            .map(|&(k, v)| (k.to_owned(), v.to_owned()))
            .collect();
        let ok = self.env.complete_deferred_now(
            &op.resolution,
            Exit::Success(ResolvedHttpResponse {
                status_code: spec.status_code,
                headers,
                body: spec.body.to_vec(),
            }),
        );
        if ok {
            Ok(())
        } else {
            Err((MandrillStatus::Closed, "pending HTTP op already settled"))
        }
    }

    /// Complete a pending loopback HTTP client op by reading its settled `ServerState` synthetic response.
    pub fn http_transport_complete_loopback(
        &self,
        rt: &MandrillRuntimeInner,
        op_id: u64,
    ) -> BridgeResult<()> {
        let synth_req_id = self.pending_http.with(|m| {
            m.get(&op_id)
                .map(|op| op.synth_req_id)
                .ok_or((MandrillStatus::NotFound, "pending HTTP transport op not found"))
        })?;
        if synth_req_id == 0 {
            return Err((
                MandrillStatus::InvalidArg,
                "pending HTTP op is not a loopback synthetic request",
            ));
        }
        let (status_code, packed_headers, body, _) =
            rt.server
                .read_synthetic_response(synth_req_id, true, usize::MAX, usize::MAX)?;
        let headers = unpack_headers_binary(&packed_headers)?;
        let borrowed: Vec<(&str, &str)> = headers
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_str()))
            .collect();
        self.http_transport_settle_pending(
            op_id,
            &HttpSettleSpec {
                status_code,
                headers: &borrowed,
                body: &body,
            },
        )
    }

    // -----------------------------------------------------------------------
    // Outbound WebSocket Client (`WebSocketTransport` + `effect_socket!`)
    // -----------------------------------------------------------------------

    /// Open an outbound WebSocket client connection via `effect_socket! { connection; ... }`.
    pub fn ws_client_connect(
        &self,
        rt: &MandrillRuntimeInner,
        op_id: u64,
        spec: &WsClientConnectSpec<'_>,
    ) -> BridgeResult<u64> {
        let loopback_echo = parse_ws_uri(spec.uri)?;
        let max_msg = NonZeroUsize::new(spec.max_message_bytes)
            .ok_or((MandrillStatus::InvalidConfig, "ws max_message_bytes must be > 0"))?;
        let recv_buf = NonZeroUsize::new(spec.receive_buffer_bytes)
            .ok_or((MandrillStatus::InvalidConfig, "ws receive_buffer_bytes must be > 0"))?;
        if spec.close_timeout_ms == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "ws close_timeout_ms must be > 0",
            ));
        }
        let inbound = AsyncQueue::<InboundWsFrame>::new(QueueCapacity::Bounded(
            NonZeroUsize::MIN.saturating_add(255),
        ));
        let (connection, run_frames, release_signal, done, memory) = spawn_ws_client_connection(
            &self.transport_alloc,
            rt,
            spec,
            max_msg,
            recv_buf,
            inbound.clone(),
            loopback_echo,
        )?;
        let conn_id = self.alloc_id();
        self.ws_clients.with(|m| {
            let _ = m.insert(
                conn_id,
                ManagedWsClient {
                    connection,
                    run_frames,
                    inbound,
                    pending_recv: None,
                    release_signal,
                    done,
                    env: Arc::clone(&rt.env),
                    memory,
                },
            );
        });
        emit_ws_client_event(&rt.env, op_id, conn_id, 1);
        Ok(conn_id)
    }

    /// Send a Text (`kind = 0`) or Binary (`kind = 1`) message over `WebSocketConnection::send`.
    pub fn ws_client_send(
        &self,
        rt: &MandrillRuntimeInner,
        conn_id: u64,
        kind: u32,
        bytes: &[u8],
    ) -> BridgeResult<()> {
        let msg = match kind {
            0 => {
                let s = core::str::from_utf8(bytes)
                    .map_err(|_| (MandrillStatus::InvalidArg, "ws text frame invalid UTF-8"))?;
                WebSocketMessage::Text(s.to_owned().into())
            }
            1 => WebSocketMessage::Binary(bytes.to_vec().into()),
            _ => return Err((MandrillStatus::InvalidArg, "invalid ws_client_send kind")),
        };
        let (conn, ws_frames) = self.clone_ws_connection(conn_id)?;
        let eff: Effect<(), WebSocketError, MandrillRuntimeEnv> = conn.send(msg);
        let exit = rt.env.block_on_with_frames(&eff, ws_frames);
        match exit {
            Exit::Success(()) => Ok(()),
            Exit::Fail(err) => Err(map_ws_error(&err)),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "ws_client_send interrupted")),
            Exit::Die(d) => Err((map_defect_status(&d), "ws_client_send defect")),
            Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "ws_client_send finalization failed"))
            }
        }
    }

    /// Receive the next assembled message or close event via `WebSocketConnection::receive`
    /// with lossless two-phase buffer caching on underbudget.
    pub fn ws_client_recv(
        &self,
        rt: &MandrillRuntimeInner,
        conn_id: u64,
        timeout_ms: u64,
        out_cap: usize,
    ) -> BridgeResult<WsRecvOutcome> {
        if let Some(cached) = self.take_cached_ws_recv(conn_id, out_cap)? {
            return Ok(cached);
        }
        let (conn, ws_frames) = self.clone_ws_connection(conn_id)?;
        let exit = drive_ws_recv(&rt.env, &conn, ws_frames, timeout_ms)?;
        let outcome = map_ws_recv_exit(exit)?;
        if ws_outcome_len(&outcome) > out_cap {
            self.ws_clients.with(|m| {
                if let Some(c) = m.get_mut(&conn_id) {
                    c.pending_recv = Some(clone_ws_outcome(&outcome));
                }
            });
        }
        Ok(outcome)
    }

    fn take_cached_ws_recv(
        &self,
        conn_id: u64,
        out_cap: usize,
    ) -> BridgeResult<Option<WsRecvOutcome>> {
        self.ws_clients.with(|m| {
            let client = m
                .get_mut(&conn_id)
                .ok_or((MandrillStatus::NotFound, "WebSocket client not found"))?;
            if let Some(pending) = client.pending_recv.as_ref() {
                return if out_cap >= ws_outcome_len(pending) {
                    Ok(client.pending_recv.take())
                } else {
                    Ok(Some(clone_ws_outcome(pending)))
                };
            }
            Ok(None)
        })
    }

    /// Perform graceful WebSocket close via `WebSocketConnection::close`.
    pub fn ws_client_close(
        &self,
        rt: &MandrillRuntimeInner,
        conn_id: u64,
        code: u16,
        reason: &str,
    ) -> BridgeResult<()> {
        let (conn, ws_frames, inbound) = self.ws_clients.with(|m| {
            let c = m
                .get(&conn_id)
                .ok_or((MandrillStatus::NotFound, "WebSocket client not found"))?;
            let cloned = c
                .connection
                .try_clone()
                .map_err(|e| (map_memory_status(e), "WebSocketConnection clone refused"))?;
            let frames = c
                .run_frames
                .try_clone()
                .map_err(|e| (map_memory_status(e), "WebSocket RunFrames clone refused"))?;
            Ok((cloned, frames, c.inbound.clone()))
        })?;
        let _ = rt.env.try_offer_queue_now(
            &inbound,
            InboundWsFrame::Close {
                status: Some(code),
                reason: reason.to_owned(),
            },
        );
        let eff: Effect<(), WebSocketError, MandrillRuntimeEnv> = conn.close();
        let exit = rt.env.block_on_with_frames(&eff, ws_frames);
        match exit {
            Exit::Success(()) => Ok(()),
            Exit::Fail(err) => Err(map_ws_error(&err)),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "ws_client_close interrupted")),
            Exit::Die(d) => Err((map_defect_status(&d), "ws_client_close defect")),
            Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "ws_client_close finalization failed"))
            }
        }
    }

    /// Inspect the negotiated subprotocol on `WebSocketConnection::subprotocol`.
    pub fn ws_client_subprotocol(&self, conn_id: u64) -> BridgeResult<Option<String>> {
        self.ws_clients.with(|m| {
            let c = m
                .get(&conn_id)
                .ok_or((MandrillStatus::NotFound, "WebSocket client not found"))?;
            Ok(c.connection.subprotocol().map(str::to_owned))
        })
    }

    /// Push a peer inbound frame (`kind`: `0=Text`, `1=Binary`, `2=Continuation`, `3=Close`)
    /// to exercise real `effect::websocket` reassembly, UTF-8 checks, and `WebSocketTextStorage`.
    pub fn ws_client_peer_push(
        &self,
        conn_id: u64,
        kind: u32,
        is_end: bool,
        close_code: u16,
        data: &[u8],
    ) -> BridgeResult<()> {
        let frame = match kind {
            0 => InboundWsFrame::Data {
                kind: WebSocketFragmentKind::Text,
                bytes: data.to_vec(),
                end: is_end,
            },
            1 => InboundWsFrame::Data {
                kind: WebSocketFragmentKind::Binary,
                bytes: data.to_vec(),
                end: is_end,
            },
            2 => InboundWsFrame::Data {
                kind: WebSocketFragmentKind::Continuation,
                bytes: data.to_vec(),
                end: is_end,
            },
            3 => {
                let reason = core::str::from_utf8(data)
                    .map_err(|_| (MandrillStatus::InvalidArg, "ws close reason invalid UTF-8"))?;
                InboundWsFrame::Close {
                    status: (close_code > 0).then_some(close_code),
                    reason: reason.to_owned(),
                }
            }
            _ => return Err((MandrillStatus::InvalidArg, "invalid ws_client_peer_push kind")),
        };
        let inbound = self.ws_clients.with(|m| {
            m.get(&conn_id)
                .map(|c| c.inbound.clone())
                .ok_or((MandrillStatus::NotFound, "WebSocket client not found"))
        })?;
        self.env
            .try_offer_queue_now(&inbound, frame)
            .map_err(|st| (st, "ws peer push queue full or closed"))
    }

    /// Release an outbound WebSocket client connection, running `effect_socket!` disposal.
    pub fn ws_client_release(&self, rt: &MandrillRuntimeInner, conn_id: u64) -> BridgeResult<()> {
        let client = self
            .ws_clients
            .with(|m| m.remove(&conn_id))
            .ok_or((MandrillStatus::NotFound, "WebSocket client not found"))?;
        client.teardown();
        emit_ws_client_event(&rt.env, 0, conn_id, 0);
        Ok(())
    }

    fn clone_ws_connection(&self, conn_id: u64) -> BridgeResult<(WebSocketConnection, RunFrames)> {
        self.ws_clients.with(|m| {
            let c = m
                .get(&conn_id)
                .ok_or((MandrillStatus::NotFound, "WebSocket client not found"))?;
            let conn = c
                .connection
                .try_clone()
                .map_err(|e| (map_memory_status(e), "WebSocketConnection clone refused"))?;
            let frames = c
                .run_frames
                .try_clone()
                .map_err(|e| (map_memory_status(e), "WebSocket RunFrames clone refused"))?;
            Ok((conn, frames))
        })
    }
}

// ===========================================================================
// Async Drivers & Binary Helpers
// ===========================================================================

struct OtlpAwaitArgs {
    op_id: u64,
    ev: MandrillEvent,
    timeout: Duration,
    fut: Pin<Box<dyn Future<Output = Exit<effect::http::HttpBodyText, FetchFailure>> + Send>>,
    captured_meta: Arc<CapturedHttpMeta>,
    verified_bytes: Arc<MetadataLock<Option<Vec<u8>>>>,
    memory: Memory<'static>,
}

struct HttpAwaitContext {
    env: Arc<MandrillRuntimeEnv>,
    pending: Arc<MetadataLock<BTreeMap<u64, PendingHttpOp>>>,
    completed: Arc<MetadataLock<BTreeMap<u64, CompletedHttpResponse>>>,
    next_id: u64,
    op_id: u64,
    timeout_ms: u32,
    trace_hi: u64,
    trace_lo: u64,
    captured_meta: Arc<CapturedHttpMeta>,
    verified_bytes: Arc<MetadataLock<Option<Vec<u8>>>>,
    memory: Memory<'static>,
}

struct FlagWaker(AtomicBool);

impl std::task::Wake for FlagWaker {
    fn wake(self: Arc<Self>) {
        self.0.store(true, Ordering::Release);
    }

    fn wake_by_ref(self: &Arc<Self>) {
        self.0.store(true, Ordering::Release);
    }
}

fn poll_while_woken<F: Future>(mut fut: Pin<&mut F>) -> Poll<F::Output> {
    let flag = Arc::new(FlagWaker(AtomicBool::new(false)));
    let waker = Waker::from(Arc::clone(&flag));
    let mut cx = Context::from_waker(&waker);
    for _ in 0..256 {
        flag.0.store(false, Ordering::Release);
        match fut.as_mut().poll(&mut cx) {
            Poll::Ready(out) => return Poll::Ready(out),
            Poll::Pending => {
                if !flag.0.load(Ordering::Acquire) {
                    return Poll::Pending;
                }
            }
        }
    }
    Poll::Pending
}

fn poll_once_with_otel<F: Future>(
    fut: Pin<&mut F>,
    trace_hi: u64,
    trace_lo: u64,
    span_id: u64,
) -> Poll<F::Output> {
    let _otel_guard = (trace_hi != 0 || trace_lo != 0).then(|| {
        OtelContext::from_trace_ids(trace_hi, trace_lo, span_id, 0x01)
            .native()
            .clone()
            .attach()
    });
    poll_while_woken(fut)
}

fn emit_ws_client_event(env: &Arc<MandrillRuntimeEnv>, op_id: u64, conn_id: u64, aux_id: u64) {
    let (trace_hi, trace_lo, _) = env.current_trace_ids();
    let ev = MandrillEvent {
        kind: MandrillEventKind::WsClientEvent as u32,
        status: MandrillStatus::Ok.as_i32(),
        op_id,
        resource_id: conn_id,
        aux_id,
        trace_id_hi: trace_hi,
        trace_id_lo: trace_lo,
        ..MandrillEvent::empty()
    };
    let env_push = Arc::clone(env);
    let _ = run_with_prepared_timeout(env, Duration::from_millis(50), async move {
        let _ = env_push.event_ring.push_async(ev).await;
    });
}

fn drive_ws_recv(
    env: &Arc<MandrillRuntimeEnv>,
    conn: &WebSocketConnection,
    ws_frames: RunFrames,
    timeout_ms: u64,
) -> BridgeResult<Exit<WebSocketReceive, WebSocketError>> {
    let eff: Effect<WebSocketReceive, WebSocketError, OpEnv> = conn.receive();
    let recv_cancel = ws_frames
        .reserve_cancellation()
        .map_err(|e| (map_memory_status(e), "ws recv Cancellation refused"))?;
    let recv_cancel_stop = recv_cancel
        .try_clone()
        .map_err(|e| (map_memory_status(e), "ws recv Cancellation clone refused"))?;
    let op_env = Arc::new(OpEnv {
        cancellation: recv_cancel,
        inner: Arc::clone(env),
    });
    let recv_fut = effect! {
        run_cancellable_with_frames;
        program: eff,
        environment: op_env,
        frames: ws_frames,
    };
    let res = if timeout_ms == 0 {
        let mut pinned = core::pin::pin!(recv_fut);
        match poll_while_woken(pinned.as_mut()) {
            Poll::Ready(out) => Ok(out),
            Poll::Pending => {
                let _ = recv_cancel_stop.request();
                Err(MandrillStatus::Timeout)
            }
        }
    } else {
        let limit = Duration::from_millis(timeout_ms);
        let env_timer = Arc::clone(env);
        run_with_prepared_timeout(env, limit + Duration::from_millis(100), async move {
            let mut pinned = core::pin::pin!(recv_fut);
            match timeout_with_prepared_clock(&env_timer, limit, pinned.as_mut()).await {
                Ok(out) => Ok(out),
                Err(st) => {
                    let _ = recv_cancel_stop.request();
                    let _ = timeout_with_prepared_clock(
                        &env_timer,
                        Duration::from_millis(50),
                        pinned,
                    )
                    .await;
                    Err(st)
                }
            }
        })
        .and_then(core::convert::identity)
    };
    res.map_err(|st| (st, "ws_client_recv timed out"))
}

fn map_ws_recv_exit(exit: Exit<WebSocketReceive, WebSocketError>) -> BridgeResult<WsRecvOutcome> {
    match exit {
        Exit::Success(WebSocketReceive::Message(WebSocketMessage::Text(t))) => {
            Ok(WsRecvOutcome::Text(t.as_ref().to_owned()))
        }
        Exit::Success(WebSocketReceive::Message(WebSocketMessage::Binary(b))) => {
            Ok(WsRecvOutcome::Binary(b.as_ref().to_vec()))
        }
        Exit::Success(WebSocketReceive::Closed(info)) => Ok(WsRecvOutcome::Closed {
            status: info.status,
            description: info
                .description
                .as_ref()
                .map_or_else(String::new, |d| (*d).to_owned()),
        }),
        Exit::Fail(err) => Err(map_ws_error(&err)),
        Exit::Interrupted => Err((MandrillStatus::Cancelled, "ws_client_recv cancelled")),
        Exit::Die(d) => Err((map_defect_status(&d), "ws_client_recv defect")),
        Exit::FinalizationFailed(_) => {
            Err((MandrillStatus::InternalDefect, "ws_client_recv finalization failed"))
        }
    }
}

async fn drive_http_future(
    fut: Pin<Box<dyn Future<Output = Exit<effect::http::HttpBodyText, FetchFailure>> + Send>>,
    ctx: HttpAwaitContext,
) {
    let result = if ctx.timeout_ms > 0 {
        match timeout_with_prepared_clock(
            &ctx.env,
            Duration::from_millis(u64::from(ctx.timeout_ms)),
            fut,
        )
        .await
        {
            Ok(exit) => map_fetch_exit(exit, &ctx.captured_meta, &ctx.verified_bytes),
            Err(st) => {
                if let Some(op) = ctx.pending.with(|m| m.remove(&ctx.op_id)) {
                    let _ = ctx
                        .env
                        .complete_deferred_now(&op.resolution, Exit::Fail(st));
                }
                Err(st)
            }
        }
    } else {
        map_fetch_exit(fut.await, &ctx.captured_meta, &ctx.verified_bytes)
    };
    let _ = ctx.pending.with(|m| m.remove(&ctx.op_id));
    ctx.memory.close();
    drop(ctx.memory);
    let ev = match result {
        Ok(resp) => {
            let status_code = resp.status_code;
            let handle_id = ctx.next_id;
            ctx.completed.with(|m| {
                let _ = m.insert(handle_id, resp);
            });
            MandrillEvent {
                kind: MandrillEventKind::HttpClientComplete as u32,
                status: MandrillStatus::Ok.as_i32(),
                op_id: ctx.op_id,
                resource_id: handle_id,
                aux_id: u64::from(status_code),
                trace_id_hi: ctx.trace_hi,
                trace_id_lo: ctx.trace_lo,
                ..MandrillEvent::empty()
            }
        }
        Err(st) => MandrillEvent {
            kind: MandrillEventKind::HttpClientComplete as u32,
            status: st.as_i32(),
            op_id: ctx.op_id,
            trace_id_hi: ctx.trace_hi,
            trace_id_lo: ctx.trace_lo,
            ..MandrillEvent::empty()
        },
    };
    let _ = ctx.env.event_ring.push_async(ev).await;
}

struct WsRegionPlan {
    meta_cap: WebSocketMetadataCapacity,
    ws_cap: WebSocketMemoryCapacity,
    recipe_layout: Layout,
    work_layout: Layout,
    demand: PartitionDemand,
}

fn plan_ws_region(
    spec: &WsClientConnectSpec<'_>,
    max_msg: NonZeroUsize,
) -> BridgeResult<WsRegionPlan> {
    let map_mem = |e| (map_memory_status(e), "WebSocket regional demand refused");
    let max_proto = spec
        .subprotocols
        .iter()
        .map(|s| s.len())
        .max()
        .unwrap_or(1)
        .max(1);
    let meta_cap = WebSocketMetadataCapacity {
        uris: 1,
        uri_bytes: spec.uri.len().max(1),
        protocol_sets: 2,
        protocols_per_set: spec.subprotocols.len().max(1),
        protocol_bytes: max_proto,
        close_descriptions: 4,
        close_description_bytes: WS_CLOSE_DESC_BYTES,
    };
    let ws_cap = WebSocketMemoryCapacity {
        connections: 1,
        operations: NonZeroUsize::MIN.saturating_add(3),
        send_waiters: 4,
        receive_waiters: 4,
        close_waiters: 2,
        drain_listeners: 2,
        retained_messages: 4,
        message_bytes: max_msg.get(),
    };
    let recipe_layout = Layout::from_size_align(8192, BASE_ALIGNMENT)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid ws recipe layout"))?;
    let work_layout = layout_envelope(&[
        run_frames_work_layout().map_err(map_mem)?,
        Layout::from_size_align(8192, BASE_ALIGNMENT)
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid ws work layout"))?,
    ])
    .map_err(map_mem)?;
    let demand = compute_ws_demand(meta_cap, ws_cap, recipe_layout, work_layout).map_err(map_mem)?;
    Ok(WsRegionPlan {
        meta_cap,
        ws_cap,
        recipe_layout,
        work_layout,
        demand,
    })
}

struct StagedWsRegion {
    prepared: PreparedMemory<'static>,
    recipes: FramePool<'static>,
    scope_cbs: FramePool<'static>,
    run_frames: RunFrames,
    cleanup: PreparedCleanupConfig<WebSocketError>,
    metadata: WebSocketMetadataMemory,
    ws_memory: WebSocketMemory,
}

fn stage_ws_region(
    alloc: &RegionAllocator<'static>,
    plan: &WsRegionPlan,
) -> BridgeResult<StagedWsRegion> {
    let map_mem = |e| (map_memory_status(e), "WebSocket regional storage refused");
    let prepared = prepare_transport_region(alloc, plan.demand)?;
    let recipes = prepared
        .frames(TRANSPORT_REGION, 64, plan.recipe_layout)
        .map_err(map_mem)?;
    let scope_cbs = prepared
        .frames(TRANSPORT_REGION, 16, plan.recipe_layout)
        .map_err(map_mem)?;
    let run_frames = RunFrames::new(
        prepared
            .frames(TRANSPORT_REGION, 64, plan.work_layout)
            .map_err(map_mem)?,
        prepared
            .frames(TRANSPORT_REGION, 32, plan.work_layout)
            .map_err(map_mem)?,
    )
    .and_then(|rf| rf.with_cancellation(&prepared, TRANSPORT_REGION, 8, 8))
    .map_err(map_mem)?;
    let cleanup = prepare_cleanup::<WebSocketError>(&prepared, 16).map_err(map_mem)?;
    let metadata =
        WebSocketMetadataMemory::prepare(&prepared, TRANSPORT_REGION, plan.meta_cap)
            .map_err(map_mem)?;
    let ws_memory = WebSocketMemory::prepare(
        &prepared,
        TRANSPORT_REGION,
        plan.ws_cap,
        &recipes,
        &cleanup,
        &metadata,
    )
    .map_err(map_mem)?;
    Ok(StagedWsRegion {
        prepared,
        recipes,
        scope_cbs,
        run_frames,
        cleanup,
        metadata,
        ws_memory,
    })
}

type SpawnedWsClient = (
    WebSocketConnection,
    RunFrames,
    Cancellation,
    Deferred<(), ()>,
    Memory<'static>,
);

fn spawn_ws_client_connection(
    alloc: &RegionAllocator<'static>,
    rt: &MandrillRuntimeInner,
    spec: &WsClientConnectSpec<'_>,
    max_msg: NonZeroUsize,
    recv_buf: NonZeroUsize,
    inbound: AsyncQueue<InboundWsFrame>,
    loopback_echo: bool,
) -> BridgeResult<SpawnedWsClient> {
    let map_mem = |e| (map_memory_status(e), "WebSocket regional storage refused");
    let plan = plan_ws_region(spec, max_msg)?;
    let staged = stage_ws_region(alloc, &plan)?;
    let scopes = effect::effect_scope! {
        prepare_pool;
        memory: staged.prepared,
        metadata: TRANSPORT_REGION,
        scopes: 1,
        limits: PreparedScopeLimits { finalizers: 2, segments: 0 },
        callbacks: staged.scope_cbs,
        cleanup: staged.cleanup.try_clone().map_err(map_mem)?,
    }
    .map_err(map_mem)?;
    let execution = effect::effect_scope! {
        prepare_execution;
        scopes: &scopes,
        frames: &staged.run_frames,
    }
    .map_err(map_mem)?;
    let storage = effect! {
        construction;
        pool: &staged.recipes,
        on_capacity: WebSocketError::Memory,
    }
    .map_err(map_mem)?;
    let options = WebSocketConnectOptions {
        uri: staged.metadata.uri(spec.uri).map_err(map_mem)?,
        headers: HttpHeaders::new(),
        subprotocols: staged
            .metadata
            .protocols(spec.subprotocols.iter().copied())
            .map_err(map_mem)?,
        limits: WebSocketLimits {
            max_message_bytes: max_msg,
            receive_buffer_bytes: recv_buf,
            close_timeout: Duration::from_millis(spec.close_timeout_ms),
        },
    };
    launch_ws_owner_task(
        rt,
        WsLaunchParts {
            storage,
            cleanup: staged.cleanup,
            ws_memory: staged.ws_memory,
            execution,
            options,
            run_frames: staged.run_frames,
            inbound,
            loopback_echo,
            sealed: staged.prepared.seal(),
        },
    )
}

struct WsLaunchParts {
    storage: effect::EffectConstruction<WsTransportEnv, WebSocketError>,
    cleanup: PreparedCleanupConfig<WebSocketError>,
    ws_memory: WebSocketMemory,
    execution: effect::PreparedScopedExecution<WebSocketError>,
    options: WebSocketConnectOptions,
    run_frames: RunFrames,
    inbound: AsyncQueue<InboundWsFrame>,
    loopback_echo: bool,
    sealed: Memory<'static>,
}

fn build_ws_owner_effect(
    parts: &WsLaunchParts,
    options: WebSocketConnectOptions,
    ready_ok: Deferred<WebSocketConnection, MandrillStatus>,
    release_wait: Cancellation,
    env_pub: Arc<MandrillRuntimeEnv>,
) -> Effect<(), WebSocketError, WsTransportEnv> {
    effect_socket! {
        connection;
        storage: &parts.storage,
        cleanup: &parts.cleanup,
        memory: &parts.ws_memory,
        execution: &parts.execution,
        options: options,
        body: move |conn_res: ResourceValue<WebSocketConnection>| {
            let cloned = conn_res.with(WebSocketConnection::try_clone);
            let ready_pub = ready_ok.clone();
            let env_p = Arc::clone(&env_pub);
            let rw_outer = release_wait.try_clone().ok();
            let step1 = effect_try_sync! {
                once;
                body: move || match cloned {
                    Ok(Ok(conn)) => {
                        let _ = env_p.complete_deferred_now(&ready_pub, Exit::Success(conn));
                        Ok(())
                    }
                    Ok(Err(mem)) => Err(WebSocketError::Memory(mem)),
                    Err(defect) => Err(WebSocketError::Transport {
                        operation: effect::websocket::WebSocketOperation::Connect,
                        cause: defect,
                    }),
                },
                on_error: core::convert::identity,
            };
            effect! {
                bind;
                program: step1,
                body: move |()| {
                    let rw = rw_outer.as_ref().and_then(|c| c.try_clone().ok());
                    effect_future! {
                        once;
                        body: move |cancel| async move {
                            if let Some(sig) = rw {
                                let _ = race_futures(cancel.cancelled(), sig.cancelled()).await;
                            } else {
                                let _ = cancel.cancelled().await;
                            }
                        },
                    }
                },
            }
        },
    }
}

fn await_ws_ready_connection(
    env: &Arc<MandrillRuntimeEnv>,
    ready: Deferred<WebSocketConnection, MandrillStatus>,
) -> BridgeResult<WebSocketConnection> {
    let wait_cancel = env
        .cancellation
        .try_clone()
        .map_err(|e| (map_memory_status(e), "ws ready Cancellation clone refused"))?;
    let env_wait = Arc::clone(env);
    let ready_exit = run_with_prepared_timeout(env, Duration::from_secs(5), async move {
        env_wait.await_deferred(&ready, wait_cancel).await
    })
    .map_err(|st| (st, "ws_client_connect timed out"))?;
    match ready_exit {
        Exit::Success(conn) => Ok(conn),
        Exit::Fail(st) => Err((st, "ws_client_connect failed")),
        Exit::Interrupted => Err((MandrillStatus::Cancelled, "ws_client_connect cancelled")),
        Exit::Die(d) => Err((map_defect_status(&d), "ws_client_connect defect")),
        Exit::FinalizationFailed(_) => {
            Err((MandrillStatus::InternalDefect, "ws_client_connect finalization failed"))
        }
    }
}

fn launch_ws_owner_task(
    rt: &MandrillRuntimeInner,
    parts: WsLaunchParts,
) -> BridgeResult<SpawnedWsClient> {
    type DoneDrop = (Arc<MandrillRuntimeEnv>, Deferred<(), ()>);
    let ready = Deferred::<WebSocketConnection, MandrillStatus>::new();
    let ready_err = ready.clone();
    let done = Deferred::<(), ()>::new();
    let done_task = done.clone();
    let release_signal = Cancellation::try_new()
        .map_err(|e| (map_memory_status(e), "ws release Cancellation refused"))?;
    let release_wait = release_signal
        .try_clone()
        .map_err(|e| (map_memory_status(e), "ws release Cancellation clone refused"))?;
    let options = parts
        .options
        .try_clone()
        .map_err(|e| (map_memory_status(e), "ws options clone refused"))?;
    let program = build_ws_owner_effect(
        &parts,
        options,
        ready.clone(),
        release_wait,
        Arc::clone(&rt.env),
    );
    let ws_env = Arc::new(WsTransportEnv {
        cancellation: rt
            .env
            .cancellation
            .try_clone()
            .map_err(|e| (map_memory_status(e), "ws Cancellation clone refused"))?,
        clock: rt
            .env
            .clock
            .try_clone()
            .map_err(|e| (map_memory_status(e), "ws TokioClock clone refused"))?,
        transport: MandrillWsTransport {
            env: Arc::clone(&rt.env),
            inbound: parts.inbound,
            loopback_echo: parts.loopback_echo,
        },
    });
    let caller_frames = parts
        .run_frames
        .try_clone()
        .map_err(|e| (map_memory_status(e), "ws RunFrames clone refused"))?;
    let frames = parts.run_frames;
    let env_err = Arc::clone(&rt.env);
    let env_done = Arc::clone(&rt.env);
    let finish_fn: fn(DoneDrop) = |(env, d)| {
        let _ = env.complete_deferred_now(&d, Exit::Success(()));
    };
    let (trace_hi, trace_lo, span_id) = rt.env.current_trace_ids();
    let inflight = crate::event_ring::InFlightGuard::begin_actor(
        Arc::clone(&rt.env),
        crate::event_ring::InFlightMeta {
            op_id: rt.env.next_actor_op_id(),
            subsystem: "ws",
            label: "client_ws_conn",
            resource_id: 0,
            trace_id_hi: trace_hi,
            trace_id_lo: trace_lo,
            span_id,
        },
    );
    rt.env.spawn_tracked_task(async move {
        let _inflight = inflight;
        let _done_guard = effect_drop_guard! {
            value: (env_done, done_task),
            cleanup: finish_fn,
        };
        let exit = effect! {
            run_with_frames;
            program: program,
            environment: ws_env,
            frames: frames,
        }
        .await;
        let st = match exit {
            Exit::Fail(err) => map_ws_error(&err).0,
            Exit::Interrupted => MandrillStatus::Cancelled,
            Exit::Die(d) => map_defect_status(&d),
            Exit::FinalizationFailed(_) | Exit::Success(()) => MandrillStatus::Closed,
        };
        let _ = env_err.complete_deferred_now(&ready_err, Exit::Fail(st));
    });
    let conn = await_ws_ready_connection(&rt.env, ready)?;
    Ok((conn, caller_frames, release_signal, done, parts.sealed))
}

const fn ws_outcome_len(outcome: &WsRecvOutcome) -> usize {
    match outcome {
        WsRecvOutcome::Text(s) => s.len(),
        WsRecvOutcome::Binary(b) => b.len(),
        WsRecvOutcome::Closed { description, .. } => description.len(),
    }
}

fn clone_ws_outcome(outcome: &WsRecvOutcome) -> WsRecvOutcome {
    match outcome {
        WsRecvOutcome::Text(s) => WsRecvOutcome::Text(s.clone()),
        WsRecvOutcome::Binary(b) => WsRecvOutcome::Binary(b.clone()),
        WsRecvOutcome::Closed {
            status,
            description,
        } => WsRecvOutcome::Closed {
            status: *status,
            description: description.clone(),
        },
    }
}

fn unpack_headers_binary(bytes: &[u8]) -> BridgeResult<Vec<(String, String)>> {
    if bytes.is_empty() {
        return Ok(Vec::new());
    }
    let mut pos = 0_usize;
    let read_u32 = |p: &mut usize| -> BridgeResult<usize> {
        let end = p
            .checked_add(4)
            .ok_or((MandrillStatus::ProtocolError, "packed header offset overflow"))?;
        let chunk = bytes
            .get(*p..end)
            .and_then(|s| s.first_chunk::<4>())
            .ok_or((MandrillStatus::ProtocolError, "truncated packed headers"))?;
        *p = end;
        usize::try_from(u32::from_le_bytes(*chunk))
            .map_err(|_| (MandrillStatus::ProtocolError, "header len overflow"))
    };
    let read_str = |p: &mut usize| -> BridgeResult<String> {
        let len = read_u32(p)?;
        let end = p
            .checked_add(len)
            .ok_or((MandrillStatus::ProtocolError, "packed header string overflow"))?;
        let slice = bytes
            .get(*p..end)
            .ok_or((MandrillStatus::ProtocolError, "truncated packed header string"))?;
        *p = end;
        core::str::from_utf8(slice)
            .map(str::to_owned)
            .map_err(|_| (MandrillStatus::ProtocolError, "invalid UTF-8 header"))
    };
    let count = read_u32(&mut pos)?;
    let mut out = Vec::with_capacity(count);
    for _ in 0..count {
        let k = read_str(&mut pos)?;
        let v = read_str(&mut pos)?;
        out.push((k, v));
    }
    Ok(out)
}
