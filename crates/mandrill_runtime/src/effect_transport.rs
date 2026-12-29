//! Real `crates/effect::http::HttpTransport` (wrapped by `effect_otel::PropagatingTransport`
//! for W3C `traceparent` injection) and real `crates/effect::websocket::WebSocketTransport`
//! (`effect_socket!`) backed by regional `Http*Memory` and `WebSocket*Memory` pools.
//!
//! Supports both pluggable CL/`EventRing` transport settlement and direct in-process loopback
//! execution against `rt.server` (`ServerState::inject_synthetic_request`) when targeting
//! `http://loopback/...` or `http://127.0.0.1:<port>/...`.

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillStatus};
use crate::event_ring::{EventRing, InFlightMeta};
use crate::ffi::{BridgeResult, RegionalHandleTable, map_defect_status, map_memory_status};
use crate::http::SyntheticHttpRequest;
use crate::http_helpers::{format_headers_text, pack_headers_binary};
use crate::memory::{
    BASE_ALIGNMENT, exact_payload_demand, prepare_subregion_with_alloc, run_frames_work_layout,
};
use crate::runtime::{
    MandrillRuntimeEnv, MandrillRuntimeInner, OpEnv, OtelOpEnv, race_futures, status_name,
    u64_to_i64_sat,
};
use crate::tokio_ops::{await_with_prepared_timeout, map_clock_err};
use effect::http::{
    FetchFailure, HasHttpTransport, HttpBody, HttpBodyMemory, HttpBodyMemoryCapacity,
    HttpBodyReadError, HttpBodyStorage, HttpHeaders, HttpHeadersCapacity, HttpHeadersMemory,
    HttpMethod, HttpRequest, HttpRequestMemory, HttpRequestMemoryCapacity, HttpResponse,
    HttpResponseContext, HttpResponseMemory, HttpResponseMemoryCapacity, HttpResponseStorage,
    HttpStatus, HttpTransport, HttpTransportError, OwnedHttpBody, PreparedTransportFuture,
    TransportFuture, text as http_text, with_response,
};
use effect::memory::{
    Bytes, FramePool, Memory, MemoryError, MemoryPolicy, PreparedMemory, RegionAllocator, RegionId,
    RunFrames, SharedFrameValue,
};
use effect::websocket::{
    HasWebSocketTransport, InvalidWebSocketMessage, OwnedWebSocket, WebSocket,
    WebSocketCloseInfo, WebSocketConnectOptions, WebSocketConnection, WebSocketError,
    WebSocketFragmentKind, WebSocketFrame, WebSocketLimits, WebSocketMemory,
    WebSocketMemoryCapacity, WebSocketMessage, WebSocketMetadataCapacity, WebSocketMetadataMemory,
    WebSocketReceive, WebSocketTextStorage, WebSocketTransport, WebSocketTransportError,
};
use effect::{
    AsyncQueue, Cancellation, Defect, DefectKind, Deferred, Effect, EffectEnvironment, Exit,
    LibraryDefect, LogLevel, PanicMessageOverflow, PreparedCleanupConfig, PreparedCleanupPool,
    PreparedPanicConfig, PreparedPanicPool, PreparedProviderAdmission, PreparedScopeLimits,
    PreparedUtf8DiagnosticPool, QueueCapacity, QueueError, QueueShutdown, ResourceValue, effect,
    effect_drop_guard, effect_future, effect_socket, effect_try_future, effect_try_sync,
};
use effect_otel::native::TraceContextPropagator;
use effect_otel::{KeyValue, OtelContext, PropagatingTransport, Propagation, SpanKind, otel};
use effect_server::native::http::Uri;
use effect_server::partition_demand::{
    PartitionDemand, frame_pool_demand, layout_envelope, prepared_cancellation_pool_demand,
    prepared_cleanup_pool_demand, prepared_panic_pool_demand, run_frames_demand,
};
use effect_tokio::TokioClock;
use effect_tracing::SinkFieldValue;
use std::alloc::Layout;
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

const fn map_table_refusal_to_memory(st: MandrillStatus) -> MemoryError {
    match st {
        MandrillStatus::Closed => MemoryError::Closed,
        MandrillStatus::InvalidConfig => MemoryError::InvalidLayout,
        MandrillStatus::MemoryUnderbudget => MemoryError::BackingAllocationFailed,
        MandrillStatus::Ok
        | MandrillStatus::InvalidArg
        | MandrillStatus::NoSlot
        | MandrillStatus::Timeout
        | MandrillStatus::Cancelled
        | MandrillStatus::NotFound
        | MandrillStatus::Conflict
        | MandrillStatus::Unauthorized
        | MandrillStatus::Forbidden
        | MandrillStatus::CommitOutcomeUnknown
        | MandrillStatus::IoError
        | MandrillStatus::ProtocolError
        | MandrillStatus::InternalDefect
        | MandrillStatus::AbiMismatch
        | MandrillStatus::SubsystemDisabled
        | MandrillStatus::RowLimit
        | MandrillStatus::MaintenanceRequired
        | MandrillStatus::ReplicaNotAuthoritative
        | MandrillStatus::RequiresTwoFactor
        | MandrillStatus::MissingCapability
        | MandrillStatus::StaleGrant => MemoryError::NoSlot,
    }
}

const fn status_transport_defect_label(st: MandrillStatus) -> &'static str {
    match st {
        MandrillStatus::Ok => "http_transport_status:0",
        MandrillStatus::InvalidArg => "http_transport_status:1",
        MandrillStatus::InvalidConfig => "http_transport_status:2",
        MandrillStatus::MemoryUnderbudget => "http_transport_status:3",
        MandrillStatus::NoSlot => "http_transport_status:4",
        MandrillStatus::Closed => "http_transport_status:5",
        MandrillStatus::Timeout => "http_transport_status:6",
        MandrillStatus::Cancelled => "http_transport_status:7",
        MandrillStatus::NotFound => "http_transport_status:8",
        MandrillStatus::Conflict => "http_transport_status:9",
        MandrillStatus::Unauthorized => "http_transport_status:10",
        MandrillStatus::Forbidden => "http_transport_status:11",
        MandrillStatus::CommitOutcomeUnknown => "http_transport_status:12",
        MandrillStatus::IoError => "http_transport_status:13",
        MandrillStatus::ProtocolError => "http_transport_status:14",
        MandrillStatus::InternalDefect => "http_transport_status:15",
        MandrillStatus::AbiMismatch => "http_transport_status:16",
        MandrillStatus::SubsystemDisabled => "http_transport_status:17",
        MandrillStatus::RowLimit => "http_transport_status:18",
        MandrillStatus::MaintenanceRequired => "http_transport_status:19",
        MandrillStatus::ReplicaNotAuthoritative => "http_transport_status:20",
        MandrillStatus::RequiresTwoFactor => "http_transport_status:21",
        MandrillStatus::MissingCapability => "http_transport_status:22",
        MandrillStatus::StaleGrant => "http_transport_status:23",
    }
}

fn run_bounded_future_effect<F, T>(
    env: &Arc<MandrillRuntimeEnv>,
    limit: Duration,
    future: F,
) -> Result<T, MandrillStatus>
where
    F: Future<Output = T> + Send + 'static,
    T: Send + 'static,
{
    let sleep = env
        .prepared_clock
        .reserve_sleep(limit)
        .map_err(|e| map_clock_err(&e))?;
    let program: Effect<T, MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
        once;
        body: move |cancel: Cancellation| async move {
            await_with_prepared_timeout(future, sleep, cancel).await
        },
        on_error: core::convert::identity,
    };
    let exit = env.block_on_framed(&program).map_err(map_memory_status)?;
    match exit {
        Exit::Success(val) => Ok(val),
        Exit::Fail(st) => Err(st),
        Exit::Interrupted => Err(MandrillStatus::Cancelled),
        Exit::Die(d) => Err(map_defect_status(&d)),
        Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
    }
}

fn run_teardown_bounded_effect<F, T>(
    env: &Arc<MandrillRuntimeEnv>,
    limit: Duration,
    future: F,
) -> Result<T, MandrillStatus>
where
    F: Future<Output = T> + Send + 'static,
    T: Send + 'static,
{
    let sleep = env
        .prepared_clock
        .reserve_sleep(limit)
        .map_err(|e| map_clock_err(&e))?;
    let timer_cancel = Cancellation::try_new().map_err(map_memory_status)?;
    let program: Effect<T, MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
        once;
        body: move |_env_cancel: Cancellation| async move {
            await_with_prepared_timeout(future, sleep, timer_cancel).await
        },
        on_error: core::convert::identity,
    };
    let exit = env.block_on_framed(&program).map_err(map_memory_status)?;
    match exit {
        Exit::Success(val) => Ok(val),
        Exit::Fail(st) => Err(st),
        Exit::Interrupted => Err(MandrillStatus::Cancelled),
        Exit::Die(d) => Err(map_defect_status(&d)),
        Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
    }
}

fn take_ready_deferred<A: Send + 'static>(
    env: &Arc<MandrillRuntimeEnv>,
    deferred: &Deferred<A, ()>,
) -> Option<A> {
    let frames = env.run_frames.try_clone().ok()?;
    let cancel = Cancellation::try_new().ok()?;
    let op_env = Arc::new(OpEnv {
        cancellation: cancel,
        inner: Arc::clone(env),
    });
    let eff = deferred.await_value::<OpEnv>();
    let fut = effect! {
        run_cancellable_with_frames;
        program: eff,
        environment: op_env,
        frames: frames,
    };
    let mut pinned = core::pin::pin!(fut);
    match poll_trampoline_noop(pinned.as_mut(), 16) {
        Poll::Ready(Exit::Success(val)) => Some(val),
        Poll::Ready(
            Exit::Fail(()) | Exit::Interrupted | Exit::Die(_) | Exit::FinalizationFailed(_),
        )
        | Poll::Pending => None,
    }
}

fn extract_safe_url_labels(url: &str) -> (String, String) {
    Uri::from_str(url).map_or_else(
        |_| (String::from("http"), String::from("unknown")),
        |uri| {
            let scheme = uri.scheme_str().unwrap_or("http").to_ascii_lowercase();
            let host = uri
                .authority()
                .map_or("unknown", effect_server::native::http::uri::Authority::host)
                .to_owned();
            (scheme, host)
        },
    )
}

fn observe_http_client_failure(
    env: &MandrillRuntimeEnv,
    op_id: u64,
    method: &str,
    timeout_ms: u32,
    status: MandrillStatus,
) {
    let event = if status == MandrillStatus::Timeout {
        "http.client.timeout"
    } else {
        "http.client.failed"
    };
    env.otel_emit_borrowed(
        LogLevel::Warn,
        "effect::http",
        event,
        &[
            ("op_id", SinkFieldValue::U64(op_id)),
            ("method", SinkFieldValue::Str(method)),
            ("status", SinkFieldValue::Str(status_name(status))),
            ("timeout_ms", SinkFieldValue::I64(i64::from(timeout_ms))),
        ],
    );
}

fn observe_ws_client_closed(
    env: &MandrillRuntimeEnv,
    conn_id: u64,
    close_code: u16,
    normal: bool,
) {
    let level = if normal { LogLevel::Debug } else { LogLevel::Warn };
    env.otel_emit_borrowed(
        level,
        "effect::websocket",
        "ws.client.closed",
        &[
            ("conn_id", SinkFieldValue::I64(u64_to_i64_sat(conn_id))),
            ("close_code", SinkFieldValue::I64(i64::from(close_code))),
            ("normal", SinkFieldValue::Bool(normal)),
        ],
    );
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
    env: Arc<MandrillRuntimeEnv>,
    bytes: Vec<u8>,
    aborted: AtomicBool,
    binary_body: Deferred<Vec<u8>, ()>,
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
                    if core::str::from_utf8(&self.bytes).is_err() {
                        let _ = self.env.complete_deferred_now(
                            &self.binary_body,
                            Exit::Success(self.bytes.clone()),
                        );
                    }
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
    table_alloc: RegionAllocator<'static>,
    op_id: u64,
    pending: Arc<RegionalHandleTable<PendingHttpOp>>,
    resolution: Deferred<ResolvedHttpResponse, MandrillStatus>,
    binary_body: Deferred<Vec<u8>, ()>,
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
    env: Arc<MandrillRuntimeEnv>,
    exit: Exit<ResolvedHttpResponse, MandrillStatus>,
    body_frame: effect::memory::FrameReservation<'static, MandrillHttpBody>,
    close_future: PreparedTransportFuture<SharedFrameValue<MandrillHttpBody>, F, P, (), Defect>,
    binary_body: Deferred<Vec<u8>, ()>,
    response_storage: HttpResponseStorage,
) -> Result<HttpResponse, HttpTransportError>
where
    F: FnOnce(SharedFrameValue<MandrillHttpBody>) -> P + Send + 'static,
    P: Future<Output = Result<(), Defect>> + Send + 'static,
{
    match exit {
        Exit::Success(resolved) => {
            let body = body_frame.initialize_shared(MandrillHttpBody {
                env,
                bytes: resolved.body,
                aborted: AtomicBool::new(false),
                binary_body,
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
        Exit::Fail(st) => Err(HttpTransportError::Defect(Defect::static_message(
            status_transport_defect_label(st),
        ))),
        Exit::Interrupted => Err(HttpTransportError::Defect(
            LibraryDefect::ProviderClosed.into(),
        )),
        Exit::Die(d) => Err(HttpTransportError::Defect(d)),
        Exit::FinalizationFailed(_) => Err(HttpTransportError::Defect(Defect::static_message(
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
        let cap = self.env.handle_capacity();
        self.pending
            .try_insert_in(
                &self.table_alloc,
                cap,
                self.op_id,
                PendingHttpOp {
                    method: http_method_name(&request.options.method),
                    url: (*request.url).to_owned(),
                    headers,
                    body: body_bytes,
                    synth_req_id: 0,
                    resolution: self.resolution.clone(),
                },
                "pending HTTP transport table refused",
            )
            .map_err(|(st, _, _)| map_table_refusal_to_memory(st))?;
        let body_frame = frames.reserve::<MandrillHttpBody>()?;
        let close_future = PreparedTransportFuture::reserve(frames, close_mandrill_http_body)?;
        let env = Arc::clone(&self.env);
        let resolution = self.resolution.clone();
        let binary_body = self.binary_body.clone();
        TransportFuture::prepare(frames, move || async move {
            let exit = env.await_deferred(&resolution, cancellation).await;
            build_http_response(
                env,
                exit,
                body_frame,
                close_future,
                binary_body,
                response_storage,
            )
            .await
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

type CapturedHttpMeta = Deferred<(u16, Vec<(String, String)>), ()>;

struct PreparedHttpBundle {
    memory: Memory<'static>,
    frames: RunFrames,
    program: Effect<effect::http::HttpBodyText, FetchFailure, HttpTransportEnv>,
    transport_env: Arc<HttpTransportEnv>,
    captured_meta: CapturedHttpMeta,
    binary_body: Deferred<Vec<u8>, ()>,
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
    region_alloc: &RegionAllocator<'static>,
    table_alloc: &RegionAllocator<'static>,
    env: &Arc<MandrillRuntimeEnv>,
    pending: &Arc<RegionalHandleTable<PendingHttpOp>>,
    op_id: u64,
    op_cancel: Cancellation,
    spec: &HttpClientRequestSpec<'_>,
) -> BridgeResult<PreparedHttpBundle> {
    let map_mem = |e| (map_memory_status(e), "HTTP regional storage preparation refused");
    let staged = stage_http_region(region_alloc, spec)?;
    let table_alloc =
        crate::memory::clone_region_alloc(table_alloc, "HTTP pending table allocator clone refused")?;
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
    let binary_body = Deferred::<Vec<u8>, ()>::new();
    let raw_transport = Arc::new(ScopedHttpTransport {
        env: Arc::clone(env),
        table_alloc,
        op_id,
        pending: Arc::clone(pending),
        resolution: Deferred::<ResolvedHttpResponse, MandrillStatus>::new(),
        binary_body: binary_body.clone(),
    });
    let decorated = PropagatingTransport::new(raw_transport, propagation, &staged.req_headers_mem)
        .map_err(map_mem)?;
    let sealed = staged.prepared.seal();
    let captured_meta = Deferred::<(u16, Vec<(String, String)>), ()>::new();
    let meta_writer = captured_meta.clone();
    let meta_env = Arc::clone(env);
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
                let _ = meta_env
                    .complete_deferred_now(&meta_writer, Exit::Success((r.status().0, hdrs)));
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
        binary_body,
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
    env: &Arc<MandrillRuntimeEnv>,
    exit: Exit<effect::http::HttpBodyText, FetchFailure>,
    captured_meta: &CapturedHttpMeta,
    binary_body: &Deferred<Vec<u8>, ()>,
) -> Result<CompletedHttpResponse, MandrillStatus> {
    let meta = take_ready_deferred(env, captured_meta);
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
            if let Some(bytes) = take_ready_deferred(env, binary_body) {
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
                .map_err(|_| Defect::static_message("ws loopback echo queue full or closed"))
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
                Exit::FinalizationFailed(_) => Err(WebSocketTransportError::Defect(
                    Defect::static_message("ws receive finalization failed"),
                )),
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
            let _ = run_teardown_bounded_effect(&env, Duration::from_secs(5), async move {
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
    pending_http: Arc<RegionalHandleTable<PendingHttpOp>>,
    completed_http: Arc<RegionalHandleTable<CompletedHttpResponse>>,
    ws_clients: RegionalHandleTable<ManagedWsClient>,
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
            pending_http: Arc::new(RegionalHandleTable::new()),
            completed_http: Arc::new(RegionalHandleTable::new()),
            ws_clients: RegionalHandleTable::new(),
        }
    }

    fn alloc_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    /// Deterministically settle/cancel pending HTTP ops and close all outbound WS clients.
    pub fn shutdown(&self) {
        self.pending_http.drain_each(|_, op| {
            let _ = self
                .env
                .complete_deferred_now(&op.resolution, Exit::Fail(MandrillStatus::Closed));
        });
        self.completed_http.clear_and_release();
        self.ws_clients.drain_each(|_, client| {
            client.teardown();
        });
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
        let (url_scheme, server_address) = extract_safe_url_labels(spec.url);
        let method_owned = spec.method.to_ascii_uppercase();
        let op_cancel = rt.env.register_op_cancellation(op_id)?;
        let driver_cancel = match op_cancel.try_clone() {
            Ok(c) => c,
            Err(mem) => {
                rt.env.unregister_op_cancellation(op_id);
                return Err((map_memory_status(mem), "HTTP op cancellation clone refused"));
            }
        };
        let bundle = match prepare_http_bundle(
            &self.transport_alloc,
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
        let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
        let mut fut = Box::pin(effect! {
            run_cancellable_with_frames;
            program: bundle.program,
            environment: bundle.transport_env,
            frames: bundle.frames,
        });
        if let Poll::Ready(exit) = poll_http_start_with_otel(
            fut.as_mut(),
            &self.pending_http,
            op_id,
            (trace_hi, trace_lo, span_id),
        ) {
            drop(fut);
            let _ = self.pending_http.remove(&op_id);
            bundle.memory.close();
            drop(bundle.memory);
            rt.env.unregister_op_cancellation(op_id);
            let mapped = map_fetch_exit(&rt.env, exit, &bundle.captured_meta, &bundle.binary_body);
            if let Err(st) = mapped {
                observe_http_client_failure(&rt.env, op_id, &method_owned, spec.timeout_ms, st);
            }
            let ev = self.finalize_http_exit(op_id, trace_hi, trace_lo, mapped);
            return rt.spawn_tracked_effect(
                op_id,
                "http_client",
                "complete",
                0,
                EventRing::push_effect(ev),
            );
        }
        self.launch_pending_http_client(
            rt,
            PendingHttpLaunch {
                op_id,
                method: method_owned,
                url_scheme,
                server_address,
                timeout_ms: spec.timeout_ms,
                trace_hi,
                trace_lo,
                loopback_target,
                driver_cancel,
                fut,
                captured_meta: bundle.captured_meta,
                binary_body: bundle.binary_body,
                memory: bundle.memory,
            },
        )
    }

    fn launch_pending_http_client(
        &self,
        rt: &MandrillRuntimeInner,
        launch: PendingHttpLaunch,
    ) -> BridgeResult<()> {
        let PendingHttpLaunch {
            op_id,
            method,
            url_scheme,
            server_address,
            timeout_ms,
            trace_hi,
            trace_lo,
            loopback_target,
            driver_cancel,
            fut,
            captured_meta,
            binary_body,
            memory,
        } = launch;
        if let Some((path, query)) = loopback_target
            && let Err(err) = self.inject_loopback_request(rt, op_id, &path, &query)
        {
            self.fail_pending_internal(op_id, err.0);
            drop(fut);
            memory.close();
            drop(memory);
            rt.env.unregister_op_cancellation(op_id);
            return Err(err);
        }
        let table_alloc = match crate::memory::clone_region_alloc(
            &self.transport_alloc,
            "HTTP completed table allocator clone refused",
        ) {
            Ok(a) => a,
            Err(err) => {
                self.fail_pending_internal(op_id, err.0);
                drop(fut);
                memory.close();
                drop(memory);
                rt.env.unregister_op_cancellation(op_id);
                return Err(err);
            }
        };
        let ctx = HttpAwaitContext {
            env: Arc::clone(&rt.env),
            table_alloc,
            pending: Arc::clone(&self.pending_http),
            completed: Arc::clone(&self.completed_http),
            driver_cancel,
            next_id: self.alloc_id(),
            op_id,
            method,
            url_scheme,
            server_address,
            timeout_ms,
            trace_hi,
            trace_lo,
            captured_meta,
            binary_body,
            memory,
        };
        rt.spawn_tracked_effect(
            op_id,
            "http_client",
            "http_transport",
            0,
            drive_http_effect(fut, ctx),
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
        let raw_timeout_ms = timeout.as_millis();
        if raw_timeout_ms == 0 {
            return Err(MandrillStatus::InvalidArg);
        }
        let timeout_ms = u32::try_from(raw_timeout_ms).map_err(|_| MandrillStatus::InvalidArg)?;
        let op_id = OTLP_OP_ID_BASE | self.next_otlp_op_id.fetch_add(1, Ordering::Relaxed);
        let op_cancel = self.env.register_op_cancellation(op_id).map_err(|(st, _)| st)?;
        let spec = HttpClientRequestSpec {
            method: "POST", url, headers: &[("content-type", "application/json")],
            body: payload, timeout_ms, max_response_bytes: OTLP_MAX_RESPONSE_BYTES,
        };
        let bundle = match prepare_http_bundle(
            otel_alloc,
            &self.transport_alloc,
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
        let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
        let mut fut = Box::pin(effect! {
            run_cancellable_with_frames;
            program: bundle.program,
            environment: bundle.transport_env,
            frames: bundle.frames,
        });
        if let Poll::Ready(exit) = poll_http_start_with_otel(
            fut.as_mut(),
            &self.pending_http,
            op_id,
            (trace_hi, trace_lo, span_id),
        ) {
            drop(fut);
            let _ = self.pending_http.remove(&op_id);
            bundle.memory.close();
            drop(bundle.memory);
            self.env.unregister_op_cancellation(op_id);
            return map_fetch_exit(&self.env, exit, &bundle.captured_meta, &bundle.binary_body)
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
            binary_body: bundle.binary_body,
            memory: bundle.memory,
        })
    }

    fn await_otlp_batch(&self, args: OtlpAwaitArgs) -> Result<u16, MandrillStatus> {
        type OtlpCleanup = (
            Arc<MandrillRuntimeEnv>,
            Arc<RegionalHandleTable<PendingHttpOp>>,
            u64,
            Memory<'static>,
        );
        let OtlpAwaitArgs {
            op_id,
            ev,
            timeout,
            fut,
            captured_meta,
            binary_body,
            memory,
        } = args;
        let env = Arc::clone(&self.env);
        let pending = Arc::clone(&self.pending_http);
        let cleanup_fn: fn(OtlpCleanup) = |(env_c, pending_c, id, mem)| {
            if let Some(op) = pending_c.remove(&id) {
                let _ = env_c
                    .complete_deferred_now(&op.resolution, Exit::Fail(MandrillStatus::Cancelled));
            }
            mem.close();
            drop(mem);
            env_c.event_ring.end_inflight(id);
            env_c.unregister_op_cancellation(id);
        };
        let _cleanup = effect_drop_guard! {
            value: (Arc::clone(&env), Arc::clone(&pending), op_id, memory),
            cleanup: cleanup_fn,
        };
        let sleep = match self.env.prepared_clock.reserve_sleep(timeout) {
            Ok(s) => s,
            Err(err) => {
                drop(fut);
                return Err(map_clock_err(&err));
            }
        };
        let program: Effect<u16, MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
            once;
            body: move |cancel: Cancellation| async move {
                let outcome = async {
                    if let Err(st) = env.event_ring.push_async(&env, ev).await {
                        drop(fut);
                        return Err(st);
                    }
                    let exit = await_with_prepared_timeout(fut, sleep, cancel).await?;
                    map_fetch_exit(&env, exit, &captured_meta, &binary_body)
                        .map(|r| r.status_code)
                }
                .await;
                if let Err(st) = outcome
                    && let Some(op) = pending.remove(&op_id)
                {
                    let _ = env.complete_deferred_now(&op.resolution, Exit::Fail(st));
                }
                outcome
            },
            on_error: core::convert::identity,
        };
        let exit = self
            .env
            .block_on_framed(&program)
            .map_err(map_memory_status)?;
        match exit {
            Exit::Success(code) => Ok(code),
            Exit::Fail(st) => Err(st),
            Exit::Interrupted => Err(MandrillStatus::Cancelled),
            Exit::Die(d) => Err(map_defect_status(&d)),
            Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
        }
    }

    fn inject_loopback_request(
        &self,
        rt: &MandrillRuntimeInner,
        op_id: u64,
        path: &str,
        query: &str,
    ) -> BridgeResult<()> {
        let Some((method, headers, body)) = self
            .pending_http
            .get_with(&op_id, |p| (p.method.clone(), p.headers.clone(), p.body.clone()))
        else {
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
        let _ = self.pending_http.get_mut_with(&op_id, |op| {
            op.synth_req_id = req_id;
        });
        Ok(())
    }

    fn fail_pending_internal(&self, op_id: u64, status: MandrillStatus) {
        if let Some(op) = self.pending_http.remove(&op_id) {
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
        store_completed_http_event(
            &self.completed_http,
            &self.transport_alloc,
            self.env.handle_capacity(),
            self.alloc_id(),
            op_id,
            (trace_hi, trace_lo),
            result,
        )
    }

    /// Non-destructive two-phase read of a completed HTTP client response (`handle_id` stays
    /// alive until `http_client_release`).
    pub fn http_client_take_response(
        &self,
        handle_id: u64,
    ) -> BridgeResult<(u16, String, Vec<u8>)> {
        self.completed_http
            .get_with(&handle_id, |resp| {
                (
                    resp.status_code,
                    format_headers_text(&resp.headers),
                    resp.body.clone(),
                )
            })
            .ok_or((MandrillStatus::NotFound, "HTTP client response handle not found"))
    }

    /// Release a completed HTTP client response handle.
    pub fn http_client_release(&self, handle_id: u64) -> BridgeResult<()> {
        if self.completed_http.remove(&handle_id).is_some() {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "HTTP client response handle not found"))
        }
    }

    /// Binary-pack the captured outgoing propagated HTTP request for `op_id`:
    /// `[u32 method_len][method][u32 url_len][url][packed_headers][u32 body_len][body][u64 synth_req_id]`.
    pub fn http_transport_pending_inspect(&self, op_id: u64) -> BridgeResult<Vec<u8>> {
        self.pending_http
            .get_with(&op_id, |op| -> BridgeResult<Vec<u8>> {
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
            .ok_or((MandrillStatus::NotFound, "pending HTTP transport op not found"))?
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
            .remove(&op_id)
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
        let synth_req_id = self
            .pending_http
            .get_with(&op_id, |op| op.synth_req_id)
            .ok_or((MandrillStatus::NotFound, "pending HTTP transport op not found"))?;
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
        let client = ManagedWsClient {
            connection,
            run_frames,
            inbound,
            pending_recv: None,
            release_signal,
            done,
            env: Arc::clone(&rt.env),
            memory,
        };
        if let Err((st, msg, rejected)) = self.ws_clients.try_insert_in(
            &self.transport_alloc,
            self.env.handle_capacity(),
            conn_id,
            client,
            "WebSocket client handle table refused",
        ) {
            rejected.teardown();
            return Err((st, msg));
        }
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
        if let WsRecvOutcome::Closed { status, .. } = &outcome {
            let code = status.unwrap_or(1005);
            observe_ws_client_closed(&rt.env, conn_id, code, code == 1000);
        }
        if ws_outcome_len(&outcome) > out_cap {
            let _ = self.ws_clients.get_mut_with(&conn_id, |c| {
                c.pending_recv = Some(clone_ws_outcome(&outcome));
            });
        }
        Ok(outcome)
    }

    fn take_cached_ws_recv(
        &self,
        conn_id: u64,
        out_cap: usize,
    ) -> BridgeResult<Option<WsRecvOutcome>> {
        self.ws_clients
            .get_mut_with(&conn_id, |client| {
                if let Some(pending) = client.pending_recv.as_ref() {
                    if out_cap >= ws_outcome_len(pending) {
                        return client.pending_recv.take();
                    }
                    return Some(clone_ws_outcome(pending));
                }
                None
            })
            .ok_or((MandrillStatus::NotFound, "WebSocket client not found"))
    }

    /// Perform graceful WebSocket close via `WebSocketConnection::close`.
    pub fn ws_client_close(
        &self,
        rt: &MandrillRuntimeInner,
        conn_id: u64,
        code: u16,
        reason: &str,
    ) -> BridgeResult<()> {
        let (conn, ws_frames, inbound) = self
            .ws_clients
            .get_with(&conn_id, |c| -> BridgeResult<_> {
                let cloned = c
                    .connection
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "WebSocketConnection clone refused"))?;
                let frames = c
                    .run_frames
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "WebSocket RunFrames clone refused"))?;
                Ok((cloned, frames, c.inbound.clone()))
            })
            .ok_or((MandrillStatus::NotFound, "WebSocket client not found"))??;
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
            Exit::Success(()) => {
                observe_ws_client_closed(&rt.env, conn_id, code, code == 1000);
                Ok(())
            }
            Exit::Fail(err) => {
                observe_ws_client_closed(&rt.env, conn_id, code, false);
                Err(map_ws_error(&err))
            }
            Exit::Interrupted => {
                observe_ws_client_closed(&rt.env, conn_id, code, false);
                Err((MandrillStatus::Cancelled, "ws_client_close interrupted"))
            }
            Exit::Die(d) => {
                observe_ws_client_closed(&rt.env, conn_id, code, false);
                Err((map_defect_status(&d), "ws_client_close defect"))
            }
            Exit::FinalizationFailed(_) => {
                observe_ws_client_closed(&rt.env, conn_id, code, false);
                Err((MandrillStatus::InternalDefect, "ws_client_close finalization failed"))
            }
        }
    }

    /// Inspect the negotiated subprotocol on `WebSocketConnection::subprotocol`.
    pub fn ws_client_subprotocol(&self, conn_id: u64) -> BridgeResult<Option<String>> {
        self.ws_clients
            .get_with(&conn_id, |c| c.connection.subprotocol().map(str::to_owned))
            .ok_or((MandrillStatus::NotFound, "WebSocket client not found"))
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
        let inbound = self
            .ws_clients
            .get_with(&conn_id, |c| c.inbound.clone())
            .ok_or((MandrillStatus::NotFound, "WebSocket client not found"))?;
        self.env
            .try_offer_queue_now(&inbound, frame)
            .map_err(|st| (st, "ws peer push queue full or closed"))
    }

    /// Release an outbound WebSocket client connection, running `effect_socket!` disposal.
    pub fn ws_client_release(&self, rt: &MandrillRuntimeInner, conn_id: u64) -> BridgeResult<()> {
        let client = self
            .ws_clients
            .remove(&conn_id)
            .ok_or((MandrillStatus::NotFound, "WebSocket client not found"))?;
        client.teardown();
        observe_ws_client_closed(&rt.env, conn_id, 1000, true);
        emit_ws_client_event(&rt.env, 0, conn_id, 0);
        Ok(())
    }

    fn clone_ws_connection(&self, conn_id: u64) -> BridgeResult<(WebSocketConnection, RunFrames)> {
        self.ws_clients
            .get_with(&conn_id, |c| -> BridgeResult<_> {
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
            .ok_or((MandrillStatus::NotFound, "WebSocket client not found"))?
    }
}

// ===========================================================================
// Async Drivers & Binary Helpers
// ===========================================================================

struct PendingHttpLaunch {
    op_id: u64,
    method: String,
    url_scheme: String,
    server_address: String,
    timeout_ms: u32,
    trace_hi: u64,
    trace_lo: u64,
    loopback_target: Option<(String, String)>,
    driver_cancel: Cancellation,
    fut: Pin<Box<dyn Future<Output = Exit<effect::http::HttpBodyText, FetchFailure>> + Send>>,
    captured_meta: CapturedHttpMeta,
    binary_body: Deferred<Vec<u8>, ()>,
    memory: Memory<'static>,
}

struct OtlpAwaitArgs {
    op_id: u64,
    ev: MandrillEvent,
    timeout: Duration,
    fut: Pin<Box<dyn Future<Output = Exit<effect::http::HttpBodyText, FetchFailure>> + Send>>,
    captured_meta: CapturedHttpMeta,
    binary_body: Deferred<Vec<u8>, ()>,
    memory: Memory<'static>,
}

struct HttpAwaitContext {
    env: Arc<MandrillRuntimeEnv>,
    table_alloc: RegionAllocator<'static>,
    pending: Arc<RegionalHandleTable<PendingHttpOp>>,
    completed: Arc<RegionalHandleTable<CompletedHttpResponse>>,
    driver_cancel: Cancellation,
    next_id: u64,
    op_id: u64,
    method: String,
    url_scheme: String,
    server_address: String,
    timeout_ms: u32,
    trace_hi: u64,
    trace_lo: u64,
    captured_meta: CapturedHttpMeta,
    binary_body: Deferred<Vec<u8>, ()>,
    memory: Memory<'static>,
}

fn poll_trampoline_noop<F: Future>(mut fut: Pin<&mut F>, max_steps: u16) -> Poll<F::Output> {
    let mut cx = Context::from_waker(Waker::noop());
    for _ in 0..max_steps {
        if let Poll::Ready(out) = fut.as_mut().poll(&mut cx) {
            return Poll::Ready(out);
        }
    }
    Poll::Pending
}

fn poll_http_start_with_otel<F: Future>(
    mut fut: Pin<&mut F>,
    pending: &RegionalHandleTable<PendingHttpOp>,
    op_id: u64,
    trace: (u64, u64, u64),
) -> Poll<F::Output> {
    let (trace_hi, trace_lo, span_id) = trace;
    let _otel_guard = (trace_hi != 0 || trace_lo != 0).then(|| {
        OtelContext::from_trace_ids(trace_hi, trace_lo, span_id, 0x01)
            .native()
            .clone()
            .attach()
    });
    let mut cx = Context::from_waker(Waker::noop());
    for _ in 0..128_u16 {
        match fut.as_mut().poll(&mut cx) {
            Poll::Ready(out) => return Poll::Ready(out),
            Poll::Pending => {
                if pending.contains_key(&op_id) {
                    return Poll::Pending;
                }
            }
        }
    }
    Poll::Pending
}

fn emit_ws_client_event(env: &Arc<MandrillRuntimeEnv>, op_id: u64, conn_id: u64, aux_id: u64) {
    let (trace_hi, trace_lo, _) = crate::otel::call_trace_triplet();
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
    let _ = run_bounded_future_effect(env, Duration::from_millis(50), async move {
        let _ = env_push.run_framed(EventRing::push_effect(ev)).await;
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
        match poll_trampoline_noop(pinned.as_mut(), 32) {
            Poll::Ready(out) => Ok(out),
            Poll::Pending => {
                let _ = recv_cancel_stop.request();
                Err(MandrillStatus::Timeout)
            }
        }
    } else {
        let limit = Duration::from_millis(timeout_ms);
        let sleep = env
            .prepared_clock
            .reserve_sleep(limit)
            .map_err(|e| (map_clock_err(&e), "ws_client_recv timer refused"))?;
        let env_timer = Arc::clone(env);
        let program: Effect<
            Exit<WebSocketReceive, WebSocketError>,
            MandrillStatus,
            MandrillRuntimeEnv,
        > = effect_try_future! {
            once;
            body: move |cancel: Cancellation| async move {
                let mut pinned = core::pin::pin!(recv_fut);
                match await_with_prepared_timeout(pinned.as_mut(), sleep, cancel).await {
                    Ok(out) => Ok(out),
                    Err(st) => {
                        let _ = recv_cancel_stop.request();
                        if let Ok(drain_sleep) = env_timer
                            .prepared_clock
                            .reserve_sleep(Duration::from_millis(50))
                            && let Ok(drain_cancel) = Cancellation::try_new()
                        {
                            let _ =
                                await_with_prepared_timeout(pinned, drain_sleep, drain_cancel)
                                    .await;
                        }
                        Err(st)
                    }
                }
            },
            on_error: core::convert::identity,
        };
        match env
            .block_on_framed(&program)
            .map_err(|e| (map_memory_status(e), "ws_client_recv frame refused"))?
        {
            Exit::Success(out) => Ok(out),
            Exit::Fail(st) => Err(st),
            Exit::Interrupted => Err(MandrillStatus::Cancelled),
            Exit::Die(d) => Err(map_defect_status(&d)),
            Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
        }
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

fn store_completed_http_event(
    completed: &RegionalHandleTable<CompletedHttpResponse>,
    table_alloc: &RegionAllocator<'static>,
    table_cap: usize,
    handle_id: u64,
    op_id: u64,
    trace_ids: (u64, u64),
    result: Result<CompletedHttpResponse, MandrillStatus>,
) -> MandrillEvent {
    let (trace_hi, trace_lo) = trace_ids;
    match result {
        Ok(resp) => {
            let status_code = resp.status_code;
            match completed.try_insert_in(
                table_alloc,
                table_cap,
                handle_id,
                resp,
                "completed HTTP response table refused",
            ) {
                Ok(_) => MandrillEvent {
                    kind: MandrillEventKind::HttpClientComplete as u32,
                    status: MandrillStatus::Ok.as_i32(),
                    op_id,
                    resource_id: handle_id,
                    aux_id: u64::from(status_code),
                    trace_id_hi: trace_hi,
                    trace_id_lo: trace_lo,
                    ..MandrillEvent::empty()
                },
                Err((st, _, _)) => MandrillEvent {
                    kind: MandrillEventKind::HttpClientComplete as u32,
                    status: st.as_i32(),
                    op_id,
                    trace_id_hi: trace_hi,
                    trace_id_lo: trace_lo,
                    ..MandrillEvent::empty()
                },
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

async fn await_http_body_outcome(
    fut: Pin<Box<dyn Future<Output = Exit<effect::http::HttpBodyText, FetchFailure>> + Send>>,
    env: &Arc<MandrillRuntimeEnv>,
    pending: &Arc<RegionalHandleTable<PendingHttpOp>>,
    driver_cancel: Cancellation,
    op_id: u64,
    timeout_ms: u32,
    meta: (&CapturedHttpMeta, &Deferred<Vec<u8>, ()>),
) -> Result<CompletedHttpResponse, MandrillStatus> {
    let (captured_meta, binary_body) = meta;
    if timeout_ms == 0 {
        return map_fetch_exit(env, fut.await, captured_meta, binary_body);
    }
    let sleep = match env
        .prepared_clock
        .reserve_sleep(Duration::from_millis(u64::from(timeout_ms)))
    {
        Ok(s) => s,
        Err(err) => {
            drop(fut);
            let st = map_clock_err(&err);
            if let Some(op) = pending.remove(&op_id) {
                let _ = env.complete_deferred_now(&op.resolution, Exit::Fail(st));
            }
            return Err(st);
        }
    };
    match await_with_prepared_timeout(fut, sleep, driver_cancel).await {
        Ok(exit) => map_fetch_exit(env, exit, captured_meta, binary_body),
        Err(st) => {
            if let Some(op) = pending.remove(&op_id) {
                let _ = env.complete_deferred_now(&op.resolution, Exit::Fail(st));
            }
            Err(st)
        }
    }
}

type BoxedHttpFetchFuture =
    Pin<Box<dyn Future<Output = Exit<effect::http::HttpBodyText, FetchFailure>> + Send>>;

struct SpannedHttpArgs {
    env: Arc<MandrillRuntimeEnv>,
    pending: Arc<RegionalHandleTable<PendingHttpOp>>,
    driver_cancel: Cancellation,
    op_id: u64,
    method: String,
    url_scheme: String,
    server_address: String,
    timeout_ms: u32,
    captured_meta: CapturedHttpMeta,
    binary_body: Deferred<Vec<u8>, ()>,
}

async fn await_http_with_client_span(
    fut: BoxedHttpFetchFuture,
    args: SpannedHttpArgs,
) -> Result<CompletedHttpResponse, MandrillStatus> {
    let SpannedHttpArgs {
        env,
        pending,
        driver_cancel,
        op_id,
        method,
        url_scheme,
        server_address,
        timeout_ms,
        captured_meta,
        binary_body,
    } = args;
    if env.current_otel_backend().is_some()
        && let Ok(storage) = effect! {
            construction;
            pool: &env.otel_frames,
            on_capacity: map_memory_status,
        }
        && let Ok(dc) = driver_cancel.try_clone()
    {
        let env_span = Arc::clone(&env);
        let inner: Effect<CompletedHttpResponse, MandrillStatus, OtelOpEnv> = effect_try_future! {
            once;
            storage: &storage,
            body: move |_c: Cancellation| async move {
                await_http_body_outcome(
                    fut,
                    &env_span,
                    &pending,
                    dc,
                    op_id,
                    timeout_ms,
                    (&captured_meta, &binary_body),
                )
                .await
            },
            on_error: core::convert::identity,
        };
        let span_attrs: Arc<[KeyValue]> = Arc::from([
            KeyValue::new("http.request.method", method),
            KeyValue::new("url.scheme", url_scheme),
            KeyValue::new("server.address", server_address),
        ]);
        let spanned = otel! {
            child_span;
            storage: &storage,
            name: "http.client.request",
            target: "effect::http",
            kind: SpanKind::Client,
            attributes: span_attrs,
            effect: inner,
        };
        return match env.run_otel_framed(spanned).await {
            Ok(Exit::Success(resp)) => Ok(resp),
            Ok(Exit::Fail(st)) => Err(st),
            Ok(Exit::Interrupted) => Err(MandrillStatus::Cancelled),
            Ok(Exit::Die(d)) => Err(map_defect_status(&d)),
            Ok(Exit::FinalizationFailed(_)) => Err(MandrillStatus::InternalDefect),
            Err(mem) => Err(map_memory_status(mem)),
        };
    }
    await_http_body_outcome(
        fut,
        &env,
        &pending,
        driver_cancel,
        op_id,
        timeout_ms,
        (&captured_meta, &binary_body),
    )
    .await
}

fn drive_http_effect(
    fut: BoxedHttpFetchFuture,
    ctx: HttpAwaitContext,
) -> Effect<(), (), MandrillRuntimeEnv> {
    type HttpMemCleanup = (
        Arc<MandrillRuntimeEnv>,
        Arc<RegionalHandleTable<PendingHttpOp>>,
        u64,
        Memory<'static>,
    );
    let cleanup_fn: fn(HttpMemCleanup) = |(env_c, pending_c, id, mem)| {
        if let Some(op) = pending_c.remove(&id) {
            let _ = env_c
                .complete_deferred_now(&op.resolution, Exit::Fail(MandrillStatus::Cancelled));
        }
        mem.close();
        drop(mem);
    };
    effect_future! {
        once;
        body: move |_env_cancel: Cancellation| async move {
            let HttpAwaitContext {
                env,
                table_alloc,
                pending,
                completed,
                driver_cancel,
                next_id,
                op_id,
                method,
                url_scheme,
                server_address,
                timeout_ms,
                trace_hi,
                trace_lo,
                captured_meta,
                binary_body,
                memory,
            } = ctx;
            let result = {
                let _mem_guard = effect_drop_guard! {
                    value: (Arc::clone(&env), Arc::clone(&pending), op_id, memory),
                    cleanup: cleanup_fn,
                };
                await_http_with_client_span(
                    fut,
                    SpannedHttpArgs {
                        env: Arc::clone(&env),
                        pending: Arc::clone(&pending),
                        driver_cancel,
                        op_id,
                        method: method.clone(),
                        url_scheme,
                        server_address,
                        timeout_ms,
                        captured_meta,
                        binary_body,
                    },
                )
                .await
            };
            if let Err(st) = &result {
                observe_http_client_failure(&env, op_id, &method, timeout_ms, *st);
            }
            let ev = store_completed_http_event(
                &completed,
                &table_alloc,
                env.handle_capacity(),
                next_id,
                op_id,
                (trace_hi, trace_lo),
                result,
            );
            let _ = env.run_framed(EventRing::push_effect(ev)).await;
        },
    }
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
    let ready_exit = run_bounded_future_effect(env, Duration::from_secs(5), async move {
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
    let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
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
